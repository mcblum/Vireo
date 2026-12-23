# Vireo Security & Privacy

Vireo is a macOS email client built as a thin SwiftUI shell over bundled
`mbsync` (IMAP → local Maildir) and `notmuch` (local index and tags). There is
no Vireo-operated server in the mail path: your mail moves between your Mac and
the mail providers you configure, and everything else — search, tags, drafts,
spam filtering — happens locally.

This document is the receipts. Every claim below names the source file that
implements it, so you can check it against the code instead of taking our word
for it. Where behavior depends on a setting, the exact Settings pane is named.
Where the current code weakens the story, that is stated plainly in
[Known gaps](#known-gaps--roadmap) rather than papered over.

The one-sentence posture: **by default, the app talks to your mail servers and
its update feed, and nothing else; every other destination is opt-in, listed
exhaustively below.**

---

## 1. Threat model

### What Vireo defends against

- **Network observers.** All mail-protocol connections are TLS. The bundled
  `mbsync` is configured `TLSType IMAPS` (implicit TLS; `TLSType STARTTLS`
  for servers set to that mode) with certificate verification against the
  system trust store — Vireo exports the macOS root store (including
  admin-installed private CAs) to a CA bundle for the bundled OpenSSL
  (`Backend/BundledTools.swift`, `ensureCABundle`). The app's own SMTP/IMAP
  connections use Network.framework's default TLS with system certificate
  validation; no code disables verification (grep
  `Backend/Send/SMTPClient.swift`, `Backend/Net/IMAPClient.swift`,
  `Backend/Net/StartTLS.swift` — there is no
  `sec_protocol_options_set_verify_block`). Servers can use implicit TLS
  (IMAPS/SMTPS, the default) or STARTTLS (`Backend/Net/StartTLS.swift`): the
  connection opens in plaintext and upgrades in place to the same
  default-validated TLS **before any credentials are sent**; a server that
  doesn't offer or refuses the upgrade — including a MITM stripping the
  capability — fails the connection. There is no plaintext-auth fallback,
  ever, and plaintext IMAP/SMTP is not supported
  (`VireoTests/StartTLSProtocolTests.swift` pins the wire sequence). The one
  plaintext transport in `SMTPClient` is a test seam
  (`plaintextLoopbackForTesting`) that no app code sets and that refuses
  any host other than this Mac's loopback address, so it cannot carry
  credentials off the machine (`VireoTests/SMTPDialogueTests.swift` pins the
  refusal).
- **Tracking via HTML mail.** The message renderer (`Features/Reader/MailWebView.swift`)
  loads mail with a WebKit content rule list that **blocks every network
  request** (`[{"trigger":{"url-filter":".*"},"action":{"type":"block"}},
  {"trigger":{"url-filter":"^cid:"},"action":{"type":"ignore-previous-rules"}}]`
  — the `cid:` exemption is the message's own embedded images, served locally
  by `CIDSchemeHandler` from its MIME parts, no network) until you click
  "Load images" — a choice remembered per thread **for the session only**
  (relaunch re-asks), and durable only via an explicit per-sender
  "Always Show … Like This" rule (`Features/Reader/ReaderViewMemory.swift`;
  row 10). Tracking pixels, remote CSS, and remote fonts are all covered
  because the block is at the network layer, not an `<img>` filter.
- **Active HTML content.** JavaScript is disabled in the message web view
  (`allowsContentJavaScript = false`, `MailWebView.swift`). Documents are
  loaded with `baseURL: nil`, so relative references resolve nowhere. Clicking
  a link never navigates inside the mail view — `http`/`https`/`mailto` links
  are handed to your default browser, and any other scheme a message links to
  (`file:`, `javascript:`, …) is cancelled outright; the in-view navigation is
  cancelled either way (`MailWebView.Coordinator.decidePolicyFor`, allowlist in
  `clickAction`). In Reader view, sender HTML is
  additionally rewritten to an allowlisted semantic skeleton by SwiftSoup
  (`Features/Reader/HTMLSanitizer.swift`). In "Original" view the sender's raw
  markup is rendered — see Known gaps.
- **A malicious or compromised update feed.** Updates come via Sparkle with a
  pinned EdDSA public key (`SUPublicEDKey` in `project.yml`); release DMGs are
  Developer ID-signed, notarized, and stapled (`Packaging/sign-and-notarize.sh`).
  An attacker who controls the feed host still cannot ship an update that
  isn't signed with the private EdDSA key.
- **Vireo's own developer.** There is no account system, no analytics SDK, and
  no always-on telemetry. Crash reporting exists but is opt-in, default-off,
  and never initializes for users who haven't enabled it
  (`App/Telemetry.swift` — the SDK is not even started unless
  `diagnostics.enabled` is true in config).

### What Vireo explicitly does NOT defend against

- **Your mail provider.** Vireo is an IMAP client. Your provider stores and
  can read your mail by definition; Vireo trusts the servers you configure.
- **Other software running as your macOS user.** The app is **not sandboxed**
  (`Vireo.entitlements`: `com.apple.security.app-sandbox: false` — it shells
  out to bundled `mbsync`/`notmuch`, which the sandbox forbids). Your mail
  lives as plain files in `~/Mail`, and credential files under
  `~/Library/Application Support/Vireo/tokens/` are protected only by POSIX
  permissions (0600, dir 0700). Any process running as you can read them, the
  same way it can read your Maildir, your browser profile, or your Documents.
  Vireo does not attempt to defeat same-user malware; no unsandboxed app can.
- **Physical access without FileVault.** Nothing Vireo writes is encrypted at
  rest beyond what FileVault provides (see §3). Turn FileVault on.
- **The LLM endpoint(s) you configure.** If you enable the optional assistant and
  point it at an API server, message content is sent to that server (§2). Vireo
  cannot vouch for a server you chose. This includes every provider added under
  Settings ▸ Assistant ▸ AI Providers — Ollama boxes, OpenAI-compatible
  endpoints (`api.openai.com` or any compatible host you enter), and the Claude
  API (`api.anthropic.com`) — each of which receives the same per-task message
  content as the built-in engine when a task is assigned to it. Provider API
  keys are stored in the macOS Keychain (`AIProviderKeyStore`), never in
  config.json. (The on-device Apple Intelligence backend, selectable since
  0.0.40, has no server in the loop — model calls never leave the Mac.)
- **Google, if you use Gmail OAuth.** The OAuth flow talks to
  `accounts.google.com` / `oauth2.googleapis.com` (`Backend/Auth/OAuthService.swift`).
  Gmail OAuth uses the Google OAuth client you configure and protects the
  authorization code exchange with PKCE. See [OAUTH.md](OAUTH.md).

---

## 2. Data egress receipts

Complete list of every network connection this app can initiate. "Default"
means the state on a fresh install with one mail account configured.

| # | Destination | Trigger | What is sent | Default | Where to turn it off |
|---|-------------|---------|--------------|---------|----------------------|
| 1 | **Your IMAP server(s)** (hosts you configure) | Auto-sync every 5 min by default (user-settable 1–120 min in Settings ▸ Appearance; `App/SyncInterval.swift`), the ↻ button, queued mail ops (trash/move/spam routing via `UID MOVE`, sent-copy `APPEND`, draft-copy `APPEND` to your Drafts folder when a draft is minimized/pop-outed/stashed — scheduled Send Later drafts included), and — when the server advertises it — one persistent read-only IMAP IDLE connection per account listening for new INBOX mail (`Backend/Sync/IdleEngine.swift`; Settings ▸ Advanced ▸ "Instant new mail") | IMAP protocol: credentials (or XOAUTH2 token), full mailbox sync, flag changes, moves, appended sent messages. Since 0.0.57 a spam filing or rescue also stamps the `$Junk` / `$NotJunk` keyword (one `UID STORE` alongside the move, `Backend/Net/IMAPClient.swift`), so servers that read it — Dovecot, Fastmail, Zimbra, Proton — receive the spam judgment itself rather than inferring it from the folder; fail-open, a server that refuses the keyword still gets the move. The IDLE connection authenticates and listens only — it never fetches, moves, or writes | **On** (it's a mail client) | Remove the account (Settings ▸ Accounts); IDLE alone: Settings ▸ Advanced |
| 2 | **Your SMTP server(s)** | Clicking Send; a **scheduled send firing** (Send Later, 0.0.55 — a fire date you chose in the composer; local-only, fires while the app runs, `Backend/Send/ScheduledSendEngine.swift`); "verify" when saving an account | Credentials/token + the message you wrote, to your own submission server. **Inline body images are scrubbed before they ride along**: identifying metadata (GPS, EXIF capture data, camera make/model, IPTC, Apple maker notes) is stripped by default — lossless ImageIO container copy, pixels untouched (`Features/Compose/Editor/InlineImageSizing.swift`); images the user resized are additionally re-encoded to the chosen size. The composer shows a band whenever a body image carries such metadata, and its **Keep Metadata** button is the per-draft opt-out (choice persists with the draft) | **Strip** | The band's Keep Metadata button (per draft) |
| 3 | **Your IMAP/SMTP host, TLS probe** | Saving/testing a server in Settings ▸ Servers | TLS handshake to host:port only — no credentials, no data (`Backend/Net/Connectivity.swift`). For a STARTTLS-mode server the probe is a bare TCP connect (the TLS layer only exists after an in-protocol upgrade); the full upgrade is exercised by account verification | On save only | — |
| 4 | **accounts.google.com** (in your browser) + **oauth2.googleapis.com** (in-app POST) | Clicking "Sign in with Google…" on an OAuth account; then a token refresh before each sync/send | OAuth authorization (browser); client ID/secret + PKCE verifier + refresh token → access token (`Backend/Auth/OAuthService.swift`) | Off until you choose OAuth auth | Use password auth instead (Settings ▸ Accounts) |
| 5 | **starfish.nationalmachine.io** (Sparkle update feed) | ~4 s after launch, then roughly every 30 min (`App/Updater.swift` registers `SUScheduledCheckInterval: 1800`); DMG download when an update is found | HTTP GET of `appcast.xml`. The request exposes your IP and a User-Agent carrying the app name/version and Sparkle version. Sparkle's system-profile reporting (`SUEnableSystemProfiling`) is **not** enabled — no hardware/locale profile is sent | **On** | Settings ▸ Updates ▸ "Check for updates automatically" (covers the scheduled checks AND the launch check); manual Vireo ▸ Check for Updates… always available |
| 6 | **whoops.dearvireo.com** (self-hosted GlitchTip; no third-party service) — crash, stall & hang reports | A crash on a previous run, a main-thread stall ≥ 700 ms of awake time (rate-limited to one per 5 min; time the Mac spent asleep never counts), or macOS handing Vireo its MetricKit hang diagnostics (at most about daily; the 3 longest hangs per delivery, `App/HangDiagnostics.swift`), **only when opted in** | Stack trace, app version/build, macOS "production/development" tag, stall duration, and a `last_operation` tag naming the *category* of the last activity-log line (`sync`, `list`, `reload`, `folders`, …) — an allow-list of literals from Vireo's own source, anything else reads `other`, so it cannot carry a subject, sender, address or path (`App/StallAttribution.swift`). A hang report carries MetricKit's call-stack tree — binary names and UUIDs, addresses and offsets, unsymbolicated — capped at 64 KB per hang (other threads dropped first, the whole tree omitted if the hung thread alone is larger), plus the hang duration and the build that hung. Scrub list (`App/Telemetry.swift`): `sendDefaultPii = false`, `beforeSend` sets `event.user = nil` and `event.request = nil`; tracing and session tracking disabled. No mail content, addresses, or subjects — unless "Invasive diagnostics" is also on, which adds the last ~25 activity-log lines and current-view context that **can contain subject lines and sender names** (stated in that toggle's own caption) | **Off** (SDK never initializes; the MetricKit subscriber is registered only while it runs) | Settings ▸ Diagnostics (main toggle; "Invasive diagnostics" in the same pane, separately default-off) |
| 7 | **whoops.dearvireo.com** — Help ▸ Report an Issue… | You clicking **Send** on the form (works even with diagnostics off — the click is the consent for that one payload) | Your typed description; optionally your reply email; optionally app version, macOS version, and Mac model (e.g. "Mac15,6" — which hardware, not whose), attached only if the form's consent switch is on. The form shows the exact values before sending (`App/IssueReporter.swift`; payload shape pinned by `IssueReporterTests.testPayloadNeverGrowsUnauditedKeys`) | Nothing sent until you click Send | Don't use the form (an email fallback is offered) |
| 8 | **Your LLM endpoint(s)** (URLs you enter; e.g. your own Ollama server). Since 0.0.40, Settings ▸ Assistant can instead select **on-device Apple Intelligence** (FoundationModels, `Backend/LLM/AppleIntelligenceClient.swift`) — same assistant, **zero network egress**, mail content never leaves the Mac; this row's traffic occurs only on server-backed engines. Settings ▸ Assistant ▸ **AI Providers** can add further engines — Ollama (`Backend/LLM/LLMClient.swift`), OpenAI-compatible endpoints (`Backend/LLM/OpenAIChatClient.swift`), the Claude API (`Backend/LLM/AnthropicChatClient.swift`) — and assign them per task (detection / summaries / compose); an assigned task's content in the next column goes to THAT provider's host instead. Provider API keys ride only in request headers and live in the macOS Keychain (`Backend/LLM/AIProvider.swift`), never in config.json | New-mail spam/phishing scan and optional summaries, once the assistant is enabled **and** an engine is chosen (`LLMConfig.isConfigured` = enabled AND either the on-device backend or a non-empty Base URL; the app is LLM-dormant otherwise); and (since 0.0.38) a workflow `llm` action firing — only on a workflow you approved at enable time, within its per-workflow daily call budget | **Message content goes to this server — say it plainly:** sender, subject, and a cleaned excerpt of the message body per scanned message — up to the Settings ▸ Assistant "Message text per scan" budget (default 2,000 characters, user-settable 500–12,000; over-long bodies keep their beginning and ending, middle trimmed) — plus brief thread-context snippets and your correction notes (`Backend/LLM/LLMClassifier.swift`, `Backend/LLM/LLMClient.swift`). Every call is recorded in the Assistant activity view so you can audit exactly what it saw and decided. **Compose assist** (the composer's sparkles menu) sends, per verb click: your draft text or selection, your typed instruction, the To/subject/sender-name context, the message being replied to or forwarded (capped at 2,500 characters), and — once learned — the one-sentence writing-style sketch (`Backend/LLM/ComposeAssist.swift`); these go to the compose-assigned provider, and on on-device Apple Intelligence nothing leaves at all. **Translate** (the reader's translate menu and the composer's Translate verb) sends the message or draft text (capped at 12,000 characters) to the translate-assigned provider — each finished translation is stored locally in `assist.sqlite` per message + language, so the same text is sent at most once. **Writing style** (`Backend/LLM/WritingStyle.swift`): by default the sketch is built **on this Mac** by a deterministic analyzer — your sent mail is read locally and nothing leaves; only if you explicitly assign a provider under Settings ▸ AI Assistant ▸ Writing style do short sent-mail excerpts (at most 8 × 600 characters) go to THAT model to write the profile. The sketch itself is the only style data compose calls ever carry, the master toggle stops both the analysis and its use, and all assist results (translations, rewrite results, sketches) persist only in the local `assist.sqlite`. For workflow `llm` actions the prompt template governs egress exactly like row 12: only the fields it names are sent, and **the full message text (plain-text, capped ~8,000 chars) leaves only if the prompt names `{{body}}`**. Every call is appended to `llm-calls.jsonl` (request + raw response) and receipted in the workflow activity view. No budget approval (`llmBudget` unset) or exhausted budget ⇒ the call is skipped — fails closed, zero traffic (`Backend/Workflows/WorkflowEngineLLM.swift`) | **Off** — no engine is preconfigured; on the API backend an empty Base URL = zero LLM traffic (on-device generates none by construction) | Settings ▸ Assistant (disable; clearing the Base URL silences only the API backend — the on-device backend runs without one, with zero egress); per workflow: disable it or remove the llm action (Settings ▸ Workflows) |
| 9 | **A sender's unsubscribe URL** (and its redirect hops) | You clicking Unsubscribe on a subscription, or clicking the sender's known unsubscribe link in a message | For RFC 8058 one-click lists: one POST (`List-Unsubscribe=One-Click`) to the URL the sender put in their own header — this reveals your IP to the sender (`Backend/Net/UnsubscribeEngine.swift`). The silent POST only ever targets **https** URLs (RFC 8058 mandates it; enforced at parse time in `Models/ParsedMessage.swift`, `UnsubscribeInfo`, and re-checked at the decision point via `silentOneClickURL` so a legacy stored entry can't sneak an http target through) — an `http://` header URL takes the browser hand-off path below instead. Non-one-click lists open the page in your browser; **since 0.0.49 that hand-off is preflighted first**: system-DNS lookups of the link's host, then HEAD requests that walk the link's redirect chain (up to 5 hops, system DNS; when a server refuses HEAD with 405/501 the hop is retried once as a status-only GET whose response body is abandoned unread — in every case the same hosts and requests your browser was about to make, nothing more) so a DNS-filtered landing page gets the blocked dialog instead of a dead tab. When the chain's terminal page answers 2xx, the subscription row is marked unsubscribed optimistically (labeled as such in the attempt log; the row menu reverses it) — a UI state change, not additional egress. On that blocked dialog, "Unsubscribe for Me" / "Fetch Page for Me" / "Confirm for Me" send the POST / a page GET / one detected confirm-form submission through the dialog's DoH resolver. When Settings ▸ Subscriptions selects a non-system resolver, one-click DNS goes to that DoH provider (Cloudflare, Google, or Quad9 — the unsubscribe HOSTNAME is revealed to it, `Backend/Net/UnsubscribeTransport.swift`); every other connection the app makes keeps using system DNS | Only on click | Don't use the button or the message's unsubscribe link; resolver choice defaults to system DNS |
| 9a | **Your blocked-page webhook** (a URL you enter in Settings ▸ Subscriptions) | You clicking "Unblock via Webhook" on the blocked-unsubscribe dialog — never automatic | A JSON event naming the blocked host, the unsubscribe URL, and the sender address (`UnsubscribeEngine.blockedWebhookPayload` — the exact payload is displayed in Settings). Typing the URL is the egress authorization, the workflow-webhook model; plain system DNS on purpose (the target is typically ON the filtered LAN) | **Off** — no webhook is preconfigured | Clear the webhook URL in Settings ▸ Subscriptions |
| 10 | **Sender-controlled image hosts** | You clicking **Load images** on a message; or a message from a sender you explicitly saved an always-load-images view rule for (the pin menu beside the Reader/Original toggle) | Whatever remote resources that message references — including tracking pixels; that is inherent to loading remote images. Blocked by default at the network layer. A click is remembered per thread **for the session only** (returning to the thread keeps it loaded; relaunch re-asks); the per-sender image rule is durable (`reader-sender-prefs.json`), saved only by an explicit "Always Show … Like This" / "Save Current View", and removable from the same menu. Flipping the Reader/Original toggle (0.0.85) also records that sender's view mode in the same file, but never turns image loading on (`ReaderViewMemoryStore.rememberViewMode`) | **Blocked** | It's already off; the button/pin menu are the opt-ins; remove a sender rule via the pin menu |
| 10a | **Image hosts your own HTML draft points at** | You clicking **Load Images** in the compose source/preview editor (HTML mode, 0.0.81) — never automatic | Whatever remote resources the markup you are composing references, typically a designed template's images on its vendor's CDN. Same mechanism and same default as row 10: `MailWebView` renders the draft through the reader's Original-mode path, with JavaScript off and a `WKContentRuleList` blocking every remote load until you ask (`Features/Compose/HTMLSourceEditor.swift`). The button only appears when the draft actually references an `http(s)` image. Unlike row 10 the choice is per-editing-session and never remembered — there is no per-sender rule here, because the sender is you | **Blocked** | Don't press Load Images; closing and reopening the draft blocks again |
| 11 | **Your default browser / OS handlers** | Clicking a link in a message, a `mailto:`, "Open System Settings", the Gmail app-passwords help link | Nothing is fetched by Vireo — the URL is handed to macOS (`NSWorkspace.open`) | On click | — |
| 12 | **Workflow webhook hosts** (HTTPS URLs you or your agent configure, e.g. hooks.slack.com) | A workflow with a `webhook` action firing on a matching message (since 0.0.36; `Backend/Workflows/WorkflowWebhook.swift`) | The rendered template body — only the fields it names: `{{subject}}`, `{{from}}`, `{{fromAddress}}`, `{{to}}`, `{{date}}`, `{{messageID}}`, `{{snippet}}` (first ~200 chars), `{{summary}}` (the assistant's one-liner), and `{{body}}` — **the full message text, plain-text, capped ~8,000 chars — leaves the machine if and only if the template names it**. HTTPS only; 10s timeout; 3 attempts then drop. Every firing is logged to the workflow activity view | **Off** — each distinct HOST must be explicitly authorized in the enable-workflow confirmation; unauthorized hosts fail closed. Webhooks are rate-capped per run (50/arrival tick, 20/retroactive apply) | Settings ▸ Workflows (disable the workflow, or Revoke the host under "Webhook access") |

| 13 | **A spam sender's abuse desk** (`abuse@…`, derived from the message's own headers) — and **SpamCop** when you configure a submit address | You clicking **Send Report** on the Report Spam… review sheet (0.0.57; `Backend/Spam/AbuseReportEngine.swift`). Never automatic, never on marking spam — only that button | An RFC 5965 abuse report **sent through your own SMTP server** (so row 2 applies as well), From your own account address: your address, the reported domain, the arrival date, and **the complete original message including every header** attached (over 1 MB, the full header block goes instead of the whole message, and the report says so). SpamCop, when ticked, gets a **separate message** with the original attached — never a Cc on the complaint. **No lookup traffic:** recipients come from `Authentication-Results` / `DKIM-Signature` / `Return-Path` already on disk, resolved through a bundled static provider table (`Backend/Spam/ProviderDirectory.swift` — e.g. a Microsoft 365 tenant routes to Microsoft's abuse desk) — Vireo makes no RDAP, whois, or Abusix query. The report also states what YOUR OWN mail server concluded (`dkim=fail` domains and a `dmarc=fail`, read from the `Authentication-Results` header it wrote) — no verdict is computed locally, it is quoted. Recipients are offered ONLY when your own server verified the evidence (dkim=pass / spf=pass) or the domain maps into the provider table; provider contacts resting on a sender-written claim start **unchecked**, and when nothing qualifies the Report Spam… verb is disabled — no report can be aimed at a domain a spammer merely named (`Backend/Spam/SpamForensics.swift`). The sheet shows each recipient's evidence and the exact bytes it will submit | **Off** — nothing is sent until you click Send Report; SpamCop has no address preconfigured | Don't use Report Spam…; clear the SpamCop address in Settings ▸ Subscriptions |

**Inbound, for completeness:** Settings ▸ MCP can start an in-app MCP server so
local AI agents can drive Vireo. It is **off by default** and binds
`127.0.0.1` only (`requiredLocalEndpoint` pins loopback,
`Backend/MCP/MCPServer.swift`) — never reachable off-box. Any request carrying
an `Origin` header is refused with 403 (the MCP spec's Origin check): a browser
page can be pointed at 127.0.0.1 via DNS rebinding, but browsers always stamp
such requests with an Origin header and native MCP clients never send one.
Optionally
(Settings ▸ MCP ▸ Require authentication, since 0.0.34) it also demands a
Keychain-held bearer token on every request; see Known gap #4 for why that's
opt-in rather than forced. Since 0.0.36 the MCP surface includes workflow
tools (`list/upsert/delete/test/apply/enable/disable_workflow`) — an agent
can PROPOSE a standing automation, but every MCP-created/updated workflow is
saved **disabled + pending review** and cannot run until it is enabled: by a
human in Settings ▸ Workflows, or — only for a workflow whose enabling
requires NO new egress grant — via `enable_workflow`, only with the user's
confirmation relayed from conversation (`confirm: true` is required, and the
tool's refusal tells the model to ask the user first, never to confirm
preemptively). Any enable that would grant new consent — a webhook host, a
model-call budget — still happens only in Settings, where the app shows the
user exactly what would leave the machine; `enable_workflow` returns a
structured refusal there, never the grant (same posture as "no tool sends
mail"). Retroactive applies (`apply_workflow`) additionally require the
workflow to be enabled — a disabled workflow gets a structured refusal,
never a path around the enable gate — plus the same relayed `confirm: true`
handshake (an apply acts on existing mail, so the user's explicit go-ahead
is asked for in conversation), and a required, explicit `scope` (a
message-count/age bound or an explicit id list) that composes with the
condition via AND only, so an apply can never silently widen to "everything
that matches". MCP-proposed workflows that add or change `llm` actions
additionally lose their model-call approval — the human re-grants it at
enable.

**Not in the app at all:** no analytics, no ad SDKs, no favicon or avatar
fetching (contact photos come from your local macOS Contacts, with the
standard permission prompt), no fonts or resources fetched from CDNs, no
"phone home" on first launch. The full list of network call sites is
enumerable: grep the tree for `URLSession`, `NWConnection`, and `Process(` —
the table above is what you'll find.

---

## 3. Data at rest

Everything lives on your Mac. Locations (all relocatable for testing with
`VIREO_DATA_DIR` — see `Backend/BundledTools.swift`):

| Data | Location | Protection |
|------|----------|------------|
| Mail (full RFC 822 messages, attachments) | `~/Mail/<account>/…` (Maildir) | Plain files. FileVault + POSIX only |
| Vault backups (hardlinked copies of every message — **including mail since deleted from the server**, kept until retention pruning; `Backend/Sync/VaultKeeper.swift`, `VaultRetentionSweeper.swift`) | `~/Mail/Vault/<account>/…` + a sidecar SQLite index/tombstones DB in `…/Vireo/` (`Backend/Sync/VaultStore.swift`) | Plain files. FileVault + POSIX only. **Default ON**; off-switch + retention in Settings ▸ Backups |
| Search index + tags | `~/Mail/.notmuch/` (Xapian) | Plain files — the index contains your mail's full text |
| Account passwords (canonical) | macOS **Keychain**, one item per account (`Backend/Keychain/Keychain.swift`) | Keychain encryption |
| Gmail OAuth refresh token (canonical) | Keychain (`Vireo-oauth-refresh`) | Keychain encryption |
| **Working copies of credentials** | `~/Library/Application Support/Vireo/tokens/` — per-account files holding the IMAP **password or OAuth access/refresh token in plaintext**, 0600 in a 0700 dir | POSIX permissions + FileVault **only**. This is deliberate: `mbsync` reads credentials via `PassCmd "cat …"` and can't use the Keychain without per-sync prompts (`Backend/Sync/MbsyncConfig.swift`; `OutboxEngine.writeCredentialFile` in `Backend/Send/OutboxEngine.swift`). The Keychain remains the canonical store that seeds these files. See Known gap #1 |
| Config (accounts, servers, hostnames, usernames, LLM base URL, folder roles, groups) | `~/Library/Application Support/Vireo/config.json` | Plain JSON. No account passwords in it (`Models/MailConfig.swift`) |
| **Google OAuth client ID + secret** (the client *you* registered, on the Gmail server) | `…/Vireo/config.json`, on the `Gmail` server entry (`Models/MailServer.swift`) | Plain JSON. This is an **app-registration** credential, not your account password — Google states native apps cannot keep a client secret confidential, which is why the flow uses PKCE and why other open-source clients ship theirs in source. It grants nothing on its own: sign-in still requires your Google consent, and the resulting refresh token goes to the Keychain (row above). Leave it unset and use an app password if you'd rather it not be on disk |
| Drafts (including unsent bodies + inline images; since 0.0.55 also a Send Later fire date, any parked send-failure note, and, beside each record, a `<draft-id>-attachments/` sidecar dir holding staged attachment bytes) | `…/Vireo/Drafts/*.json` + `…/Vireo/Drafts/<id>-attachments/` (`Backend/Drafts/DraftStore.swift`) | Plain files; sidecars deleted with the draft. NOTE: these local files are one of TWO draft copies — the app also best-effort APPENDs draft content to the account's server Drafts folder when a draft is minimized/pop-outed/stashed (`Backend/Send/OutboxEngine.swift`, `serverSaveDraft`; egress row 1), so drafts are NOT local-only |
| Signature bodies (rich text you authored) | `…/Vireo/Signatures/<id>.body` (`Backend/Signatures/SignatureStore.swift`) | Keyed-archive plain files |
| Template bodies (rich text you authored; 0.0.55) | `…/Vireo/Templates/<id>.body` (`Backend/Templates/TemplateStore.swift`) | Keyed-archive plain files |
| Template markup (HTML templates you authored; 0.0.81) | `…/Vireo/Templates/<id>.html` (`Backend/Templates/TemplateStore.swift`) | Plain UTF-8 files. A template is one shape or the other — saving markup removes the keyed archive and vice versa |
| Contacts you added by hand (0.0.81) | `…/Vireo/contacts-book.json` (`Backend/Contacts/ContactBookStore.swift`) | Plain JSON: name + address + the date you added them. Vireo's OWN contacts, separate from the harvested cache and from the macOS address book. Never sent anywhere; deleting the file removes them from autocomplete and nothing else |
| **macOS address book, read only** (0.0.81) | Not stored by Vireo — read live from `CNContactStore` (`Backend/Contacts/SystemContacts.swift`) | With Contacts access granted, names + email addresses are read into memory to feed autocomplete and the trusted-sender allowlist. Read-only and local: nothing is sent anywhere, and nothing is WRITTEN to your address book except by the contact card's explicit "Add to Contacts" action. Enumeration runs only when access is already granted, so it never prompts on its own — the prompt is Settings ▸ Contacts' button. Denying it costs only those suggestions |
| Assistant activity log (sender, subject, verdict, model's raw response, optional one-line summaries) | `…/Vireo/llm-verdicts.json` | Plain JSON |
| Spam filter training data | `…/Vireo/bogofilter/wordlist.db` | Plain file (token statistics derived from your mail) |
| Subscriptions list, contacts cache | `…/Vireo/subscriptions.json`, `contacts-cache.json` | Plain JSON (sender names/addresses) |
| Diagnostics log | `~/Library/Logs/Vireo/vireo.log` — written in Release builds too, capped ~2 MB (`App/DebugLog.swift`) | Created 0600 (owner-only); can contain subject lines and sender names. Before 0.0.34 this lived at `/tmp/vireo.log`; the app deletes the legacy file on first launch |
| UI state (onboarding flag, appearance, Sparkle scheduling) | `UserDefaults` (`~/Library/Preferences/io.nationalmachine.vireo.plist`) | No secrets stored there |

**Nothing Vireo writes is encrypted at rest beyond FileVault**, except the two
canonical Keychain items. If your disk isn't FileVault-encrypted, your mail —
like Apple Mail's, Thunderbird's, or any local client's — is readable by
anyone with the disk. Note the Vault row in particular: with backups on (the
default), a message you delete from the server keeps a plain-file copy on
disk until retention pruning removes it.

---

## 4. Reporting a vulnerability

Vireo is a one-person project, so this section is short and honest:

- **Contact:** security@nationalmachine.io
- **Acknowledgment:** target within 48 hours.
- **No bug bounty.** There is no budget for one. Credit in the release notes
  is gladly given if you want it.
- **Coordinated disclosure requested:** please give a reasonable window to
  ship a fix before publishing details. For anything touching credentials,
  the token files, or the sanitizer/renderer, please use email rather than a
  public issue.

---

## 5. Supply chain

What's inside the app you download, and how it gets there:

- **Bundled helper binaries** — `mbsync` (isync), `notmuch`, and `bogofilter`
  (since 0.0.34), staged into `Vireo.app/Contents/Helpers/` with their
  dependency dylibs (Xapian, GMime, GLib, OpenSSL, Cyrus SASL, talloc, zlib, …)
  vendored into `Contents/libs/` and relinked `@executable_path`-relative via
  `dylibbundler` (`Packaging/build-helpers.sh`). Since 0.0.47 these are **built
  from pinned source** by `Packaging/build-tools-src.sh` (17 packages, versions
  and tarball SHA-256s recorded, `MACOSX_DEPLOYMENT_TARGET=14.0`) — never copied
  from Homebrew. **Honest caveats:** arm64-only, built on the release machine
  rather than in CI, and not yet bit-for-bit reproducible (Known gap #6). They
  are GPL; their source and these build scripts are published per the license
  (`Packaging/README.md`).
- **SASL XOAUTH2 plugin** — built from source vendored in
  `Packaging/sasl-xoauth2/` (not copied from anywhere), loaded by the system
  libsasl2 via `SASL_PATH` for Gmail OAuth sync.
- **Swift package dependencies** (`project.yml`): **SwiftSoup** (HTML
  sanitizing, source-built by SPM), **Sparkle** ≥ 2.9 (updates, prebuilt
  framework), **sentry-cocoa** ≥ 8.0 (crash reporting, prebuilt framework —
  present in every build, but never initialized unless the user opts in;
  `App/Telemetry.swift`). Both prebuilt frameworks are re-signed with the
  Developer ID identity during release packaging
  (`Packaging/sign-and-notarize.sh`).
- **Signing & notarization** — Release builds are signed inside-out (dylibs
  and helpers first, app last) with a Developer ID Application certificate,
  **hardened runtime enabled** (`ENABLE_HARDENED_RUNTIME: YES` for Release in
  `project.yml`; Debug builds have it off for local-framework loading, and
  Debug builds are never distributed), then notarized by Apple and stapled
  (`Packaging/make-release.sh`, `sign-and-notarize.sh`). Entitlements on the
  shipped app (`Vireo/Vireo.entitlements`): sandbox **off**, network client,
  and Contacts access — nothing else.
- **Updates** — Sparkle appcast with a pinned EdDSA public key baked into the
  app (`SUPublicEDKey`, `project.yml`); the appcast and DMGs are published to
  a GitLab releases project (`Packaging/gitlab-release.sh`).
- **Crash symbolication** — release dSYMs are uploaded from the build machine
  to the self-hosted GlitchTip (`Packaging/make-release.sh`). This is a
  build-time upload of debug symbols, not anything from users' machines.
- **Google OAuth client** — official releases require your own client
  configuration to use Gmail OAuth. Custom builds can embed a default client
  using `Vireo/Resources/oauth-client.json`. See [OAUTH.md](OAUTH.md).

---

## Known gaps / roadmap

Stated because finding these yourself and wondering why we didn't mention them
would be worse.

1. **Credentials sit in plaintext 0600 files, not only the Keychain.**
   `…/Vireo/tokens/` holds each account's IMAP password or OAuth token so the
   bundled `mbsync` can read it without a Keychain prompt on every sync. The
   Keychain is canonical and seeds the files, but on disk they're protected by
   POSIX permissions + FileVault only. A same-user process can read them —
   though such a process could also just read your Maildir. Roadmap: explore
   an agent/XPC broker so mbsync never needs an on-disk credential.
2. ~~**`/tmp/vireo.log` is written in Release builds and can contain subject
   lines and sender names**, outside your protected home container.~~
   **Fixed in 0.0.34:** the log moved to `~/Library/Logs/Vireo/vireo.log`,
   created 0600, and the legacy `/tmp` file is deleted on first launch
   (`App/DebugLog.swift`).
3. **"Original" view renders the sender's unsanitized HTML.** Defense there is
   the WebKit configuration (JavaScript disabled, all network loads blocked
   until "Load images", `baseURL: nil`, links exit to the browser) — not the
   SwiftSoup allowlist, which only applies in Reader view. WebKit's HTML/CSS
   parser is the remaining attack surface, unsandboxed app included.
4. **The opt-in MCP server's authentication is itself opt-in.** Since 0.0.34,
   Settings ▸ MCP ▸ "Require authentication" makes the server refuse any
   request without a Keychain-held bearer token (401 before any dispatch,
   `Backend/MCP/MCPServer.swift`), with one-click token regeneration. It
   defaults to OFF for frictionless local-agent setup — the server is already
   opt-in and loopback-only, and the same-user threat model (§1) applies.
   Turn it on if other software on your Mac shouldn't be able to drive your
   mail. Remaining honest caveat: with auth off, any local process can use
   the server while it's running.
5. ~~**No in-app toggle for update checks.**~~ **Fixed in 0.0.34:**
   Settings ▸ Updates ▸ "Check for updates automatically" (default on)
   controls both the scheduled ~30-minute checks and the post-launch check
   (`Features/Settings/UpdatesSettings.swift`, `App/Updater.swift`).
6. **Bundled binaries are not yet reproducible or CI-built.** Since 0.0.47,
   `mbsync`/`notmuch` and their dylibs are built from **pinned source** with
   recorded tarball checksums (`Packaging/build-tools-src.sh`; a minos preflight
   in `make-release.sh` verifies the result) — but the build runs on the release
   machine, is arm64-only, and is not bit-for-bit reproducible. Moving it into
   CI is the plan of record.
7. ~~**`bogofilter` is referenced but not currently staged by the packaging
   scripts**, so in shipped builds the Bayesian spam layer only ran if
   bogofilter happened to be installed on your system.~~ **Fixed in 0.0.34:**
   bogofilter is staged, vendored, and verified alongside `mbsync`/`notmuch`
   (`Packaging/build-helpers.sh`, `Packaging/smoke-test.sh` launches it in a
   Homebrew-free environment).
8. **Drafts are unencrypted at rest** like everything else — and NOT
   local-only: a copy is also APPENDed to your account's server Drafts folder
   for cross-client sync (`Backend/Send/OutboxEngine.swift`, `serverSaveDraft`;
   egress row 1), so drafts exist in two places. Worth flagging separately
   because people forget drafts contain unsent, sometimes sensitive text.

---

*This document describes the code as of version 0.0.55. If you find any claim
here that the code contradicts, that's a bug in one of the two — report it
either way: security@nationalmachine.io.*
