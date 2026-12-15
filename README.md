<p align="center">
  <img src="Vireo/Assets.xcassets/AppIcon.appiconset/icon_256.png" width="88" height="88" alt="Vireo app icon">
</p>

<h1 align="center">Vireo</h1>

<p align="center"><strong>An inbox you can think in.</strong><br>
A native, open-source email client for macOS. Fast search, calmer reading, and mail you control.</p>

<p align="center">
  <a href="https://dearvireo.com/download"><strong>Download for Mac</strong></a> ·
  <a href="https://dearvireo.com/docs/"><strong>Vireo Docs</strong></a> ·
  <a href="#build-from-source">Build it yourself</a> ·
  <a href="https://github.com/mcblum/Vireo/issues">Report an issue</a>
</p>

<p align="center">
  <a href="https://github.com/mcblum/Vireo/releases"><img alt="Latest release" src="https://img.shields.io/github/v/release/mcblum/Vireo?include_prereleases&sort=semver&label=release&color=4c7a5a"></a>
  <img alt="macOS 14 Sonoma or later, Apple Silicon" src="https://img.shields.io/badge/macOS-14%2B%20%C2%B7%20Apple%20Silicon-555?logo=apple&logoColor=white">
  <a href="LICENSE"><img alt="License: GPL-3.0" src="https://img.shields.io/badge/license-GPL--3.0-555"></a>
</p>

<img src="docs/screenshots/inbox-dark.webp" alt="Vireo in dark mode: account groups and saved searches on the left, messages in the middle, and a readable design conversation on the right." width="1200">

<p align="center"><sub>Real app captures with a synthetic demo mailbox. No personal mail.</sub></p>

Email is where everything lands. Vireo gives you a quieter place to sort it out:
find the message, read the conversation, write the reply, get on with your day.

Your mail syncs directly from your provider to your Mac. Search runs locally.
The source is here to inspect, change, and build for yourself.

## Try Vireo

