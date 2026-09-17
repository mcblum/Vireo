# Vireo — Agent Guide

Fast, minimalist macOS email client: a thin SwiftUI shell over `mbsync` →
Maildir → `notmuch`/Xapian. Read this file first; it routes you to the binding
docs for your task.

## Binding docs (the rules live there, not here)

| Doc | Read it when… |
|---|---|
| [ARCHITECTURE.md](ARCHITECTURE.md) | Touching mail ops, sync, triage, or anything that calls notmuch. The L0–L3 pipeline + interactive-lane rules are BINDING. |
| [DESIGN.md](DESIGN.md) | Any code change. Design principles, state/data-flow contract, **"AppState stays spare"** doctrine, UI conventions. |
| [STYLEGUIDE.md](STYLEGUIDE.md) | Building ANY UI. Component catalog — reuse or spec a new component there first. |
| [SECURITY.md](SECURITY.md) | Anything that sends bytes off-machine or touches credentials. The egress table must stay truthful. |
| [WORKFLOWS.md](WORKFLOWS.md) | Workflow engine, triggers, actions, templates. |
| [TESTING.md](TESTING.md) | Writing/running tests. Isolation seams + traps (a bare `AppState()` loads the maintainer's REAL config — always use `supportDirectoryOverride`). |
| `internal/ROADMAP.md` | Planning/prioritizing. The current 3-month plan. **Maintainer-only — not in the public tree.** |
| `internal/HANDOFF.md` | Session start. Current-release state + hard-won gotchas. **Maintainer-only — not in the public tree.** |

**Ground truth for what has shipped:** `Vireo/Features/WhatsNew/ReleaseNotes.swift`
(one entry per version, newest first).

## Build / test

```bash
xcodegen generate                       # ALWAYS after adding/removing files
xcodebuild -project Vireo.xcodeproj -scheme Vireo \
  -derivedDataPath build/dd build       # real build (WKWebView needs this)
scripts/self-smoke.sh                   # CI-safe in-app smoke, ~2s
# unit suite (~1,700 tests, no Docker): xcodebuild … test — see TESTING.md
scripts/integration-test.sh             # Docker Dovecot fixture (manual)
scripts/ui-smoke.sh                     # XCUITest — NEVER auto-run (steals the desktop)
```

Local-green is NOT CI-green: the hosted runner has a smaller Swift type-check
budget than local Xcode, and macOS-26-SDK-only symbols need compile-time
guards (`#if compiler(>=6.2)` / `#if canImport`) — see TESTING.md ▸ CI.

Releases are cut by CI, not by hand: `Packaging/bump-version.sh` (moves BOTH
version keys — Sparkle compares `CFBundleVersion`, and moving only the marketing
string ships a release no installed copy is ever offered), add a `ReleaseNote`,
merge to `main`, and the `release` job builds, signs, notarizes and publishes on
the runner. Merging anything without a version bump releases nothing.
If you must cut by hand (the runner VM is down), run
`Packaging/preflight-release.sh` FIRST — it checks in ~2s what
`make-release.sh` otherwise discovers after 20 minutes of notarization — and
never cut from an unmerged or red tree.
**New worktree checklist — two gitignored secrets must be hand-copied in
before building or cutting from it** (from an established worktree, e.g.
`~/Code/Vireo`): `Vireo/Resources/oauth-client.json` (the embedded Gmail
OAuth client — 0.0.65 shipped without it and Gmail token refresh died;
`make-release.sh` and the smoke test now hard-fail when it's absent) and
`Packaging/release.env` (upload host for `gitlab-release.sh`).
Never launch a second Vireo against the real maildir (SingleInstanceLock exists
because a dev build beside the release corrupted state once).

## Release branches

Version work lands on a **release branch**, never directly on `main`. For version
`X.Y.Z`, cut `release/X.Y.Z` off `main` and push *that* branch; open its MR to
`main` only when the version is ready to ship (merge → CI green → cut). When a
version's changes want scoping into independent, separately-reviewable pieces,
branch `feat/X.Y.Z-<slug>` off the release branch and merge each back into
`release/X.Y.Z` — still nothing straight to `main`. `main` stays protected +
FF-only; `release/X.Y.Z` is the integration point. Dotted versions match the
tags/appcast/ReleaseNotes; sub-features live under `feat/` so they never collide
with the `release/X.Y.Z` ref (a `release/X.Y.Z/...` child ref can't exist while
`release/X.Y.Z` does).

## The ten rules agents break most often

1. Code that runs without a user gesture passes `lane: .background` on every
   notmuch call. No "it's just one quick query" exceptions (ARCHITECTURE.md).
2. A user action touches: L0 overlay + one L1 tag write + event publish +
   enqueue. **Nothing else** — no IMAP, no sync, no slow query on the action path.
3. New logic goes on an **engine**, not on AppState; no new `@Published` on the
   root without written justification (DESIGN.md → "AppState stays spare").
4. Every clickable thing: hover background + pointing-hand cursor
   (STYLEGUIDE Rule #0). Use the components; never a bare styled Button.
5. Scrollable lists are NSTableView (`ThreadTableView` / `NativeList`) — never
   SwiftUI `List`/`LazyVStack`.
6. Message-action labels come from the `MessageActions` oracle at menu-open
   time; extend the oracle, never branch locally.
7. `Theme.accent`, never `Color.accentColor`; all sizes/radii/colors from
   `Theme` tokens.
8. Never delete without a confirmation, and only ONE `.alert(item:)` per view
   node (stacked alerts silently drop all but the last on macOS).
9. New code ships with tests, isolated via the seams in TESTING.md — never
   against real config/mail. Run the unit suite before declaring done.
10. **Never commit to `main` — it is protected on starfish, the source of
    truth.** Every change, including the maintainers', lands via a feature
    branch + a **starfish merge request**, merged only after CI is green on
    the branch. CI runs on starfish's own **self-hosted macOS runner** (a Tart
    VM, tag `macos`); `.gitlab-ci.yml` is the pipeline. Branch
    (`git switch -c <type>/<slug>`), commit, push to `origin` (starfish), open
    the MR. MRs **squash to one commit** onto a **fast-forward-only** linear
    `main` — put the full rationale in the MR description (the squash message
    defaults to the MR title), and rebase if the branch falls behind. (GitHub
    Actions was the stopgap CI while starfish had no runner — it returns when
    Vireo open-sources.)

## Conventions

- Commits: `<type>: <description>` (feat/fix/refactor/docs/test/chore/perf/ci).
- Mail operations publish `MailEvent`s on `AppState.mailEvents`; new reacting
  layers subscribe — never wedge calls into the operation (DESIGN.md).
- Tripwire logs live in `~/Library/Logs/Vireo/vireo.log` — check them before
  theorizing about performance (ARCHITECTURE.md lists the line formats).
