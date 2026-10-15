# Testing

Six layers: three suites in `VireoTests/`, the performance tier in
`VireoPerfTests/`, the XCUITest suite in `VireoUITests/`, and the in-app
`--smoke` self-test:

1. **Unit tests** (default) — 1,650+ pure input→answer tests. No network, no
   subprocesses, no setup. They run on every `xcodebuild … test`.
2. **IMAP integration tests** (`VireoTests/Integration/`) — the sync seam the
   unit tests can't see: a real IMAP server, real `mbsync`, real `notmuch`.
   Skipped (not failed) unless the fixture is running, so the default suite
   stays green with no Docker installed.
3. **E2E tests** (`VireoTests/E2E/`) — a REAL `AppState` running headless
   through the production pipeline (fixture server → mbsync → notmuch →
   `syncMail` → assistant/workflows) against a fake in-process Ollama.
   Same gate as the integration suite (they need the fixture). See
   "E2E suite" below.
4. **UI smoke tests** (`VireoUITests/`, own scheme) — XCUITest launches the
   REAL app and asserts the render layer the other suites can't see: menu
   items exist (the Save As… `CommandGroup(replacing: .saveItem)` regression
   shipped twice), the composer opens, every settings tab renders, signatures
   autosave, window floors hold, quit→relaunch survives. Deliberately not on
   the default scheme — real app launches are slow (~1–2 min for the suite).
5. **Performance tier** (`VireoPerfTests/`, own `VireoPerf` scheme) —
   hot-path baselines and a main-thread budget harness over synthetic data
   at the maintainer's scale. The ONE sanctioned timing-dependent suite, so
   it never rides the default scheme and never gates CI. See "Performance
   tier" below.
6. **In-app `--smoke` self-test** (`SmokeTest.swift`) — launch the app with
   `--smoke` and it introspects its own menu bar / windows / Settings panes,
   prints `[smoke] PASS/FAIL` lines, and exits (~2s). Same "did the render layer
   silently break" class as the XCUITest suite, but with NO UI automation, NO TCC
   prompts, NO focus theft — so it's the **CI-safe everyday layer**. XCUITest stays
   for deep interaction flows on a VM/spare Mac.

## No test may depend on timing

A test must give the same result on a fast host, a slow host, and a host at
load average 25. CI moved to a much faster Mac mini on 2026-10-04, and tests that
quietly relied on a slow host went red. So these are banned:

- a fixed sleep (or run-loop spin), then an assert;
- "nothing happened within N ms" checks;
- asserting a state *before* background work finishes, on the assumption it is slow;
- condition waits with timeouts short enough to fail under load.

Instead, wait on the actual condition (with a generous timeout, so it costs nothing
on a fast host), use an expectation or completion signal, or hold the work behind a
small test gate, assert, then release it.

The only exception is a test whose *purpose* is to measure speed (a performance
budget). Those are named as such and are never loosened to fix flakiness. Any other
exception needs a strong, written reason in the test itself and the maintainer's OK.
A flaky test is a bug to fix, not something to re-run.

## Running

```bash
# in-app self-smoke — CI-safe, builds + launches with --smoke, ~2s
scripts/self-smoke.sh
```


```bash
# default suite (unit tests only; integration tests skip)
xcodegen generate
xcodebuild -project Vireo.xcodeproj -scheme Vireo -configuration Debug \
  -derivedDataPath build/dd -clonedSourcePackagesDirPath build/spm \
  -destination 'platform=macOS' test

# full suite including IMAP integration (starts/stops the fixture itself)
scripts/integration-test.sh

# UI smoke suite — ⚠️ EXPLICIT-RUN-ONLY: drives synthesized UI on the CURRENT
# desktop (steals focus, moves windows). Run only when away from the machine.
scripts/ui-smoke.sh
# equivalently:
#   xcodebuild -project Vireo.xcodeproj -scheme VireoUITests -configuration Debug \
#     -derivedDataPath build/dd -clonedSourcePackagesDirPath build/spm \
#     -destination 'platform=macOS' test

# fixture only, left running — for iterating on individual tests from Xcode
# (add VIREO_IMAP_FIXTURE=1 to the scheme's test environment)
scripts/integration-test.sh --server
# … later: docker rm -f vireo-imap-fixture
```

### Prerequisites (integration suite)

- **Docker** (Docker Desktop or OrbStack) — runs the fixture IMAP server.
- **python3** — the seeding/assertion helper (`scripts/imap-fixture/imapctl.py`,
  stdlib only).
