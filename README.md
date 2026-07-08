# Vireo

A fast, beautiful, minimalist macOS email client. No calendar, no to-dos — just mail,
incredible search, and a crisp UI. Multi-account with Postbox-style account **groups**.

> **New here? Read this file, then `HANDOFF.md` (current status + what to verify +
> what's next), `DESIGN.md`/`STYLEGUIDE.md` (UI standards — required) and
> `OAUTH.md` (Gmail OAuth).** `HANDOFF.md` is the live pre-alpha status doc; the
> sections below give the durable picture.

## Philosophy

- **Beautiful by taming, not faithfully rendering.** Inbound HTML is sanitized
  (SwiftSoup) and re-flowed into *our* typography (Reader view), like Safari
  Reader. "Original" view shows the sender's markup; remote content is blocked
  until "Load images."
- **Follows the system appearance.** The app — including **Reader mode** — goes
  dark with macOS; the brand accent (violet on light, raspberry on dark) is
  self-contained so it shows regardless of the user's system accent. Only
  "Original" view stays on a white canvas (sender HTML is designed for white).
- **Constrained compose.** A tiny Notion/Obsidian-style format set (bold, italic,
  underline, strike, inline code, link + Body/H1/H2/Quote/bullet list) driven by
  markdown shortcuts. Fewer styles = sleeker *and* renders reliably everywhere.
  Output is minimal semantic HTML (`<div>` per line, not `<p>`).
- **Very, very fast.** Native rendering, virtualized lists, a pre-warmed
  `WKWebView` pool, millisecond notmuch search.

## Architecture

Vireo is a thin SwiftUI shell over battle-tested tools — it does **not**
implement IMAP sync or full-text search itself.

```
Mail servers ──mbsync──▶ ~/Mail (Maildir) ──notmuch/Xapian──▶  Vireo (SwiftUI)
   ▲                                              │                    │
   └────── SMTP / XOAUTH2 (compose Send) ◀─────────┘          Contacts (notmuch address)
```

- **mbsync (isync)** — IMAP → local Maildir. *off-the-shelf, bundled in releases*
- **notmuch + Xapian** — full-text index + `notmuch address`. *off-the-shelf, bundled*
- **Vireo** — sidebar, groups, search, reader, compose, send, settings. *this repo*

Sidebar smart mailboxes, account filters, and groups are all just notmuch queries.
The app shells out to the bundled `mbsync`/`notmuch` (Homebrew fallback in dev) and
talks SMTP/IMAP directly (Network.framework) for sending and connectivity checks.

## Build & run

Requires **full Xcode** (the WKWebView reader needs a properly-signed bundle).

```bash
brew install xcodegen
cd ~/Code/Vireo
xcodegen generate                                   # regenerate after ADDING/REMOVING files
xcodebuild -project Vireo.xcodeproj -scheme Vireo -configuration Debug \
  -derivedDataPath build/dd -clonedSourcePackagesDirPath build/spm build
open build/dd/Build/Products/Debug/Vireo.app
```

- **Always `xcodegen generate` after adding or deleting a source file** — the
  `.xcodeproj` is generated from `project.yml` and is gitignored.
- SwiftPM deps (SwiftSoup) resolve into `build/spm` on first build.
- `scripts/dev-run.sh` builds a quick unsigned app with `swiftc` (no Xcode) for
  fast logic iteration — but WKWebView can't run there, so it compiles with
  `-D DEV_NO_WEBKIT` and uses a plaintext reader fallback. Use the Xcode build
  for anything reader-related.
- `scripts/setup-spike.sh you@gmail.com` is the original CLI spike (mbsync +
  notmuch into `~/Mail`), useful to seed a corpus.
- **Tests** — append `test` to the xcodebuild line for the unit suite;
  `scripts/integration-test.sh` additionally runs the IMAP integration suite
  against a dockerized Dovecot fixture (real sync/move/trash/draft
  round-trips). See `TESTING.md`.
- **Fresh-install testing** (the onboarding wizard, clean-install bugs) — run any
  built app with `VIREO_DATA_DIR` pointing at a scratch dir. It relocates ALL app
  data (config, maildir, notmuch DB, logs), so your real mail store is untouched:
  ```bash
  rm -rf ~/vireo-fresh
  VIREO_DATA_DIR=~/vireo-fresh \
    build/dd/Build/Products/Debug/Vireo.app/Contents/MacOS/Vireo -onboardingCompleted NO
  # …click through the wizard; when done: quit, then rm -rf ~/vireo-fresh
  ```
  The `-onboardingCompleted NO` argument overrides the (real, per-user) defaults
  read without persisting — needed because UserDefaults ignore `VIREO_DATA_DIR`.
  A `HOME=` override does NOT work (`applicationSupportDirectory` resolves via the
  user record, not the env). Adding a real account is safe — mail syncs into the
  scratch dir; its app password does land in your real Keychain. Don't press
  "Set as Default" from a dev copy: LaunchServices would register that path as
  your mailto handler. For full-fidelity QA (Gatekeeper, default-client,
  Sparkle) use a second macOS user or a VM with the notarized DMG — see
  `Packaging/CLEAN-INSTALL-CHECKLIST.md`.
- **Cutting a release** (notarized DMG + Sparkle auto-update) — bump the version in
  `project.yml`, then:
  ```bash
  SIGN_ID="Developer ID Application: Matthew Blum (NLJAPE8842)" \
    NOTARY_PROFILE="Apple Developer" bash Packaging/make-release.sh
  bash Packaging/gitlab-release.sh Vireo-<version>.dmg
  ```
  See `Packaging/README.md` for the full pipeline.

## Layout

| Path | Responsibility |
|------|----------------|
| `App/` | `VireoApp` (scene, RootView), `AppState` (the store), `Theme`, `DebugLog` |
| `Models/` | `Account`, `MailServer`, `MailGroup`, `MailConfig`, `Message`, `ParsedMessage`, `ThreadSummary`, `Contact` |
| `Backend/Notmuch/` | `NotmuchClient` (CLI→JSON: search/show/address/raw), `NotmuchQuery` builder |
| `Backend/Sync/` | `MbsyncConfig` (generates .mbsyncrc), `MbsyncRunner` (sync+reindex), `Subprocess` |
| `Backend/Send/` | `Mailer` (MIME build), `SMTPClient` (submit/verify, XOAUTH2) |
| `Backend/Net/` | `IMAPClient` (auth verify), `Connectivity` (TLS reachability) |
| `Backend/Auth/` | `OAuthService` (Gmail PKCE flow), `OAuthClient` (embedded creds) |
| `Backend/Keychain/`, `Backend/BundledTools` | Keychain; bundled-binary + app-support paths |
| `Features/Reader/` | `ReaderView`, `HTMLSanitizer` (SwiftSoup), `MailWebView`, `NativeMessageBody` |
| `Features/Compose/` | `ComposeView`, `RecipientTokenField`, `FormatBar`, `Editor/*` (NSTextView rich editor) |
| `Features/{Sidebar,MessageList,Settings,Search}/` | Sidebar source list, thread list, settings, search translation |
| `UI/` | Shared components: `HoverRow`, `SidebarRow`-style, `HoverIconButton`, `LabeledField`, `LabeledPicker`, `StatusIndicator`, `FlowLayout`, `WebViewPool` |
| `Resources/reader.css` | Reader typographic reset (theme vars injected at runtime) |

Config lives at `~/Library/Application Support/Vireo/` (`config.json`,
`notmuch-config`, generated `mbsyncrc`, `tokens/`, `Drafts/`). Mail + notmuch DB
live at `~/Mail`. Secrets are in Keychain, never config.

## Current state

Full **read → triage → compose → send** loop works, plus folders, contact cards,
and a real IMAP write client. See `HANDOFF.md` for the per-feature breakdown and
what still needs a supervised test on real mail.

- **Read** — smart mailboxes + per-account + group + **per-folder** queries →
  windowed thread list → reader (sanitized HTML in our typography, or Original;
  remote blocked; cruft trimmed). **Conversation view** renders the whole thread on
  a timeline; sub-message focus lets you read/trash one message of a thread.
- **Recipients & contacts** — reader metadata shows From/To/Cc as **contact chips**
  → click for a **contact card** (macOS Contacts photo/phone/org + harvested
  stats; clickable email; New Message / Copy / Open-Add in Contacts / Filter).
  `Cc` is backfilled from raw headers (notmuch's JSON omits it), which fixed
  reply-all and the display.
- **Triage** — archive / trash / flag / read-unread from row hover, reader toolbar,
  right-click, and keyboard (j/k, e/#/s/u/r/a/f, **Delete = trash**). Trash now
  **moves the message to the server Trash** (IMAP `MOVE`), not just a soft-delete tag.
- **Compose & send** — rich editor, recipient pills + autocomplete, From picker,
  slide-in panel + minimize pills + **pop-out window**. **Attachments** (open
  received; compose via paperclip or **drag-drop** with inline-image vs attach
  zones; inline images sized correctly). Reply/Reply-All/Forward with full
  top-posted quote. **Sent copies are saved** to the Sent folder via IMAP `APPEND`
  (Gmail skipped — it auto-saves).
- **Folders** — accounts on top of the sidebar, one **contextual folder list**
  below (account → its folders common-first; group → common folders; else smart
  mailboxes). Folders are **reorderable** (persisted) and **hideable**; `+` creates
  one; right-click → Mark All as Read. Sync pulls **all** folders and auto-excludes
  case-collision dupes.
- **Multi-account** — `config.json`: reusable `MailServer` + `Account` + `MailGroup`
  + per-account **folderRoles** overrides. Sidebar groups w/ drag-drop + reorder.
- **Settings** — Accounts / Servers / **Folders** (per-account role overrides) /
  Groups / Advanced (raw JSON).
- **Sync** — `mbsync -a` (all folders, `Create Both`) + progressive `notmuch new`.
- **OAuth** — full Gmail PKCE flow; SMTP XOAUTH2 verified.

## Next steps / TODO

See `HANDOFF.md` §3 for the prioritized IMAP roadmap. Move-to-folder, the folder
verbs (rename/empty/delete), Undo, and packaging (notarized DMG + Sparkle
auto-update) are **done**. Remaining:

1. **Respect IMAP subscriptions** (`LSUB`) so the folder list matches Postbox automatically.
2. **Save drafts to the server** Drafts folder (`APPEND`); today drafts are local-only.
3. Smaller: **numbered lists**; **contact frequency ranking**; `tag:attachment`
   wiring; **OAuth-IMAP-via-mbsync** verification; **STARTTLS** (implicit-TLS only today).

## Distribution

Direct download — a **notarized, self-contained `Vireo.app`** (drag into
/Applications; bundled `mbsync`/`notmuch` + dylibs, no Homebrew/Terminal). Releases
are signed Developer ID, notarized + stapled, and published with a **Sparkle
appcast** so installed copies auto-update. The bundled `mbsync`/`notmuch` are GPL,
so we publish their source + the build scripts (`Packaging/`); GPL + sandbox keep us
off the Mac App Store. The one-pager lives at `vireo.nationalmachine.io`; downloads
come from the public releases page.

- **Latest:** https://starfish.nationalmachine.io/vireo/releases/-/releases/permalink/latest/downloads/Vireo.dmg
- **Appcast feed:** https://starfish.nationalmachine.io/vireo/releases/-/raw/main/appcast.xml

Gmail OAuth for a public release needs Google verification + CASA, or
BYO-credentials / app passwords — see `OAUTH.md`.

## Conventions

- **`DESIGN.md` is binding** — shared components for every row/input/button,
  full-row hit targets + hover states, pointer cursor on anything clickable,
  confirm every destructive action. Build new UI from the components in `UI/`.
- Build is green and committed after each change; commit messages are
  conventional (`feat:`/`fix:`/`polish:`).
