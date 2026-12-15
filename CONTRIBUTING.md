# Contributing to Vireo

For help using the app, see [Vireo Docs](https://dearvireo.com/docs/).

Vireo is a fast, minimalist macOS email client — a thin SwiftUI shell over
`mbsync` (IMAP sync) and `notmuch` (search). This guide gets you from a fresh
clone to a running Debug build, and explains how to test and submit changes.
Vireo is licensed under the GNU General Public License v3.0 (see [LICENSE](LICENSE)). By contributing, you agree that your
contributions are licensed under the same terms.

## Prerequisites

| Requirement | Notes |
|---|---|
| **macOS 14 (Sonoma) or later** | The deployment target is macOS 14.0 (`project.yml`). |
| **Full Xcode 15.3 or later** | The project builds with Swift 5.10, which first shipped in Xcode 15.3. Command Line Tools alone are **not** enough — the WKWebView reader needs a properly signed app bundle, which requires a real Xcode build. (Last verified with Xcode 26.5.) |
| **[Homebrew](https://brew.sh)** | Used for the tools below. |
| **xcodegen** | `brew install xcodegen` — the `.xcodeproj` is generated from `project.yml` and is gitignored. |
| **mbsync + notmuch** | `brew install isync notmuch` (isync ≥ 1.5). Not needed to *compile*, but a Debug build doesn't bundle these helpers — at runtime the app falls back to the Homebrew binaries in `/opt/homebrew/bin` or `/usr/local/bin` (`Vireo/Backend/BundledTools.swift`). Without them, sync and search won't work. |
| **Network access on first build** | SwiftPM fetches SwiftSoup, Sparkle, and Sentry from GitHub. |
| **Docker (optional)** | Only for the IMAP integration test suite — see [Testing](#testing). |

> **Apple Silicon note:** the packaging pipeline (bundled helpers, SASL
> XOAUTH2 plugin) currently builds arm64-only. Debug builds of the app itself
> work on Intel Macs, but the Gmail-OAuth-over-IMAP plugin
> (`Packaging/sasl-xoauth2/build-plugin.sh`) hardcodes `-arch arm64`, so that
> path is untested on Intel.

No Apple Developer account or paid membership is needed for a Debug build.

## Build from source

```bash
git clone https://github.com/mcblum/Vireo.git && cd Vireo
brew install xcodegen isync notmuch

xcodegen generate    # produces Vireo.xcodeproj from project.yml

xcodebuild -project Vireo.xcodeproj -scheme Vireo -configuration Debug \
  -derivedDataPath build/dd -clonedSourcePackagesDirPath build/spm \
  CODE_SIGN_IDENTITY="-" build

open build/dd/Build/Products/Debug/Vireo.app
```

Re-run `xcodegen generate` **every time you add, remove, or rename a source
file** — the project file is generated, never edited by hand. You can also
just open `Vireo.xcodeproj` in Xcode and build/run from there after generating.

### About that `CODE_SIGN_IDENTITY="-"`

The checked-in `project.yml` signs with a **manual, self-signed identity named
"Vireo Dev"** that won't exist in your keychain — without the override, a
fresh clone fails at the signing step with *"no signing certificate matching
'Vireo Dev' found"*. You have two options:

1. **Quick (shown above):** pass `CODE_SIGN_IDENTITY="-"` to sign ad-hoc.
   This builds and runs fine. Tradeoff: an ad-hoc signature changes on every
   rebuild, so macOS re-prompts for Keychain access each time the app reads
   stored account passwords.
2. **Stable (recommended if you'll iterate):** create your own self-signed
   code-signing certificate named exactly `Vireo Dev` (Keychain Access ▸
   Certificate Assistant ▸ Create a Certificate ▸ type: Code Signing). The
   project then builds with no overrides, and the signature — and its
   Keychain ACL — stays identical across rebuilds, so no repeated prompts.

Debug builds have the hardened runtime **off** (see `project.yml`), which is
what lets a non-Developer-ID signature load the prebuilt Sparkle/Sentry
frameworks. Don't change that. Release/notarized builds are a separate,
maintainer-run pipeline (`Packaging/README.md`) and need a Developer ID.

### Connecting a mail account

- **IMAP with an app password works out of the box** — no OAuth setup, no
  client ID. For Gmail, enable 2FA and create an
  [app password](https://myaccount.google.com/apppasswords). This is the
  fastest path to a working dev setup.
- **Gmail OAuth ("Sign in with Google") requires bringing your own Google
  OAuth client.** The maintainer's verified client ID is **not** in the repo.
  Create a client in the Google Cloud console, then:

  ```bash
  cp Vireo/Resources/oauth-client.example.json Vireo/Resources/oauth-client.json
  # paste your clientID + clientSecret into oauth-client.json
  xcodegen generate   # so the new resource gets bundled
  ```

  `oauth-client.json` is gitignored — never commit a real client. The full
  walkthrough (consent screen, "unverified production" mode, the 7-day
  testing-mode token-expiry trap) is in **`OAUTH.md`** — read it before
  touching OAuth. Alternatively, paste credentials per-server in
  `Settings → Servers` without creating the file at all.

### Safe iteration against a throwaway mail store

Never point a dev build at your real mail while experimenting. Every build
honors `VIREO_DATA_DIR`, which relocates **all** app data (config, maildir,
notmuch DB, logs):

```bash
scripts/clean-run.sh      # build + launch as a fresh install (onboarding wizard)
```

See `TESTING.md` (the `VIREO_DATA_DIR` isolation section) for the details and
caveats (UserDefaults, Keychain, "Set as Default").

## Testing

Four layers, from cheapest to heaviest (full details in **`TESTING.md`**):

```bash
# 1. Unit tests (1,700+ pure logic tests — no network, no Docker, no setup)
xcodegen generate
xcodebuild -project Vireo.xcodeproj -scheme Vireo -configuration Debug \
  -derivedDataPath build/dd -clonedSourcePackagesDirPath build/spm \
  -destination 'platform=macOS' CODE_SIGN_IDENTITY="-" test

# 2. In-app --smoke self-test (~2s, CI-safe: builds, launches with --smoke,
#    asserts menus/windows/settings render, exits)
scripts/self-smoke.sh

# 3. IMAP integration suite — REQUIRES Docker (Docker Desktop or OrbStack),
#    python3, and mbsync+notmuch from Homebrew. Spins up a Dovecot fixture
#    container, seeds it, runs real sync/move/trash/draft round-trips,
#    tears it down. Without Docker these tests SKIP (not fail) in layer 1.
scripts/integration-test.sh

# 4. UI smoke suite (XCUITest) — EXPLICIT-RUN-ONLY. Drives synthesized UI on
#    your current desktop: steals focus, moves windows, quits any running
#    Vireo. Run only when you're away from the machine. First run needs
#    macOS Automation Mode approval.
scripts/ui-smoke.sh
```

Before submitting: layer 1 must be green, and run layer 2. Run layer 3 if you
touched anything in `Backend/Sync/`, `Backend/Net/`, `Backend/Notmuch/`, or
the IMAP client.

## Code style

Three documents in the repo root are **binding**, not advisory:

- **`DESIGN.md`** — UI standards: shared components for every row/input/button,
  full-row hit targets and hover states, pointer cursor on anything clickable,
  confirm destructive actions. Build new UI from the components in `UI/`.
- **`STYLEGUIDE.md`** — component-level conventions.
- **`ARCHITECTURE.md`** — the mail-operation pipeline rules (instant layers vs.
  the serial operation queue; interactive reads outrank background work).
  Most historical rework traces to violating these — read it before touching
  anything that syncs, queues, or hits the notmuch database.

Commit messages follow conventional commits (`feat:`, `fix:`, `polish:`,
`docs:`, `test:`, ...). Keep the build green at every commit.

## Submitting changes

Open issues and pull requests in Vireo's [public GitHub repository](https://github.com/mcblum/Vireo).

- **Bugs and feature ideas:** [open an issue](https://github.com/mcblum/Vireo/issues).
  Include your Vireo and macOS versions, your provider (Gmail, iCloud, Fastmail,
  self-hosted…), steps to reproduce, and what you expected. Strip private mail
  and credentials from screenshots and logs (`~/Library/Logs/Vireo/vireo.log`).
- **Security issues:** don't open a public issue. Email
  [security@nationalmachine.io](mailto:security@nationalmachine.io); see
  [SECURITY.md](SECURITY.md).
- **Larger changes:** open an issue first so we can agree on scope before you
  spend the time.

To send a fix:

1. Fork the repo and branch from `main`.
2. Make the change; add or update tests for anything behavioral.
3. Verify: unit suite green, `scripts/self-smoke.sh` passes,
   `xcodegen generate` re-run if you added/removed files (but don't commit
   `Vireo.xcodeproj` — it's gitignored).
4. Open a pull request with a conventional-commit-style title and a
   short description of *why*, not just *what*. Screenshots or a short
   recording for anything visual, and say which test layers you ran.
5. Expect review against `DESIGN.md`/`ARCHITECTURE.md` — pointing at the rule
   you followed speeds things up.

### How a pull request reaches `main`

The GitHub repository is a published copy. Development, CI and releases run
on the maintainers' private GitLab instance, where `main` is protected and
every change, maintainers' included, lands through a merge request that is
merged only after its pipeline is green.

- **GitHub pull requests don't run CI.** The pipeline (`.gitlab-ci.yml`) runs
  on a self-hosted macOS runner that only sees the private repository, so the
  checks in step 3 are your evidence. Say what you ran.
- **Maintainers merge accepted changes in GitLab.** The changes appear on
  GitHub `main` when the updated source is published.
- **History is linear and squashed.** Merge requests squash to one commit on a
  fast-forward-only `main`. A clear PR description helps maintainers prepare
  the squash commit.

> **CI runner notes:** the runner is a macOS 15 VM with the Xcode 26 SDK, so
> it's stricter than a typical local build in two ways. A macOS-26-only API
> compiles there but crashes at runtime: gate it with a runtime skip
> (`guard #available(macOS 26, *) else { throw XCTSkip }`), since `@available`
> alone won't stop XCTest from invoking it. And large SwiftUI modifier chains
> can blow the runner's smaller type-check budget; split them up. Details in
> `TESTING.md`'s CI section.

## What makes a good first contribution

Small, verifiable, and inside the existing architecture:

- A unit test reproducing a bug you hit (even without the fix).
- Anything labeled
  ["good first issue"](https://github.com/mcblum/Vireo/labels/good%20first%20issue)
  on GitHub.
- More coverage on the Dovecot fixture (`scripts/integration-test.sh`) for
  sync, move, trash and draft paths you rely on — explicitly wanted.
- Docs fixes where these instructions didn't match reality.

Avoid, as a first PR: new UI surfaces (high `DESIGN.md` bar), anything in the
sync/queue core, and packaging/signing changes.