- **mbsync + notmuch** (`brew install isync notmuch`) — the sync-loop tests run
  the app's real sync pipeline; when the test host isn't a packaged bundle,
  `BundledTools` falls back to the Homebrew binaries (same as dev builds of the
  app). isync ≥ 1.5 (`TLSType` config syntax).
- **Full Xcode + xcodegen** — same as building the app.

## CI (self-hosted GitLab runner)

`.gitlab-ci.yml` runs two jobs on starfish's **self-hosted macOS runner** for
every branch push (and merge request): **unit-tests** (the full `VireoTests`
suite, ad-hoc signed) and **clean-install-smoke** (build Release, stage the
bundled helpers, assert the app is self-contained in a Homebrew-free env).
A third, **perf-tests**, runs the performance tier on `release/*` and the
default branch only, `allow_failure: true` — see "Performance tier" below.
Deliberately absent: the Docker integration suite (no Docker on the runner —
those tests self-skip), the XCUITest ui-smoke suite (steals the desktop; run it
by hand — and see "This suite drifts" below for what that costs), and release
signing (signing secrets aren't on the runner).

**The runner** is a Tart VM (cirruslabs `macos-sequoia-xcode`, tag `macos`,
registered to starfish as a shared instance runner) on a Mac. It stays on
**macOS 15 (Sequoia) with Xcode 26** on purpose: the older OS matches what real
users run, while the newer SDK still builds everything.

**Where things live:** starfish (`origin`) is the source of truth — `main` is
protected there, and every change lands via a **starfish merge request** whose
pipeline is the CI evidence. No GitHub push is in the loop anymore; GitHub
Actions was the stopgap while starfish had no macOS runner, and returns when
Vireo open-sources.

**Merge mechanics (ruled 2026-08-01): squash by default, fast-forward only.**
MRs squash to one commit on a linear `main` (the squash checkbox is pre-ticked;
untick only when a stacked history is deliberately the point). Two consequences:
the squash message defaults to the MR title alone, so put the full rationale in
the MR **description** and curate the squash message at merge time — this repo's
commit bodies are load-bearing; and a branch behind `main` must be rebased
before it can merge (GitLab's Rebase button does it in-place).

**CI is the merge gate and the release gate.** An MR merges only after its
pipeline is green. Releases are cut BY the pipeline: merge the release commit
(both version keys bumped + a `ReleaseNote`) to starfish `main`, and the
`release` job cuts and publishes on the runner once unit-tests and the
clean-install smoke pass — `scripts/ci/release-needed.sh` makes an unbumped
merge a no-op. Cutting by hand is the runner-is-down fallback only; never from
an unmerged or red tree.

**Runner traps — local-green is NOT CI-green:**

- **Runtime availability (the big one):** the runner has Xcode 26's SDK but
  runs on **macOS 15**, so a macOS-26-only API *compiles* yet crashes at runtime
  on the runner. `@available`/`#if canImport` aren't enough — XCTest invokes
  `@available` methods regardless of OS. Gate the *runtime* too: an early
  `guard #available(macOS 26, *) else { throw XCTSkip(...) }` (see
  `AppleIntelligenceTests`) skips on the Sequoia runner and still runs on
  macOS 26.
- **Type-check budget:** the runner's Swift type-check budget can be tighter
  than local Xcode — a big SwiftUI modifier chain that builds locally can fail
  CI type-checking. Split it into sub-expressions/properties rather than bumping
  timeouts.
- **Ad-hoc signing:** the Manual `"Vireo Dev"` identity (project.yml) only
  exists on dev Macs, so CI passes `CODE_SIGN_IDENTITY=-`; ad-hoc sign any build
  step you add.
- **Bundled helpers:** `clean-install-smoke` stages the from-source helper
  prefix at `~/Code/Vireo/.tools/prefix` (provisioned on the runner), never
  Homebrew — see `Packaging/build-helpers.sh`.

## Performance tier (`VireoPerfTests/`)

Nothing caught a performance regression before users did (#16): the stall
median sat at ~0.8–1 s for five releases. This tier pins the hot paths with
**synthetic** data at the maintainer's scale — 90k messages / 88k threads,
24 accounts, 17 labels, 30k contacts, 2,000 visible rows — built by
`PerfFixtures` (deterministic, no RNG, no real mail/config/contacts) and fed
through `FakeNotmuchIndex` stubs, so it measures the ENGINE, not notmuch.

```bash
xcodebuild -project Vireo.xcodeproj -scheme VireoPerf -configuration Debug \
  -derivedDataPath build/dd -clonedSourcePackagesDirPath build/spm \
  -destination 'platform=macOS' test 2>&1 | grep -E '\[perf\]|Executed'
# one class: add -only-testing:VireoPerfTests/PerfContactsTests
```

| Class | Path |
|---|---|
| `PerfPostSyncCascadeTests` | the engine work one sync pass puts on main, in cascade order (folder index → badge recount → contacts top-up) — #13's pin |
| `PerfPostSyncSegmentsTests` | the same tail one segment at a time (fold, recount, journal compare, contacts top-up with and without new people) — #13's attribution table |
| `PerfListReloadTests` | `reload()`'s model half + `ThreadTableView.Coordinator.rebuild()` at 2,000 rows (no table drawing) |
| `PerfListTableTests` | a REAL `ThreadTableView` in an offscreen window (`VireoTestSupport/ListTableHarness`): one commit through SwiftUI → `updateNSView` → table update → layout, spliced and FULL, plus printed per-segment attribution (#18) |
| `PerfFolderIndexTests` | `FolderMembershipIndex.rebuildIndex()` over 88k threads |
| `PerfContactsTests` | the off-main contacts merge, a republish's main-thread block, full + incremental scans, `ContactMatcher.match` per keystroke, 30k contacts |
| `PerfSnippetTests` | SnippetStore prewarm of 90k rows; 2,000 missing previews fetched |
| `PerfReaderLoadTests` | `ReaderView.load()`'s non-UI prep: thread read, classify, sanitize + linkify per message |
| `PerfLaunchTests` | `AppState` construction as the owner launches it (launch work held by the first-paint gate), the held work's release (30k-contact warm start), and the store reads still done on main at launch — #24 |
| `PerfBudgetHarnessTests` | the harness sees a deliberate block and ignores awaited off-main work |

**The main-thread budget harness** (`MainThreadBudget.measure { … }`) runs
the operation in-process while `MainThreadWatchdog.Monitor` — the same
object behind the `main thread: STALLED` tripwire, with its threshold
injected at 0 — heartbeats the main queue from a background thread every
2 ms. It reports the LONGEST stretch the main thread was blocked (what users
feel and what GlitchTip counts) plus wall time; `assertWithinBudget` prints a
`[perf]` line and fails over budget. Awaited work on other actors does not
count — only main-actor segments do. It waits for the hosted app's own launch
work to go quiet before starting the clock. Use it for any "does this stall"
question; use `measure(metrics: [XCTClockMetric(), XCTCPUMetric()])` +
`medianMs` for pure synchronous cost.

**Budgets.** Each test states its budget in ONE constant whose comment gives
the measured baseline, the date and the factor (≈3×, floors 50 ms main /
100 ms wall). The first baselines were **measured under load on 2026-10-06**
(Debug, other agents building on the same Mac) — re-baseline on a quiet
machine and edit the comment with the new numbers and date. Never loosen a
budget to make a slow path pass: the tier exists to say "this got several
times worse", and a budget raised to match the regression says nothing.

**Why it is not in the default suite.** The project rule is no
timing-dependent tests (results must not depend on host speed or load); perf
budgets are the one sanctioned exception, and only because they run
NON-gating: own target + own scheme (so `-scheme Vireo test`, and CI's
`unit-tests`, never include them), and the CI `perf-tests` job is
`allow_failure: true`, on `release/*` and the default branch only. A red
`perf-tests` is a prompt to look at the `[perf]` lines in `perf.log`, not a
blocked merge.

**Known coverage limits.** AppState still holds a concrete `NotmuchClient`,
so the post-sync test drives the cascade's ENGINES, not AppState's
orchestration between them (hygiene retag, adoption, the workflow sweep, the
version bumps' SwiftUI invalidation). Nothing here measures SwiftUI body
re-evaluation of the real window or WebKit work (`PerfListTableTests` covers
the message list's own table, not the views around it) — Instruments ▸ Points
of Interest (`App/Signposts.swift`) is still the tool for those.

## What the fixture is

`scripts/imap-fixture/` — a Dovecot 2.3 container (`dovecot/dovecot:2.3-latest`)
with one test user (`vireo` / `vireopass`), plaintext IMAP on `127.0.0.1:10143`
(mbsync `TLSType None`, `IMAPClient(useTLS: false)`) and self-signed IMAPS on
`:10993`. `imapctl.py seed` creates Sent/Drafts/Trash/Archive/Lists plus a
deterministic corpus (`fixture-inbox-1…3`, `fixture-archive-1`,
`fixture-lists-1` — stable Message-IDs, flags, one attachment).

Override the port with `VIREO_FIXTURE_PORT` if 10143 is taken (the entrypoint
forwards it to the tests).

## What the integration suite covers

`IMAPClientIntegrationTests` — the app's IMAP write client against a real
server: LOGIN verify (good + bad credentials), APPEND to Sent/Drafts, the
stable-Message-ID **draft re-save replaces instead of duplicating**, UID MOVE
to folder and to auto-detected Trash, folder RENAME/empty(EXPUNGE)/DELETE, and
SUBSCRIBE/LSUB round-trips.

`SyncLoopIntegrationTests` — the full production loop (`MbsyncConfig`-generated
mbsyncrc → `MbsyncRunner` → `notmuch new` → `NotmuchClient`), hermetic per test
via temp maildir + notmuch DB roots:

- **Full sync**: seeded mail lands in the right maildirs, server flags arrive
  as tags (`\Seen` → read, `\Flagged` → flagged), and the inbox-hygiene strip
  removes `inbox` from non-INBOX folders (regression: inbox tag drift).
- **The 0.0.15 stale-draft ghost**: APPEND draft → re-save (delete + APPEND,
  same Message-ID) → sync must leave exactly ONE live local file (`Expunge
  Near`) and notmuch must serve the NEW body.
- **Flag round-trip**: mark-read locally → pushed to the server → pulled down
  into a second fresh client profile.
- **Server-side move/trash**: `IMAPClient` moves on the server, the next sync
  relocates the local maildir file with no lingering source copy.

Each test owns its server state via unique Message-IDs/folder names — the
fixture container is shared across a run, hermeticity comes from namespacing
(plus per-test local roots).

## E2E suite (`VireoTests/E2E/`)

The Layer-2 harness (0.0.39): headless end-to-end coverage of the flows the
unit and integration suites can't see — arrival → assistant verdict →
filing, and arrival → workflow → actions → receipt — with NO UI and NO
real model. Two pieces:

- **`FakeOllama`** — an in-process loopback HTTP stub of the two Ollama
  routes `LLMClient` uses (`GET /api/tags`, `POST /api/chat`). Responses come
  from a content-keyed handler (the app classifies concurrently — order is
  never deterministic), and every chat request is recorded so tests assert on
  the PROMPTS the app sent (which corrections were injected, what context
  rode along). **Gotcha baked into `send`:** respond, then drain until the
  peer closes, THEN cancel — an immediate cancel after send can RST the
  response away and URLSession silently *retries the POST* (three classify
  calls for one message, seen live).
- **`E2EHarness`** — builds a hermetic profile (temp support dir + maildir
  via the same `BundledTools.supportDirectoryOverride` /
  `MbsyncConfig.maildirRootOverride` statics the integration suite uses),
  writes a `config.json` citing the fixture account + the fake model, then
  constructs a real `AppState()`. Drive with `seed(...)` (server-side APPEND,
  dated NOW — the assistant only scans the last 30 days) and `syncAndWait()`;
  assert with `poll(...)` — the assistant/workflow passes detach from the
  sync by design, so tests wait for observable state, never sleep-guess.

Conventions and traps (each one cost a debugging round):

- **The fixture server is SHARED across runs.** The harness purges `e2e-`
  Message-IDs from INBOX/Spam at startup, and every test keys its assertions
  on a `IMAPFixture.uniqueID` token woven into subject/body — never count
  matches by generic content.
- **Workflows PRIME on their first pass** (no retroactive storm, by design):
  sync once, poll for the watermark, THEN seed the arrival.
- **`llmBudget: nil` = consent withheld** — a workflow using the `llm` action
  must carry a budget or the guard chain skips it (fail closed).
- The host app's own AppState is inert under XCTest (`startAutoSync` no-ops),
  same serial-scheme assumption as the integration suite.

## UI smoke suite (`VireoUITests/`)

> **⚠️ EXPLICIT-RUN-ONLY. Runs synthesized UI on the CURRENT desktop — steals
> focus, moves windows, quits any running Vireo. Run only when you are not
> using the machine.** It never rides the default suite, and it never runs
> automatically in CI — the self-hosted runner's VM is shared/unattended.
> `.gitlab-ci.yml` keeps a **manual-trigger** `ui-smoke` job for running it
> on-demand; otherwise run `scripts/ui-smoke.sh` on a spare Mac/VM yourself.

> **⚠️ Never run `scripts/ui-smoke.sh` on your own working Mac, and never let an
> agent run it for you.** Play the manual `ui-smoke` job on a branch pipeline
> instead — it is the same suite on a machine nobody is looking at:
>
> ```bash
> export T=$(security find-generic-password -a vireo -s gitlab-token -w)
> P=https://starfish.nationalmachine.io/api/v4/projects/vireo%2Fcore
> curl -s -H "PRIVATE-TOKEN: $T" "$P/pipelines?ref=<branch>" | head   # find the pipeline
> curl -s -H "PRIVATE-TOKEN: $T" "$P/pipelines/<id>/jobs"             # find the ui-smoke job id
> curl -s -X POST -H "PRIVATE-TOKEN: $T" "$P/jobs/<job-id>/play"      # run it
> curl -s -H "PRIVATE-TOKEN: $T" "$P/jobs/<job-id>/trace"             # read the result
> ```

### This suite drifts, and manual-only is why

**It is the only suite whose expectations rot silently.** Unit tests fail the
moment the code under them moves; these tests pin things the compiler cannot
see — user-visible menu titles, pane names, and the **accessibility role** a
SwiftUI container happens to render as — and every one of those can change in
an ordinary feature commit without a single test file being touched. Because
`ui-smoke` is `when: manual`, nothing re-reads them until a human asks.

Measured, not theoretical: the suite was written **2026-07-06** and not edited
again. Two changes landed *the same day* — the Help item `Setup Assistant…`
→ `Setup Wizard…`, and the Settings segmented `Picker` → the
`NavigationSplitView` source list — and both broke it immediately. The next
real run was **2026-09-20**, at 0.0.81: **3 of 7 tests failing**, on
expectations that had been wrong for ~55 releases. Two of the three were one
root cause (the sidebar's AX role moved from radio buttons to outline rows), and
none of them were a product regression. See
`internal/ROADMAP.md` → "Accessibility audit" for the VoiceOver-side check this
suite cannot make on its own.

**So, when you touch UI:** if you rename a menu item, rename or add a Settings
pane, or swap a container (`Picker` → `List`, `List` → `Table`, …), grep
`VireoUITests/` for the old string *in the same commit*. The three hand-kept
lists that pin user-visible strings are:

| List | Pins |
|------|------|
| `SettingsSmokeTests.tabs` | every Settings pane, in sidebar order |
| `MenuBarSmokeTests` (inline) | File / Message / Help menu item titles |
| `SmokeTest.expectedSettingsPanes` (in-app) | a subset of pane names, structurally |

**Should it run automatically on release branches?** Recommended: yes, and it
is the only thing that closes the drift window — but it is not done, because
`when: manual` is a deliberate, documented call (the runner VM is shared, and
the suite drives its desktop) and flipping it is a runner-policy decision, not
a test fix. The proposal, when someone takes it:

- Auto-run on `release/*` only (`rules:` → `if: $CI_COMMIT_BRANCH =~ /^release\//`,
  `when: on_success`), staying `when: manual` on every other ref. One forced
  read per release cut is enough to stop 55-release drift; running it per push
  is not worth the desktop.
- Give it a `resource_group` shared with any other GUI-driving job on that
  runner, so two desktop-stealing runs can never overlap.
- Keep `allow_failure: true` until it has been green on two consecutive release
  cuts, then drop it so it actually gates. Left on `allow_failure` forever it
  becomes an orange square nobody clicks, which is the current failure mode with
  extra steps.

**Done, 2026-09-22.** All three landed: `ui-smoke` runs automatically on
`release/*` and the default branch, `release` lists it in `needs`, and
`allow_failure` is **false** there — so a red UI suite blocks the release
instead of decorating it. It stays `when: manual, allow_failure: true` on every
other ref, where it is an on-demand check rather than a gate. Turned on after
consecutive green runs (jobs 5281 and 5284).

**Isolation (the whole point):** every test launches the app with
`VIREO_DATA_DIR` pointing at a fresh per-test path under `/tmp` — zero
accounts, zero mail, and the developer's real store (`~/Library/Application
Support/Vireo`, `~/Mail`) is never read or written. Auto-sync / draft-restore /
reminder timers are off via the `startAutoSync` test-host guard (the harness
sets `XCTestConfigurationFilePath` in the app's environment). The first test
(`LaunchSmokeTests`) proves the isolation: the no-accounts empty state can only
render from the fresh data dir. The search test seeds one non-syncing dummy
account through the app's own Settings ▸ Advanced JSON editor (invalid
localhost server) because the search bar only exists with accounts.

**The sandbox/TCC layout (do not "improve" this without reading it):** the
generated XCTRunner is app-sandboxed — it can't write anywhere but its own
container, `/tmp` included, though it holds a read-only exception for `/`. And
if the (non-sandboxed) app under test writes inside the RUNNER's container,
macOS raises a TCC "access data from other apps" prompt on EVERY launch — a
prompt storm. Hence the split: the runner only composes the `/tmp` path and
reads files under it for asserts; the app creates the directory itself on
launch (`BundledTools.supportDirectory` mkdirs the override) and does all the
writing. Never point `VIREO_DATA_DIR` inside any app's container.

**What still touches the real user session** (unavoidable, by design of macOS):

- **UserDefaults** — window frame, column widths, the what's-new gate.
  `VIREO_DATA_DIR` can't relocate the defaults domain. The harness overrides
  the read that matters via launch arguments (`-onboardingCompleted YES`,
  never persisted), and the window-resize test restores the frame it perturbs.
- **A running Vireo is quit** — XCUITest terminates any instance of the target
  bundle id before launching. Don't run the suite mid-email.
- **The pasteboard** — the account-seeding helper pastes the config JSON
  (typing JSON is smart-quote hazardous); it saves and restores the
  pasteboard's plain-text contents.
- The app takes focus while the suite runs; keep hands off keyboard/mouse.
- `/tmp/vireo-ui-smoke-*` leftovers: the sandboxed runner usually can't delete
  them (cleanup is best-effort). They're a few KB each; macOS purges /tmp.

**Prerequisites:** full Xcode + xcodegen, and — first run per machine — macOS
**Automation Mode** (the UI-testing permission). Either approve the
authentication dialog the first run pops, or grant it ahead of time:

```bash
xcrun automationmodetool enable-automationmode-without-authentication
```

Without it the run fails after ~60s with "Timed out while enabling automation
mode". On a CI runner the session must be a logged-in GUI session (not SSH-only)
for UI automation to work at all.

**Conventions:** deterministic-or-absent. Poll conditions (`poll(timeout:)` in
`VireoUITestCase`), never sleep-guess; query by stable user-visible labels, or
by an `.accessibilityIdentifier` added sparingly where labels are fragile (the
search field/clear button — see `search.field` / `search.clear`). If a test
can't be made deterministic, drop it and note why here rather than shipping
flake.

## Test isolation: what the suite may NOT touch

Every unit test runs inside the real app as its test host, on a developer's own
Mac, next to a **running copy of Vireo with real accounts**. So "the tests are
green" is not the only bar — they must also not read or write the developer's
own mail, config, preferences or log. Two mechanisms make that automatic rather
than remembered.

**`TestBundleObserver`** (`VireoTests/`) is the test bundle's `NSPrincipalClass`
(wired in `project.yml`), so XCTest loads it once and it wraps **every** test.
There are 233 test files and no shared base class; anything opt-in would be
forgotten by the next new test, exactly as the ui-smoke suite rotted. Per test
it installs:

- `AppDefaults.store` → an isolated defaults suite, cleared between tests.
- `Keychain.storeOverride` → an in-memory credential store.
- `BundledTools.supportDirectoryOverride` + `MbsyncConfig.maildirRootOverride`
  → a fresh scratch profile under the system temp dir.

and restores all three afterwards. A test that sets its own override still wins:
`testCaseWillStart` runs before `setUp`.

**The host process itself** is isolated before any test code loads:
`VireoLauncher.main` installs `TestHostIsolation` (a scratch profile under the
temp dir, the shared isolated defaults suite, an in-memory keychain) ahead of
the lock, the defaults write and the AppState the host builds — so that AppState
loads an EMPTY config, and every seam (support dir, maildir, log, keychain,
`AppDefaults.reset()`) falls back to that profile, never to real data, whenever
a test's own override is nil (e.g. after its `tearDown`). In that host the macOS
address book reads as denied and window-frame autosave is off; a host launched
WITH `VIREO_DATA_DIR` (ui-smoke) is left as it was. `TestHostIsolationTests`
proves all of it from inside the running host.

**`AppDefaults.store`** exists because the defaults domain is the ONE piece of
state no path override can relocate — CFPreferences resolves it through
`cfprefsd` from the user record, not from `$HOME` or the environment. Before it,
every test that built an `AppState` wrote into the developer's real Vireo
preferences. That is not hypothetical: `MbsyncRunner` documents a transient
mbsync failure inside a test run "learning" `fixture: [Archive, Drafts]` into the
real defaults, after which every later run silently skipped those folders. Use
`AppDefaults.store`, never `UserDefaults.standard` — `DefaultsIsolationTests`
scans both `Vireo/` and `VireoTests/` and fails the build otherwise, with an
allowlist that requires a stated reason (currently Sparkle's volatile
`register(defaults:)`, plus the two files that must reference the real domain to
isolate it).

`DebugLog.url` follows `supportDirectoryOverride` too. It used to be a
`static let` — "resolved once per process, env is immutable", true of the env var
and wrong about the tests, which set the override as a static after launch — so
every run appended to the developer's real `~/Library/Logs/Vireo/vireo.log`, a
file that carries subject lines and sender names.

**Verifying it stays true.** `DefaultsIsolationTests` asserts in-process that a
write through the seam is absent from the real domain, and that the scratch
profile and log path are installed. Do NOT verify this by diffing
`~/Library/Preferences/io.nationalmachine.vireo.plist` before and after a run:
the developer's real Vireo is usually running and rewrites its own defaults every
sync, so the diff measures the app, not the tests. That confounded the first
attempt — `inboxAdoptDate`, `contactsScanWatermark` and a window frame all moved
during a run and none of it was the suite.

**Known residue:** one empty `io.nationalmachine.vireo.tests.isolated.plist` can
survive in `~/Library/Preferences`. The bundle deletes it, but `cfprefsd` may
rewrite an empty file afterwards. It holds no data. (An earlier design used a
fresh suite per test and left **160** of them — `removeSuite` only unregisters
and `removePersistentDomain` empties without deleting.)

**Credentials.** `Keychain.storeOverride` is the third thing the observer
installs: an `InMemoryKeychain` per test, so nothing in the suite can read,
write or delete a real credential.

This one was live, not theoretical. `Keychain` talked straight to the login
keychain with the app's production service name, and
`DeleteAccountVaultPurgeTests` already performed a real `SecItemDelete` with
service `"Vireo"` — harmless only because its fixture address happened not to
match a real account. The failure mode was nasty: `SecItemDelete` of a missing
item succeeds silently, so a test written with a realistic address would have
deleted a real mail password and surfaced weeks later as an account that simply
stopped authenticating.

`KeychainIsolationTests` guards both halves — that the in-memory store is
installed and round-trips (writing under the real `"Vireo"` service name on
purpose, then asserting `errSecItemNotFound` in the real keychain), and that no
code outside the wrapper calls `SecItemAdd`/`CopyMatching`/`Delete`/`Update`
directly. A raw `SecItem*` call reaches the real keychain whatever the seam is
set to, so the scan is what makes the seam trustworthy rather than merely
present.

## Test seams (kept deliberately tiny)

- `IMAPClient(host:port:useTLS:)` — `useTLS: false` only for the plaintext
  localhost fixture.
- `MailServer.imapTLSType` — rendered as mbsync `TLSType` (nil → `IMAPS`,
  `"STARTTLS"` for STARTTLS servers); `"None"` only for the fixture.
- `MbsyncConfig.maildirRootOverride` / `BundledTools.supportDirectoryOverride`
  — per-test temp roots for the maildir and all app-managed config (mbsyncrc,
  notmuch config/DB, token files). Process-global statics: the scheme runs
  tests serially, and both are reset in tearDown.
- `AppState.startAutoSync` no-ops under XCTest (the hosted app must not sync
  the developer's real accounts underneath a test run). The decision is
  `LaunchPlan.current` (role `.testHost`), which also keeps the hosted app
  from binding the MCP listener or starting telemetry. The host's app state
  is `TestHostIsolation`'s scratch profile (see "Test isolation" above), so
  its `FirstPaintGate` stays open: the held tasks (contacts warm start, label
  index) run against an empty profile.
- `NotmuchIndexing` (#28) — the narrow protocol over the notmuch calls the
  hot engines make (`UnreadCounter`, `FolderStore`, `FolderMembershipIndex`,
  `ContactStore`, `SnippetStore`, plus the reader's thread load). Hand those
  engines `FakeNotmuchIndex` (`VireoTestSupport/`): in-memory messages + tags,
  a small query evaluator for the subset the engines emit (it THROWS on
  anything else rather than guess), canned `stub…` answers for scale, and
  every call recorded with its lane — so a test can assert "no gesture →
  `.background`" as well as the answer. Keep real-notmuch (tier-2) tests for
  behaviour that IS notmuch's: exclusions on `show`, birthtimes, lastmod.
- `FolderStore.warmFolderCache(for:)` — the awaitable folder-cache warm.
  Production stays on the fire-and-forget `loadFolders` (never block on a
  scan); a test asserting on role-derived paths (trash/junk/sent) awaits this
  against a temp maildir instead of polling for the async warm to land.

### RESOLVED: a Settings window covering the empty state (the self-feeding leak)

Kept because it cost most of a day and the wrong conclusion is seductive.

**Symptom.** After a launch, a real Settings window — frame `(92, 48, 840, 640)`,
non-empty and hittable — sat over the main window `(0, 73, 1024, 598)`. The empty
state's "Add Account" at `(570.5, 445.5)` fell entirely inside it, so the button
`exists` and was never `isHittable`. Every test that waits for empty-state
readiness burned its 30s timeout, and nothing in the test had pressed ⌘,.

**Cause.** `SettingsSmokeTests` ended with Settings open, tearDown killed the app
with it showing, and the next launch came up with it restored in front. The chain
fed itself — across runs and across CI jobs — which is why it looked immune to
everything.

**Fixed by** closing Settings at the end of that test (the actual leak), plus
`VireoUITestCase.closeWindowsOverMainWindow`, which closes such a window at launch
so one stuck run cannot poison every later one.
`LaunchSmokeTests.testFreshLaunchHasNothingOverTheMainWindow` keeps the invariant
under test; it observes the launch state before that cleanup, so the problem
cannot go quiet again.

**The wrong turn, recorded on purpose.** Window restoration was the first
hypothesis, and it was "ruled out" because
`~/Library/Saved Application State/io.nationalmachine.vireo.savedState` did not
exist on the runner. **That check is unsound: macOS CONSUMES the savedState
bundle when it restores from it, so looking after the fact proves nothing.**
The same mistake was made twice — once checking before any quit had happened, once
after a restore had already eaten the directory. Restoration was most likely the
mechanism all along. `-NSQuitAlwaysKeepsWindows NO` not helping is genuine
evidence but not decisive either: SwiftUI `Window(id:)` scene restoration does not
appear to honour that preference.

What WAS soundly eliminated, and stays eliminated: a stale process (one job
launched the app 7 times → 7 distinct pids, each terminated), every
`openWindow(id: "settings")` call site (all user-triggered), scene declaration
order (the main `WindowGroup` is first in `VireoApp.body`), and an ordered-out
phantom window (the window reported real geometry AND `isHittable`; an
ordered-out one reports an empty frame — an `exists`-only check is what made the
suite briefly report 7/7 red, since SwiftUI builds every `Window` scene's AppKit
window at launch).

**Lesson for the next person:** when a UI test says an element `exists` but is
never hittable, dump the whole app's accessibility tree and compare window
frames. `waitUntilHittable` and `settingsTab` both do this now. The original
message guessed "launch splash stuck?", which was checkable and wrong —
`AppState` hard-dismisses the overlay on an 8s timer, so a 30s wait is never the
splash.

### Isolation leak: `unit-tests` wrote the app's REAL preferences — FIXED

Found while fixing the drift above: the unit suite constructs real `AppState`
instances, which wrote the standard defaults domain and
`~/Library/Logs/Vireo/vireo.log` on whatever machine ran them — observed on the
runner as `inboxAdoptDate`, `inboxAdoptDBUUID` and `sidebarSelection`, plus a
live log. `VIREO_DATA_DIR` cannot relocate the defaults domain, so the E2E
harness's temp roots never covered it.

Fixed, along with two more leaks of the same family (the real support directory
and the real login keychain) — see **"Test isolation: what the suite may NOT
touch"** above for the seams and the guard tests that keep them honest.

## Known flaky tests

- **`FreshArrivalMarkerTests.test_arrivalFires_thenRetagStormCannotImpersonateArrivals`**
  (observed 2026-09-19, during 0.0.81). Fails roughly 2 runs in 10 of the FULL
  suite — `stillFresh` comes back 1 instead of 0, so the assertions about the
  fresh marker and the retag storm both go — and passes every time the class is
  run alone. The class is properly isolated (its own support dir, maildir and
  vault), so the interference is most likely timing around notmuch's database
  revision and `lastmod` while the rest of the suite keeps the binary busy.
  Not yet diagnosed, and NOT caused by 0.0.81's changes: it first appeared in a
  run whose only new code was compose HTML mode, which touches nothing in the
  workflow/arrival path. If CI goes red on this one alone, re-run before
  investigating the branch.