**[Download Vireo for macOS](https://dearvireo.com/download)** and drag it into
Applications. The signed, notarized release includes its mail and search engines;
no Homebrew or Terminal setup is needed. Updates arrive through Sparkle from
Vireo's release server. Public copies of the DMGs and release notes are on
[GitHub Releases](https://github.com/mcblum/Vireo/releases).

New to Vireo? [Vireo Docs](https://dearvireo.com/docs/) covers account
setup and using Vireo day to day.

**Vireo is beta software.** Expect rough edges. Start with a non-critical account
if you're evaluating it, and [tell us where it gets in your way](https://github.com/mcblum/Vireo/issues).

| What you need | Details |
| --- | --- |
| Mac | macOS 14 Sonoma or later; packaged releases require Apple Silicon. |
| Mail account | An IMAP account with SMTP for sending. Vireo is a client for your existing provider, not an email service. |
| iCloud | Use an [app-specific password](https://support.apple.com/102654). |
| Gmail | Use an eligible account's [app password](https://support.google.com/accounts/answer/185833), or bring your own Google OAuth client. **No shared Google OAuth credentials ship in source or release builds.** [Setup guide →](OAUTH.md) |
| Other providers | Standard IMAP/SMTP, including Fastmail and self-hosted servers. Proton Mail requires Bridge. See the [connection and TLS details](SECURITY.md). |

Apple Intelligence features require a supported Mac and macOS version with Apple
Intelligence enabled. They're optional; ordinary email doesn't require an AI provider.

## A quick look

### Find it. Keep finding it.

Full-text search is powered by **notmuch and Xapian**, over mail stored on your
Mac. Search downloaded messages offline, narrow results with query chips, or
use raw notmuch queries when you want more control.

Save a search as a **Nest** and give it a home in the sidebar. School messages,
a client, the book club: one click gets you back to what matters.

![A School Nest gathers messages from one domain, with its filter visible above the list and the field-trip conversation open.](docs/screenshots/saved-search-dark.webp)

### Less formatting. More conversation.

Reader view sanitizes and reflows incoming HTML into consistent typography.
Designed emails open in Original, with the sender's layout. Flip either one and
Vireo remembers that sender's choice. Remote content stays blocked until you
choose to load it.

Write with a focused composer: Markdown shortcuts, attachments, signatures,
reusable templates, and separate compose windows when you need more room. Type
`/` anywhere in the body for formatting, emoji, and your saved templates, without
reaching for the toolbar. When plain text isn't enough, edit the message as HTML
with a live preview beside the code, and save designs as templates.

![Vireo's dark-mode composer writing a new message beside the open conversation, with the slash-command menu open below the cursor showing formatting options: bulleted and numbered lists, block quote, headings, code block, plain text and small print.](docs/screenshots/compose-dark.webp)

### Make the routine parts easier.

- **Bring accounts together.** Group personal and work accounts without juggling windows.
- **Write to anyone.** Recipient suggestions come from your mail, your Mac's Contacts (if you allow it, read-only and local), and people you add yourself. Drag a recipient between To, Cc, and Bcc.
- **Triage from the keyboard.** Move through messages, reply, archive, and flag without reaching for a menu.
- **Come back at the right time.** Snooze conversations, set reminders, and schedule replies. Send Later requires Vireo to be running; overdue messages send at next launch.
- **Build your own rules.** Workflows match incoming mail and take actions such as filing, tagging, flagging, and notifying. [Explore workflows →](WORKFLOWS-GUIDE.md)
- **Choose whether AI belongs here.** Optional summaries and screening can use Apple Intelligence, your own Ollama instance, or a provider you configure.
- **Connect your tools.** An opt-in local MCP server lets compatible agents work with Vireo. Connected agents have their own processing and privacy behavior.

## Your mail. Your machine. Your choice.

**No Vireo-operated server sits between you and your mail provider.** Messages
live in a standard Maildir and search uses a local notmuch index. Your archive
isn't locked into a proprietary storage format.

| By default | When you choose to enable it |
| --- | --- |
| Direct connections to your mail providers and the update feed | AI tasks can send message content to your selected provider. Local and cloud providers have different privacy properties. |
| No analytics or always-on telemetry | Optional crash reporting sends diagnostics to a Vireo-operated service. |
| Remote email content blocked | Loading remote content contacts the sender's content hosts. |
| MCP disabled | Connected agents can access mail through the local server; their own tools or models may process it elsewhere. |

**Open source makes these claims inspectable.** The [security documentation](SECURITY.md)
traces behavior to source files and describes the threat model, network destinations,
data on disk, and known limitations. Vireo isn't sandboxed, and local mail isn't
independently encrypted by the app.

## Built on tools that already know email

```text
Your mail provider
       │
       │ IMAP · mbsync
       ▼
Local Maildir ── notmuch / Xapian ── Vireo · SwiftUI + AppKit
                                           │
                                           └── SMTP ── Your mail provider
```

Vireo combines a native Mac interface with **mbsync** for synchronization and
**notmuch / Xapian** for indexing and search. Read the
[architecture guide](ARCHITECTURE.md) for the sync pipeline, data flow, and
performance constraints.

## Build from source

You'll need **full Xcode 15.3 or later**, macOS 14+, and Homebrew. Command Line
Tools alone aren't sufficient. Packaged releases are arm64; Intel source-build
caveats are covered in [CONTRIBUTING.md](CONTRIBUTING.md).

```bash
git clone https://github.com/mcblum/Vireo.git
cd Vireo
brew install xcodegen isync notmuch
xcodegen generate
xcodebuild -project Vireo.xcodeproj -scheme Vireo -configuration Debug \
  -derivedDataPath build/dd -clonedSourcePackagesDirPath build/spm \
  CODE_SIGN_IDENTITY="-" build
open build/dd/Build/Products/Debug/Vireo.app
```

The signing override creates an ad-hoc signed development build without a paid
Apple Developer account. For signing details, safe iteration with a throwaway
mail store, and tests, follow the [contributor guide](CONTRIBUTING.md).
Gmail authentication is documented separately in [OAUTH.md](OAUTH.md).

## Help make email better

You don't have to write Swift to contribute. A clear bug report, a reproducible
provider setup problem, or a confusing sentence in the docs is a useful start.

- **Found a bug?** [Open an issue](https://github.com/mcblum/Vireo/issues) with your Vireo/macOS versions, steps, and expected behavior. Remove private mail and credentials from screenshots and logs.
- **Have a fix?** Read [CONTRIBUTING.md](CONTRIBUTING.md), then open a focused pull request. For a larger change, start with an issue so we can agree on scope.
- **Changing the interface?** Start with [DESIGN.md](DESIGN.md) and [STYLEGUIDE.md](STYLEGUIDE.md).
- **Touching sync or performance?** Read [ARCHITECTURE.md](ARCHITECTURE.md) and [TESTING.md](TESTING.md).
- **Found a security issue?** Email [security@nationalmachine.io](mailto:security@nationalmachine.io) privately; see [SECURITY.md](SECURITY.md).

You can also use **Help → Report an Issue…** inside Vireo or email the maintainer.

## License

Vireo is free software under the [GNU General Public License v3.0](LICENSE).
Bundled components retain their own licenses; see [Packaging](Packaging/README.md)
for build and distribution details.

---

**Give your inbox a better nest.** [Download Vireo](https://dearvireo.com/download) ·
[Visit the website](https://dearvireo.com) ·
[Vireo Docs](https://dearvireo.com/docs/) ·
[Browse releases](https://github.com/mcblum/Vireo/releases)

