# Vireo

A fast, beautiful, minimalist macOS email client. No calendar, no to-dos — just
mail, incredible search, and a crisp UI.

Vireo is a thin native SwiftUI shell over battle-tested open tools: your mail
syncs to a local [Maildir](https://en.wikipedia.org/wiki/Maildir) with
`mbsync`, is indexed by `notmuch`/Xapian, and never touches a Vireo-operated
server. Search across tens of thousands of messages answers in milliseconds,
offline.

<!-- TODO before public launch: hero screenshot (light + dark) -->

## Download

**[Download the latest release](https://starfish.nationalmachine.io/vireo/releases/-/releases/permalink/latest/downloads/Vireo.dmg)** —
a notarized, self-contained `Vireo.app`. Drag it into /Applications; the
`mbsync`/`notmuch` engines are bundled, no Homebrew or Terminal required.
Installed copies auto-update via Sparkle.

- **Requires:** macOS 14 (Sonoma) or later, Apple Silicon.
- **Accounts:** any IMAP provider — both implicit-TLS and STARTTLS servers
  (so Fastmail, Proton Mail via Bridge, and self-hosted all connect;
  credentials are only ever sent over TLS, see [SECURITY.md](SECURITY.md)).
  iCloud works out of the box: pick “iCloud” when adding the account and sign
  in with an [app-specific password](https://support.apple.com/102654).
  Gmail works via
  [app passwords](https://support.google.com/accounts/answer/185833), or with
  OAuth if you register your own Google client — Vireo ships none, so you
  paste yours in when you add the account (it's kept on the Gmail server, in
  Settings ▸ Servers). The flow is Authorization Code + PKCE on a loopback
  redirect; [OAUTH.md](OAUTH.md) walks through it.
- Vireo is in **beta**. It's the daily driver for its author, but expect rough
  edges — [reports welcome](#feedback--support).

## Why Vireo

- **Nothing leaves your Mac by default.** Vireo talks to *your* mail servers
  and its update feed, and nothing else; every other destination is opt-in and
  listed exhaustively in [SECURITY.md](SECURITY.md) — the receipts, with source
  files cited for every claim.
- **Beautiful by taming, not faithfully rendering.** Inbound HTML is sanitized
  and re-flowed into Vireo's own typography (Reader view), like Safari Reader.
  "Original" view shows the sender's markup; remote content is blocked until
  you click "Load images," per message.
- **Very, very fast.** Native rendering, virtualized lists, a pre-warmed
  web-view pool, millisecond notmuch search. Performance regressions are
  treated as bugs ([ARCHITECTURE.md](ARCHITECTURE.md)).
- **Constrained compose.** A tiny Notion-style format set driven by markdown
  shortcuts. Fewer styles = sleeker *and* renders reliably everywhere.
- **Follows the system appearance.** The whole app — including Reader view —
  goes dark with macOS.
- **AI is optional, local-first, and dormant.** Spam screening and summaries
  activate only if you point Vireo at an LLM endpoint you choose (e.g. your
  own Ollama). No endpoint configured = no AI code runs, no AI traffic. There
  is no Vireo-hosted AI middleman, ever.

## Features

- Multi-account IMAP with Postbox-style account **groups**, per-folder queries,
  smart mailboxes, and reorderable/hideable folders.
- Full-text **search** with query chips, sender/domain rollups, and direct
  access to raw notmuch queries for power users.
- **Conversation view** on a timeline, with per-message focus and triage.
- Keyboard triage (j/k, e/#/s/u/r/a/f), archive/trash/flag from hover, reader,
  or right-click; trash and moves are real server-side IMAP operations.
- Rich **compose** with recipient autocomplete, attachments (drag-drop, inline
  images), signatures, reply/reply-all/forward with full quoting, and pop-out
  windows.
- **Send Later** — schedule any message for a smart suggestion or a custom
  time; scheduled mail waits in a Scheduled sidebar nest and stays editable
  until it goes.
- **Templates** — reusable messages with fill-in blanks and variables
  (`{{to.first}}`, `{{date}}`), organized into folders and inserted by typing
  `/` in the composer; templates can embed other templates and import/export
  as files.
- Contact cards backed by macOS Contacts plus harvested sender stats.
- Spam screening with trusted senders and per-sender overrides, plus optional
  LLM-backed detection with a full audit log of every verdict.
- Print, Save As `.eml`, subscriptions list with one-click unsubscribe,
  reminders/snooze, and an opt-in local MCP server so your own AI agents can
  drive your mail (loopback-only).

## Architecture

```
Mail servers ──mbsync──▶ ~/Mail (Maildir) ──notmuch/Xapian──▶  Vireo (SwiftUI)
   ▲                                              │                    │
   └────── SMTP / XOAUTH2 (compose Send) ◀─────────┘          Contacts (notmuch address)
```

- **mbsync (isync)** — IMAP → local Maildir. *off-the-shelf, bundled in releases*
- **notmuch + Xapian** — full-text index + address harvesting. *off-the-shelf, bundled*
- **Vireo** — sidebar, groups, search, reader, compose, send, settings. *this repo*

Sidebar smart mailboxes, account filters, and groups are all just notmuch
queries. The app shells out to the bundled `mbsync`/`notmuch` and talks
SMTP/IMAP directly (Network.framework) for sending, moves, and connectivity
checks. [ARCHITECTURE.md](ARCHITECTURE.md) covers the sync loop, the
priority-lane model that keeps the UI instant, and the invariants that hold
it together.

Your data stays in open formats the whole way down: standard Maildir files
and a notmuch index. If you ever leave Vireo, your mail is already portable.

## Build from source

```bash
brew install xcodegen isync notmuch
xcodegen generate
xcodebuild -project Vireo.xcodeproj -scheme Vireo -configuration Debug \
  -derivedDataPath build/dd -clonedSourcePackagesDirPath build/spm \
  CODE_SIGN_IDENTITY="-" build
open build/dd/Build/Products/Debug/Vireo.app
```

Full instructions — prerequisites, the signing override explained, testing
against a throwaway mail store, and the four test layers — are in
[CONTRIBUTING.md](CONTRIBUTING.md).

Vireo ships no Google OAuth client ID — not in source builds and not in the
released binaries. Use app-password auth, or register your own Google client
and paste it into Settings ▸ Servers ▸ Gmail; both are documented in
[OAUTH.md](OAUTH.md).

## Code layout

| Path | Responsibility |
|------|----------------|
| `App/` | `VireoApp` (scene, RootView), `AppState` (the store), `Theme`, `DebugLog` |
| `Models/` | `Account`, `MailServer`, `MailGroup`, `MailConfig`, `Message`, `ParsedMessage`, `ThreadSummary`, `Contact` |
| `Backend/Notmuch/` | `NotmuchClient` (CLI→JSON: search/show/address/raw), `NotmuchQuery` builder |
| `Backend/Sync/` | `MbsyncConfig` (generates .mbsyncrc), `MbsyncRunner` (sync+reindex), `Subprocess` |
| `Backend/Send/` | `Mailer` (MIME build), `SMTPClient` (submit/verify, XOAUTH2) |
| `Backend/Net/` | `IMAPClient` (mail ops, auth verify), `Connectivity` (TLS reachability) |
| `Backend/Auth/` | `OAuthService` (Gmail PKCE flow), `OAuthClient` (BYO/embedded creds) |
| `Backend/Keychain/`, `Backend/BundledTools` | Keychain; bundled-binary + app-support paths |
| `Features/Reader/` | `ReaderView`, `HTMLSanitizer` (SwiftSoup), `MailWebView`, `NativeMessageBody` |
| `Features/Compose/` | `ComposeView`, `RecipientTokenField`, `FormatBar`, `Editor/*` (NSTextView rich editor) |
| `Features/{Sidebar,MessageList,Settings,Search}/` | Sidebar source list, thread list, settings, search translation |
| `UI/` | Shared components: `HoverRow`, `HoverIconButton`, `LabeledField`, `StatusIndicator`, `FlowLayout`, `WebViewPool` |

Config lives at `~/Library/Application Support/Vireo/`; mail + the notmuch DB
live at `~/Mail`. Passwords live in the macOS Keychain (see SECURITY.md §3 for
the complete data-at-rest map, including the caveats).

## Privacy & security

[SECURITY.md](SECURITY.md) is the document of record: the threat model, a
table of every network connection the app can make and what's in it, where
your data sits on disk, the supply chain, and a frank list of known gaps.
The short version: no analytics, no telemetry without opt-in, no Vireo server
in the mail path, remote mail content blocked by default.

To report a vulnerability: matt@mattblum.com (see SECURITY.md §4).

## Feedback & support

- **In-app:** Help ▸ Report an Issue… (attaches version info only with your
  consent, shows you exactly what it sends).
- **Email:** matt@mattblum.com.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md). [DESIGN.md](DESIGN.md) and
[STYLEGUIDE.md](STYLEGUIDE.md) are binding for UI work;
[ARCHITECTURE.md](ARCHITECTURE.md) is binding for anything touching mail
operations, sync, or performance. Good first contributions are listed at the
end of CONTRIBUTING.md.

Maintainer-only docs (release pipeline, internal status) live outside this
repository; `Packaging/README.md` covers the parts you need to build and
package Vireo yourself.

## License

Vireo is free software, licensed under the
[GNU General Public License v3.0](LICENSE). The bundled `mbsync` and `notmuch`
are GPL as well; their source and the scripts that build and bundle them are
in `Packaging/`. (GPL + the sandbox requirement are also why Vireo is
distributed directly rather than through the Mac App Store.)
