import SwiftUI
import Combine
import AppKit
import CryptoKit
import UniformTypeIdentifiers

/// Quick-filter chips shown under the search bar. Most compile to a notmuch
/// query term; `threads` (more than one message) is filtered client-side.
enum ListFilter: String, CaseIterable, Hashable, Identifiable {
    case unread = "Unread"
    case flagged = "Flagged"
    case attachments = "Attachments"
    case threads = "Threads"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .unread:      return "envelope.badge"
        case .flagged:     return "star"
        case .attachments: return "paperclip"
        case .threads:     return "bubble.left.and.bubble.right"
        }
    }

    /// notmuch query term, or nil for client-side filters.
    var queryTerm: String? {
        switch self {
        case .unread:      return "tag:unread"
        case .flagged:     return "tag:flagged"
        case .attachments: return "tag:attachment"
        case .threads:     return nil
        }
    }
}

/// A mailbox operation other layers can react to — the app's internal event stream.
/// Operations (mark spam, trash, archive, move) are *published* here, and independent
/// listeners react: spam classifiers learn, the assistant keeps its log in sync, and a
/// future plugin could just add another subscriber. The same operation can be triggered
/// from many places (the message-list context menu, the Assistant panel, the auto-filter)
/// and every listener hears it the same way — the triggers never call the reactions directly.
enum MailEvent {
    /// A spam / not-spam decision. `files` are the maildir paths captured at decision
    /// time (before any move, so classifiers can still train on them). `reason` is an
    /// optional user note fed to the assistant as guidance.
    case spamDecision(messageIDs: [String], files: [String], isSpam: Bool, reason: String?, source: MailEventSource)
    /// A message left the inbox another way — trashed / archived / moved.
    case outcome(Outcome)
    /// A reversible op was UNDONE (⌘Z / toast). Subscribers roll back their own
    /// bookkeeping — notably the list lifts its optimistic veil, or a fast undo
    /// (before the delete's reconcile settles) leaves the row hidden forever.
    /// Never recorded by the undo log (no redo cruft).
    case undone(messageIDs: [String])

    /// Payload of an `.outcome` event. Carries the maildir `files` captured BEFORE any
    /// move (so a subscriber — the undo log — can resolve the source folders) plus the
    /// move destination, while staying enough to drive the assistant log's strike-through.
    struct Outcome {
        enum Kind: Equatable {
            case archived
            /// `destinations`: accountMaildir → the Trash folder the mail actually landed
            /// in (captured from the move), so undo moves it back from the right place.
            case trashed(destinations: [String: String])
            case moved(destination: String)
        }
        let kind: Kind
        let messageIDs: [String]
        let files: [String]
        let source: MailEventSource
        /// Messages still unread when the op ran — undo restores exactly this
        /// set to unread instead of blanket-marking everything unread.
        var unreadMessageIDs: [String] = []
        /// Human label for the assistant activity log ("Archived" / "Deleted" / "Moved").
        var label: String {
            switch kind {
            case .archived: return "Archived"
            case .trashed:  return "Deleted"
            case .moved:    return "Moved"
            }
        }
    }
}

/// Who triggered an event, so a listener can ignore the app's own automatic decisions
/// (e.g. don't train the Bayesian filter on the LLM's auto-verdicts — that's a feedback loop).
enum MailEventSource: Equatable {
    case user, automatic
    /// A workflow's robot click (WORKFLOWS.md). Carries the workflow name (the
    /// undo group's label) and a per-run id so the undo log can group one
    /// firing's whole batch into a single "Undo Workflow …".
    case workflow(name: String, runID: UUID)

    /// Workflow decisions train classifiers like clicks ("trains bogofilter
    /// like a click" — WORKFLOWS.md §4); only the app's OWN automatic verdicts
    /// are skipped (training on them would be a feedback loop).
    var trainsClassifiers: Bool {
        if case .automatic = self { return false }
        return true
    }
}

/// Root observable state. Owns the backend services and the current selection.
/// Kept deliberately thin — views read from here, services do the work.
@MainActor
final class AppState: ObservableObject {
    // Backend services (off-the-shelf glue).
    let notmuch = NotmuchClient()
    let draftStore = DraftStore()
    let signatureStore = SignatureStore()
    let contactsStore = ContactsStore()
    let sync = MbsyncRunner()
    let mailer = Mailer()
    let oauth = OAuthService()

    // Configuration (source of truth = config.json; secrets in Keychain).
    @Published var servers: [MailServer] = []
    @Published var accounts: [Account] = []
    /// Address of the account new messages send from (nil → first account).
    @Published var defaultAccount: String?
    @Published var groups: [MailGroup] = []
    @Published var savedSearches: [SavedSearch] = []
    /// The signature library (Settings ▸ Signatures). Metadata {id, name}
    /// persists in config.json; rich bodies are keyed-archive files
    /// (`SignatureStore`), hydrated here on load. Accounts reference by id.
    @Published var signatures: [Signature] = []
    /// Mail automations (trigger → condition → actions) — see Workflow and
    /// WorkflowEngine.swift. Persisted in config.json; runtime state
    /// (seen-watermark, receipts) lives in its own stores. Since §8 this is the
    /// single source of truth for notification pipelines too — a pipeline is a
    /// notify-only workflow marked `.pipeline` (see `pipelines`).
    @Published var workflows: [Workflow] = []

    /// Notification rules on search semantics ("notify me for is:human
    /// arrivals") — the Settings ▸ Notifications lens over the notify-only,
    /// `.pipeline`-marked workflows (§8). Read-through projection; mutate via
    /// addPipeline/updatePipeline/removePipeline, which write the workflow.
    var pipelines: [NotificationPipeline] {
        workflows.compactMap { NotificationPipeline(workflow: $0) }
    }

    /// Workflows shown in Settings ▸ Workflows — everything except the pipeline
    /// lens entries, which live only in Settings ▸ Notifications. One rule, one
    /// UI (no double-editing).
    var editorWorkflows: [Workflow] { workflows.filter { !$0.isPipelineShaped } }
    /// Hosts the user has explicitly authorized for the `webhook` action —
    /// THE one workflow egress. Granted per host at enable time; revocable in
    /// Settings ▸ Workflows. Persisted in config.json (hosts aren't secrets).
    @Published var authorizedWebhookHosts: [String] = []

    // Sync — extracted into SyncEngine (the decomposition ruling's first cut).
    // Status/progress/timer/chain live on the engine; views observe it directly
    // (`.environmentObject(state.syncEngine)`). AppState keeps thin forwarders
    // for its own internal logic (which doesn't need observation).
    private(set) lazy var syncEngine = SyncEngine(runner: sync, hooks: .init(
        configuration: { [weak self] in
            guard let self else { return ([], []) }
            return (self.resolvedServers, self.accounts)
        },
        prepareCredentials: { [weak self] servers, accounts in
            try await self?.prepareCredentialFiles(accounts: accounts, servers: servers)
        },
        indexNewMail: { [weak self] in await self?.indexNewMail() },
        afterSync: { [weak self] in
            guard let self else { return }
            self.refreshContactsAfterSync()   // date-scoped top-up (full rescan at most daily)
            self.reconcileSubscriptions()     // sidebar auto-matches server subscriptions (LSUB)
            await self.reconcileSpamRouting()    // retry spam moves that never reached the server
            await self.reconcileNotSpamRouting() // …and stranded not-spam rescues, the other direction
            await self.reconcileRestoreRouting() // …and undone deletes still stuck in Trash
            await self.reconcileTrashRouting()   // …and deletes the server never heard about
        }))
    var syncActivity: SyncActivity { syncEngine.activity }

    @Published var inboxVersion = 0   // bump → message list reloads (triage OR new mail)
    @Published var mailArrived = 0    // bump ONLY when sync indexes new mail — lets the list
                                      // tell "new mail" (whole re-query) from "you triaged"
                                      // (reconcile just the touched threads). See indexNewMail.

    // Selection / navigation. sidebarSelection is a stable id string
    // ("inbox"/"unread"/… or an account address) → mapped to a query. Persisted,
    // so the selected account/folder/nest survives a relaunch (a stale id — a
    // deleted folder or nest — falls back to inbox via query(forSidebarID:)).
    // Selecting a saved search loads its definition into the search bar
    // (Datadog "current view" model); leaving one clears the bar.
    @Published var sidebarSelection: String? =
        UserDefaults.standard.string(forKey: "sidebarSelection") ?? "inbox" {
        didSet {
            UserDefaults.standard.set(sidebarSelection, forKey: "sidebarSelection")
            guard oldValue != sidebarSelection else { return }
            if let sel = sidebarSelection, sel.hasPrefix("saved:"),
               let saved = savedSearches.first(where: { $0.id == sel }) {
                loadSavedSearch(saved)
            } else if activeSavedSearch != nil {
                activeSavedSearch = nil
                clearSearch()
            }
            // A MULTI-selection is view-scoped bulk-action state — carried into
            // another view it's a stale "N messages selected" pane floating over
            // unrelated rows. A single selection stays (the reader keeps its message).
            if selectedMessageIDs.count > 1 { selectedMessageIDs = [] }
        }
    }

    /// Multi-selection of thread rows (⌘-click, ⇧-click, ⌘A). Drives the list
    /// highlight and bulk triage.
    @Published var selectedMessageIDs: Set<Message.ID> = []

    /// The single open message — the reader opens one only when exactly one row
    /// is selected. Setting it replaces the whole selection (keeps existing
    /// single-selection call sites working).
    var selectedMessageID: Message.ID? {
        get { selectedMessageIDs.count == 1 ? selectedMessageIDs.first : nil }
        set { selectedMessageIDs = newValue.map { [$0] } ?? [] }
    }

    /// A specific message *within* the open thread to view on its own (so you can
    /// reply to a non-latest message). nil = show the whole conversation. Set by
    /// clicking a sub-message in an expanded thread; cleared by selecting a thread.
    @Published var focusedMessageID: Message.ID?

    /// Open `messageID` as a single message inside its thread `top`, keeping the
    /// parent thread row selected (pink).
    func focusMessage(top: String, id: String) {
        if selectedMessageID != top { selectedMessageID = top }
        focusedMessageID = id
    }

    /// Select a thread row and show its full conversation (clears any focus).
    func selectThread(_ id: String) {
        focusedMessageID = nil
        selectedMessageID = id
        // Opening a message dismisses the Query Workbench — the reader takes the
        // detail pane back; the query itself stays active in the bar.
        queryWorkbenchActive = false
    }

    /// Live typed search text. Stored OUTSIDE AppState (see SearchFieldModel)
    /// so keystrokes re-render only the search bar + dropdown, never the whole
    /// window. This proxy keeps AppState-side reads/writes unchanged; view
    /// bindings go to `searchField.text` directly.
    let searchField = SearchFieldModel()
    var searchText: String {
        get { searchField.text }
        set { searchField.text = newValue }
    }
    /// The typed text the QUERY layer sees (`effectiveQuery` → `reloadKey`).
    /// Trails `searchText` by a beat so the message list re-queries once per
    /// typing PAUSE, not once per keystroke — each reload is a full notmuch
    /// query plus a table rebuild (~0.5–1s on a large index), so unthrottled
    /// typing made search feel like it was crunching on every letter.
    /// Programmatic search changes bypass the delay via `commitSearchTextNow()`.
    @Published private(set) var debouncedSearchText: String = ""
    private var searchDebounce: Task<Void, Never>?
    private static let searchDebounceInterval: TimeInterval = 0.6

    private func scheduleSearchDebounce(for text: String) {
        let stable = Self.stableQueryText(text)
        guard stable != debouncedSearchText else { searchDebounce?.cancel(); return }
        searchDebounce?.cancel()
        searchDebounce = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.searchDebounceInterval * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.debouncedSearchText = stable
        }
    }

    /// What the query layer may see of the typed text: a trailing IN-PROGRESS
    /// `field:` token is dropped entirely — while composing "from:jess…" the
    /// list holds its last stable query instead of re-querying a half-typed
    /// regex at every pause (the visible row-count flapping: 2000 → 1072 → 0
    /// → 2000). The token joins the query when it completes: chip accept,
    /// Enter, or a trailing space. Bare words still live-narrow after the
    /// pause — that's search-as-you-type. Raw syntax (parens/quotes/regex/
    /// operators) passes through untouched: token-stripping could unbalance it.
    nonisolated static func stableQueryText(_ text: String) -> String {
        guard !SearchSuggestionEngine.isRawQuerySyntax(text) else { return text }
        let token = SearchSuggestionEngine.lastToken(of: text)
        guard token.contains(":") else { return text }
        return SearchSuggestionEngine.head(of: text).trimmingCharacters(in: .whitespaces)
    }

    /// Apply the current `searchText` to the query layer immediately. Every
    /// programmatic search change (nest selection, banner reveal, clear, melt,
    /// chip acceptance) calls this — a click must not flash a stale query for
    /// the debounce beat the way a keystroke is allowed to.
    func commitSearchTextNow() {
        searchDebounce?.cancel()
        debouncedSearchText = searchText
    }

    @Published var searchChips: [SearchChip] = []

    /// Active quick-filters applied on top of the sidebar selection + search.
    @Published var listFilters: Set<ListFilter> = []

    /// Message list date order. Newest-first by default; persisted across launches.
    @Published var sortNewestFirst = (UserDefaults.standard.object(forKey: "sortNewestFirst") as? Bool ?? true) {
        didSet { UserDefaults.standard.set(sortNewestFirst, forKey: "sortNewestFirst") }
    }

    /// Drives the "Add Account" sheet (from the sidebar menu or the empty state).
    @Published var presentAddAccount = false

    // First-run onboarding wizard (full-window overlay in RootView). Set in init()
    // from the completed flag + accounts; Help ▸ Setup Wizard… re-opens it.
    private static let onboardingCompletedKey = "onboardingCompleted"
    @Published var showOnboarding = false

    /// Wizard finished or was skipped ("Set up later") — never auto-show again.
    func completeOnboarding() {
        UserDefaults.standard.set(true, forKey: Self.onboardingCompletedKey)
        showOnboarding = false
    }

    /// Launch splash (LaunchOverlay): covers the window from launch until the first
    /// message-list load commits — see `dismissLaunchOverlayWhenReady()`.
    @Published var showLaunchOverlay = true
    private let launchedAt = Date()
    private var launchOverlayShownAt: Date?
    private var launchOverlayReadySignaled = false

    /// The overlay is actually on screen (its `.onAppear`). The minimum show time is
    /// measured from here, not from init — window creation costs a few hundred ms and
    /// the bird's draw cycle only starts once the view exists, so anchoring to init
    /// let the fade cut into the animation.
    func noteLaunchOverlayVisible() {
        if launchOverlayShownAt == nil { launchOverlayShownAt = Date() }
    }

    /// Signal that whatever the splash was waiting on is done. Idempotent — the first
    /// signal wins. The overlay still holds for a minimum on-screen time, which does
    /// double duty: the bird completes one full draw-on cycle (a sub-second splash
    /// reads as a glitch), and the UI behind it — panes, sidebar, first rows — has
    /// rendered before the fade reveals it, so no half-built window ever shows.
    /// Called from the list's first reload commit; AppState.init also arms it for the
    /// no-accounts empty state (no list will ever load) and as a hard timeout so a
    /// hung first query can't strand the overlay.
    func dismissLaunchOverlayWhenReady() {
        guard !launchOverlayReadySignaled else { return }
        launchOverlayReadySignaled = true
        let minShow: TimeInterval = 2.4   // full draw (1.6s) + a hold beat; tune here
        let shownAt = launchOverlayShownAt ?? launchedAt
        let remaining = max(0, minShow - Date().timeIntervalSince(shownAt))
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
            showLaunchOverlay = false
        }
    }

    /// The compose draft currently shown in the panel (nil = panel closed).
    @Published var composeDraft: ComposeDraft? {
        didSet { if let d = composeDraft { observeDraftForAutosave(d) } }
    }
    /// Drafts the user minimized — kept intact so they can browse and reopen.
    @Published var minimizedDrafts: [ComposeDraft] = []
    /// Sends held for the undo window, oldest first (see `queueSend`). Each shows
    /// as a "Sending — Undo" toast at the bottom of the window.
    @Published var pendingSends: [PendingSend] = []

    /// Harvested contacts live on ContactStore (cut #8); non-observing
    /// convenience for internal logic. Views observe the store.
    var contacts: [Contact] { contactStore.contacts }

    /// Discovered folders per account (account.id → folders), populated lazily
    /// when an account is expanded in the sidebar and refreshed after each sync.
    /// Folder knowledge (decomposition cut #4): cache/order/hidden, server
    /// folder verbs, subscriptions, and every role-derived path helper. Views
    /// observe the store (`.environmentObject(state.folderStore)`).
    private(set) lazy var folderStore = FolderStore(
        notmuch: notmuch,
        hooks: .init(
            accounts: { [weak self] in self?.accounts ?? [] },
            mailServer: { [weak self] in self?.mailServer(for: $0) },
            smtpAuth: { [weak self] account, server in
                guard let self else { throw IMAPClient.IMAPError.connectionClosed }
                return try await self.smtpAuth(for: account, server: server)
            },
            reindex: { [weak self] in _ = try? await self?.sync.reindex() },
            bumpInboxVersion: { [weak self] in self?.inboxVersion += 1 },
            refreshMail: { [weak self] in self?.refreshMail() },
            refreshUnreadCounts: { [weak self] in self?.refreshUnreadCounts() },
            remapSelection: { [weak self] from, to in
                guard let self, self.sidebarSelection == from else { return }
                self.sidebarSelection = to ?? "inbox"
            }))
    @Published var showHiddenFolders = false

    /// The app's internal event stream (see `MailEvent`). Operations publish here;
    /// layers/plugins subscribe in `subscribeToMailEvents()`. Public so a future plugin
    /// host could expose it.
    let mailEvents = PassthroughSubject<MailEvent, Never>()
    private var eventCancellables = Set<AnyCancellable>()

    /// Undo stack of reversible mailbox operations (most recent last), recorded by the
    /// mail-event subscriber and replayed by `undo()`. In-memory / session-only and
    /// capped — server state can drift across launches, so cross-launch undo is out.
    @Published private(set) var undoStack: [UndoableOperation] = []
    /// The most recent op, surfaced as the list's "· Undo" toast. Cleared when the toast
    /// is dismissed or times out; the op stays on `undoStack` for ⌘Z regardless.
    @Published var undoToast: UndoableOperation?
    private let undoStackLimit = 20
    var canUndo: Bool { !undoStack.isEmpty || canUndoSend }
    /// A send whose hold is still counting down — ⌘Z stops it (see `undo()`).
    var canUndoSend: Bool { pendingSends.contains { $0.canUndo } }

    // Spam filtering (client-side baseline; classifiers are pluggable — see
    // SpamFilter, the "hook" seam). Inbox hygiene + the server-spam mirror are
    // always on; the learned bogofilter pass is gated by this toggle.
    /// Senders the user trusts — their mail is never spam and never reaches the LLM.
    /// Seeded from your Contacts + people you've emailed, grown by every "Not Spam".
    let senderRules = SenderRuleStore()

    /// The spam pipeline (decomposition cut #5): classifier stack, post-index
    /// hygiene/mirror/bogofilter pass, and the is:human sender screen. Not
    /// observable — its outputs are notmuch tags; the list re-queries on bumps.
    private(set) lazy var spamPipeline = SpamPipeline(
        notmuch: notmuch, senderRules: senderRules,
        senderOverrides: senderOverrides, folders: folderStore,
        hooks: .init(
            accounts: { [weak self] in self?.accounts ?? [] },
            spamFilteringEnabled: { [weak self] in self?.spamFilteringEnabled ?? false },
            backgroundWork: { [weak self] in self?.syncActivity.backgroundWork = $0 },
            bumpInboxVersion: { [weak self] in self?.inboxVersion += 1 },
            refreshUnreadCounts: { [weak self] in self?.refreshUnreadCounts() },
            refreshMail: { [weak self] in self?.refreshMail() }))
    var spamFilter: SpamFilter { spamPipeline.spamFilter }
    let senderOverrides = SenderOverrideStore()
    @Published var spamFilteringEnabled = (UserDefaults.standard.object(forKey: "spamFilteringEnabled") as? Bool ?? true) {
        didSet { UserDefaults.standard.set(spamFilteringEnabled, forKey: "spamFilteringEnabled") }
    }

    /// The most recent un-reviewed messages the assistant will ever work through after
    /// being enabled / reset. Older un-reviewed mail is watermarked without scanning, so
    /// turning on (or resetting) the assistant can't stampede the model over history.
    static let assistantBacklogCap = 200
    /// Per-sync ceiling — the backlog drains this many at a time across syncs.
    static let assistantPassLimit = 25

    // Optional local-LLM assistant. Off by default; the spam baseline works
    // without it. When enabled, an LLMClassifier joins the spam pipeline and every
    // call is recorded to `llmActivity` (the auditable Assistant view).
    @Published var llm: LLMConfig = ConfigFile.load().llm ?? .default {
        didSet { saveConfig(); rebuildSpamFilter() }
    }
    let llmActivity = LLMActivityLog()
    // The MCP server (agents connect to Vireo) — opt-in, loopback-only. The
    // config drives the listener directly: toggling in Settings (or the JSON
    // editor) starts/stops it live.
    @Published var mcpConfig: MCPConfig = ConfigFile.load().mcp ?? .default {
        didSet {
            guard mcpConfig != oldValue else { return }
            saveConfig()
            applyMCPServerState(previous: oldValue)
        }
    }
    let mcpServer = MCPServer()


    /// Crash/error reporting opt-in (config.json `diagnostics`). Off by default;
    /// toggling in Settings ▸ Diagnostics starts/stops the reporter live. Telemetry
    /// also starts once at launch (VireoApp.init) for a user who already opted in.
    @Published var diagnostics: DiagnosticsConfig = ConfigFile.load().diagnostics ?? .default {
        didSet {
            guard diagnostics != oldValue else { return }
            saveConfig()
            Telemetry.invasiveEnabled = diagnostics.invasive ?? false
            Telemetry.setEnabled(diagnostics.enabled)
        }
    }

    /// Install the invasive-diagnostics snapshot: what the app was doing when a
    /// stall hit. Content-bearing by design (view/query can name a nest or a
    /// search) — only ever read when the user turned Invasive diagnostics on.
    func installInvasiveContextProvider() {
        Telemetry.invasiveContextProvider = { [weak self] in
            guard let self else { return [:] }
            return [
                "view": self.sidebarSelection ?? "none",
                "query": self.effectiveQuery.string,
                "sync": String(describing: self.syncEngine.status),
                "background_work": self.syncActivity.backgroundWork ?? "none",
                "pending_sends": String(self.pendingSends.count),
            ]
        }
    }

    /// Start or stop the MCP listener to match the config. Called on config
    /// changes and once at launch (the property initializer can't — `self`).
    ///
    /// Only rebinds the socket when the change actually requires it (the
    /// port, or enabled flipping). `Require authentication` — and Regenerate
    /// — just update `mcpServer.requiredToken`, which the server reads fresh
    /// on every request; no restart, no interruption for a connected agent.
    /// This is also the fix for the "port already in use" bug a
    /// restart-on-every-change policy used to hit: toggling auth no longer
    /// touches the socket at all, so there's nothing to race.
    ///
    /// `previous` is the config before this change (nil when there's nothing
    /// running yet, e.g. at launch — always safe, since a fresh bind is
    /// harmless when idle).
    func applyMCPServerState(previous: MCPConfig? = nil) {
        mcpServer.state = self
        if mcpServer.onStatusChange == nil {
            mcpServer.onStatusChange = { [weak self] in self?.objectWillChange.send() }
        }
        if mcpConfig.isAuthRequired {
            guard let token = mcpAuthToken(createIfMissing: true) else {
                // Fail CLOSED: auth demanded but no token available (Keychain
                // refusal) — an open server would silently drop the protection.
                mcpServer.failWithoutStarting("couldn't create the auth token (Keychain)")
                return
            }
            mcpServer.requiredToken = token
        } else {
            mcpServer.requiredToken = nil
        }

        guard mcpConfig.enabled else {
            mcpServer.stop()
            return
        }
        guard mcpConfig.needsRebind(from: previous, isRunning: mcpServer.isRunning) else { return }
        mcpServer.start(port: mcpConfig.port)
    }

    /// The MCP bearer token (Keychain `mcp-token`, service "Vireo") — created on
    /// first use when Require authentication is on. Config.json never sees it.
    func mcpAuthToken(createIfMissing: Bool) -> String? {
        if let existing = try? Keychain.get(account: "mcp-token", service: "Vireo"),
           !existing.isEmpty {
            return existing
        }
        guard createIfMissing else { return nil }
        let token = SymmetricKey(size: .bits256).withUnsafeBytes { raw in
            raw.map { String(format: "%02x", $0) }.joined()
        }
        do { try Keychain.set(token, account: "mcp-token", service: "Vireo") } catch { return nil }
        return token
    }

    /// Mint a fresh MCP token (invalidates the old one everywhere). Doesn't
    /// touch the socket — just swaps `mcpServer.requiredToken`, which the
    /// server reads fresh per request — so this doesn't interrupt whatever's
    /// already connected. For "the token leaked / I pasted it somewhere public."
    func mcpRegenerateAuthToken() {
        Keychain.delete(account: "mcp-token", service: "Vireo")
        applyMCPServerState(previous: mcpConfig)
    }
    /// Mailing lists the user is on (harvested from List-Unsubscribe headers as mail
    /// is opened) — drives the Subscriptions screen + one-click unsubscribe.
    let subscriptions = SubscriptionStore()
    /// The assistant's LLM orchestration (decomposition cut #2): busy flags,
    /// retry spinners, model list, and every model-driving pass live on the
    /// engine. Views observe it directly (`.environmentObject(state.assistant)`).
    private(set) lazy var assistant = AssistantEngine(
        notmuch: notmuch, llmActivity: llmActivity, senderRules: senderRules,
        folders: folderStore,
        hooks: .init(
            llm: { [weak self] in self?.llm ?? .default },
            setLLM: { [weak self] in self?.llm = $0 },   // didSet persists + rebuilds the pipeline
            isExplicitSearch: { [weak self] in self?.isExplicitSearch ?? false },
            markSpam: { [weak self] mid, reason, source in
                self?.markSpam(messageID: mid, reason: reason, source: source)
            },
            bumpInboxVersion: { [weak self] in self?.inboxVersion += 1 }))
    /// Whether the Assistant panel is open (persisted across launches).
    @Published var showAssistantDrawer = UserDefaults.standard.bool(forKey: "showAssistantDrawer") {
        didSet { UserDefaults.standard.set(showAssistantDrawer, forKey: "showAssistantDrawer") }
    }
    /// Deep-link into Settings: set before opening the settings window to land on a
    /// specific pane (SettingsView consumes and clears it).
    @Published var requestedSettingsTab: SettingsView.Tab? = nil
    /// Deep-link one level further: the workflow Settings ▸ Workflows should
    /// select on arrival (the "Create Workflow from Search/Nest" paths).
    @Published var requestedWorkflowID: UUID? = nil
    /// Deep-link into the assistant panel: land on a specific tab next time it
    /// shows (AssistantPanel consumes and clears it) — e.g. Settings ▸
    /// Workflows' "View all activity" jumping to the Workflow activity tab.
    @Published var requestedAssistantTab: AssistantTab? = nil

    init() {
        // Debounce live typing into the query layer. Synchronous didSet hook:
        // programmatic setters rely on schedule-then-commitSearchTextNow ordering.
        searchField.onChange = { [weak self] text in self?.scheduleSearchDebounce(for: text) }
        // A clean install has no notmuch config, so the very first list query (and every
        // command after) would fail until a sync wrote one. Ensure it up front.
        BundledTools.ensureNotmuchConfig()
        loadConfig(); loadContacts(); rebuildSpamFilter()   // folder order/hidden load in FolderStore.init
        subscribeToMailEvents()

        // First-run wizard: fresh installs (no accounts, never completed) get the
        // guided setup. Existing users are backfilled so the wizard never appears
        // for them — not even if they later delete all accounts.
        let onboardingCompleted = UserDefaults.standard.bool(forKey: Self.onboardingCompletedKey)
        showOnboarding = OnboardingFlow.shouldShow(accountsEmpty: accounts.isEmpty,
                                                   completed: onboardingCompleted)
        if !accounts.isEmpty && !onboardingCompleted {
            UserDefaults.standard.set(true, forKey: Self.onboardingCompletedKey)
        }

        // Launch-splash fallbacks: with no accounts there's no list load to wait for,
        // and the hard timeout keeps a hung first query from stranding the overlay.
        if accounts.isEmpty { dismissLaunchOverlayWhenReady() }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            self?.dismissLaunchOverlayWhenReady()
        }
    }

    /// Wire the built-in reactions to mail events. Each is an independent subscriber —
    /// adding another listener (or a plugin) is just one more `sink` and never touches
    /// the operations that publish.
    private func subscribeToMailEvents() {
        // Trainable classifiers learn from a USER spam decision. SpamFilter fans the
        // training out to every classifier (bogofilter learns; rules/LLM no-op), so each
        // layer "hears" it. The app's own automatic decisions are skipped — training on
        // them would be a feedback loop.
        mailEvents.sink { [weak self] event in
            guard case let .spamDecision(_, files, isSpam, _, source) = event,
                  source.trainsClassifiers, !files.isEmpty, let self else { return }
            Task { await self.spamFilter.train(files: files, asSpam: isSpam) }
        }.store(in: &eventCancellables)

        // A USER spam/not-spam decision writes a sender RULE — the durable
        // per-address gate (0.0.39 spam learning). "Not Spam" vouches for the
        // sender FOREVER (never re-flagged, never reaches the LLM again);
        // "Spam" rules the sender out (their mail files to Spam before any
        // classifier — including the model — is consulted). User-initiated only.
        mailEvents.sink { [weak self] event in
            guard case let .spamDecision(_, files, isSpam, reason, source) = event,
                  source == .user, !files.isEmpty, let self else { return }
            let senders = files.compactMap { MailSender.address(file: $0) }
            guard !senders.isEmpty else { return }
            if isSpam {
                // NEVER spam-rule the user's own addresses — a spoofed
                // self-sender would otherwise silently file all inbound
                // infra mail sent from an own address (the 0.0.38 own-mail
                // lesson, inverted).
                let own = Set(self.accounts.map { $0.address.lowercased() })
                senders.filter { !own.contains($0) }
                    .forEach { self.senderRules.markSpam($0, reason: reason) }
            } else {
                senders.forEach { self.senderRules.trust($0, reason: reason) }
            }
            self.rebuildSpamFilter()   // pick up the new ruling immediately
        }.store(in: &eventCancellables)

        // The assistant keeps its activity log + inline verdicts in sync with reality,
        // wherever the decision came from (context menu, the panel itself, …).
        mailEvents.sink { [weak self] event in
            guard let self else { return }
            switch event {
            case let .spamDecision(ids, _, isSpam, reason, source):
                if source == .user { self.assistant.reconcileAssistant(messageIDs: ids, spam: isSpam, reason: reason) }
            case let .outcome(o):
                self.llmActivity.note(messageIDs: Set(o.messageIDs), outcome: o.label)
            case .undone:
                break   // applyInverse un-strikes the activity log itself (clearOutcome)
            }
        }.store(in: &eventCancellables)

        // The undo log records every USER-initiated reversible op as it's published, so
        // ⌘Z / the list toast can replay its inverse. Like the others, it's just another
        // subscriber — no triage verb calls it directly. Workflow-initiated ops record
        // too, GROUPED per firing (runID) so ⌘Z reverses the whole batch as one
        // "Undo Workflow …"; the app's own automatic decisions never record.
        mailEvents.sink { [weak self] event in
            guard let self else { return }
            switch event {
            case let .outcome(o):
                switch o.source {
                case .user:
                    self.triage.recordUndoable(outcome: o)
                case let .workflow(name, runID):
                    self.triage.recordUndoable(outcome: o, groupID: runID, groupLabel: "Workflow “\(name)”")
                case .automatic:
                    break
                }
            case let .spamDecision(ids, files, isSpam, _, source):
                switch source {
                case .user:
                    self.triage.recordUndoableSpam(messageIDs: ids, files: files, isSpam: isSpam)
                case let .workflow(name, runID):
                    self.triage.recordUndoableSpam(messageIDs: ids, files: files, isSpam: isSpam,
                                            groupID: runID, groupLabel: "Workflow “\(name)”")
                case .automatic:
                    break
                }
            default: break
            }
        }.store(in: &eventCancellables)
    }

    // MARK: - Contacts (forwarded — ContactStore owns scan/cache/matching/cards)

    private(set) lazy var contactStore = ContactStore(
        notmuch: notmuch, senderRules: senderRules,
        hooks: .init(
            accounts: { [weak self] in self?.accounts ?? [] },
            backgroundWork: { [weak self] in self?.syncActivity.backgroundWork = $0 },
            rebuildSpamFilter: { [weak self] in self?.rebuildSpamFilter() }))

    func loadContacts() { contactStore.load() }
    func refreshContactsAfterSync() { contactStore.refreshAfterSync() }
    func matchContacts(_ query: String, limit: Int = 6) -> [Contact] {
        contactStore.match(query, limit: limit)
    }
    func contactDetails(for address: EmailAddress) async -> ContactDetails {
        await contactStore.details(for: address)
    }
    var systemContacts: SystemContacts { contactStore.systemContacts }

    /// Fold newly-seen correspondents into the existing list: unknown addresses
    /// append (emailed ones at top rank), known ones get promoted when newly
    /// emailed and their empty names backfilled. Pure — tested.
    nonisolated static func mergedContacts(existing: [Contact], found: [EmailAddress],
                                           emailed: Set<String>, now: Date = Date()) -> [Contact] {
        var out = existing
        var index: [String: Int] = [:]
        for (i, c) in existing.enumerated() { index[c.address.lowercased()] = i }
        for a in found where !a.address.isEmpty {
            let key = a.address.lowercased()
            if let i = index[key] {
                var changed = false
                if emailed.contains(key), out[i].seenCount < 100 { out[i].seenCount = 100; changed = true }
                if out[i].name?.isEmpty != false, let name = a.name, !name.isEmpty {
                    out[i].name = name; changed = true
                }
                // lastSeen moves only on a real change: bumping it on every
                // resight made each sync's merge a guaranteed new array —
                // one whole-window publish + a cache rewrite for nothing.
                if changed { out[i].lastSeen = now }
            } else {
                index[key] = out.count
                out.append(Contact(address: a.address, name: a.name,
                                   seenCount: emailed.contains(key) ? 100 : 1, lastSeen: now))
            }
        }
        return out
    }

    // MARK: - Config

    func loadConfig() {
        let existed = FileManager.default.fileExists(atPath: ConfigFile.url.path)
        let cfg = ConfigFile.load()
        let hadGmailServer = cfg.servers.contains { $0.name == "Gmail" }
        servers = cfg.servers.filter { $0.name != "Gmail" }   // Gmail is an implicit built-in
        accounts = cfg.accounts
        groups = cfg.groups
        savedSearches = cfg.savedSearches
        signatures = hydratedSignatures(cfg.signatures)
        // §8: fold any stored NotificationPipelines into workflows (once). The
        // save below drops `pipelines` from config.json, so this is idempotent;
        // migrated enabled pipelines stay enabled and prime silently on the
        // first engine tick (no retroactive storm).
        let pipelineMigration = PipelineWorkflowMigration.migrate(pipelines: cfg.pipelines,
                                                                  into: cfg.workflows)
        workflows = pipelineMigration.workflows
        authorizedWebhookHosts = cfg.authorizedWebhookHosts
        defaultAccount = cfg.defaultAccount
        // Legacy dev configs carried a per-account plain-text `signature`
        // string (pre-library; never in a release). Upgrade it into the
        // library once — the save below drops the string from config.json.
        let migration = SignatureMigration.migrate(accounts: accounts, signatures: signatures)
        if migration.changed {
            migration.created.forEach { signatureStore.saveBody($0.body, for: $0.id) }
            accounts = migration.accounts
            signatures = migration.signatures
        }
        if !existed || hadGmailServer || migration.changed || pipelineMigration.changed { saveConfig() }   // materialize seed / drop stored Gmail / drop legacy signatures / fold pipelines into workflows
        // A restored nest selection must re-activate: the property initializer
        // (UserDefaults) doesn't fire didSet, and the nests weren't loaded yet
        // anyway. A nest that no longer exists falls back to the inbox.
        if let sel = sidebarSelection, sel.hasPrefix("saved:") {
            if let saved = savedSearches.first(where: { $0.id == sel }) {
                loadSavedSearch(saved)
            } else {
                sidebarSelection = "inbox"
            }
        }
        // mcpConfig self-initialized from disk (like `llm`); the listener still
        // needs a kick — property init can't touch self.
        applyMCPServerState()
        installInvasiveContextProvider()
    }

    private var currentConfig: MailConfig {
        MailConfig(servers: servers, accounts: accounts, groups: groups,
                   savedSearches: savedSearches, signatures: signatures,
                   pipelines: [],   // §8: pipelines now live in `workflows` (marked .pipeline)
                   workflows: workflows,
                   authorizedWebhookHosts: authorizedWebhookHosts,
                   defaultAccount: defaultAccount, llm: llm,
                   mcp: mcpConfig, diagnostics: diagnostics)
    }

    func saveConfig() { ConfigFile.save(currentConfig) }

    var configJSON: String { ConfigFile.jsonString(currentConfig) }

    /// Power-user path: replace the whole config from edited JSON, then persist.
    func applyJSON(_ json: String) throws {
        let cfg = try ConfigFile.parse(json)
        servers = cfg.servers
        accounts = cfg.accounts
        groups = cfg.groups
        savedSearches = cfg.savedSearches
        signatures = hydratedSignatures(cfg.signatures)
        // §8 migration applies to pasted JSON too — a power user may still have
        // a `pipelines` array; fold it into workflows (the save below drops it).
        workflows = PipelineWorkflowMigration.migrate(pipelines: cfg.pipelines,
                                                      into: cfg.workflows).workflows
        authorizedWebhookHosts = cfg.authorizedWebhookHosts
        llm = cfg.llm ?? .default   // didSet persists + rebuilds the spam pipeline
        mcpConfig = cfg.mcp ?? .default   // didSet restarts the MCP listener
        diagnostics = cfg.diagnostics ?? .default   // didSet starts/stops the reporter
        saveConfig()
        // Pasted JSON can add/edit scheduled workflows wholesale — same
        // prime + re-arm the intent-level saves do.
        primeScheduledWorkflowState()
        rescheduleWorkflowTimer()
    }

    // MARK: - Config store (single source of truth)
    //
    // Views never mutate `servers`/`accounts`/`groups` directly — they dispatch
    // these intents. Each updates the @Published state on the main actor and
    // persists, so every screen observing AppState reflects the change at once.
    // Side effects (connectivity / auth verification) are orchestrated by the
    // `save…` methods below and only commit on success — keeping the "test →
    // write → state updates" flow in one place instead of scattered in views.

    /// Outcome of a side-effecting save. `.unverified` means the check failed and
    /// nothing was written; the caller can re-dispatch with `force: true`.
    /// `localNetwork` flags the macOS Local Network privacy gate (a blocked LAN
    /// host) so the caller can open the relevant setting.
    enum SaveResult: Equatable { case saved, unverified(reason: String, localNetwork: Bool) }

    // Servers. `replacingName` handles edits where the name (the id) changed.
    // The name IS the identity by design (the raw-JSON config stays readable,
    // "server": "Mail in a Box" not a UUID) — which makes rename a cascade:
    // every account pointing at the old name must follow, or it's orphaned.
    func upsertServer(_ server: MailServer, replacingName: String? = nil) {
        let key = replacingName ?? server.name
        if let i = servers.firstIndex(where: { $0.name == key }) { servers[i] = server }
        else { servers.append(server) }
        if let old = replacingName, old != server.name {
            accounts = Self.cascadeServerRename(accounts: accounts, from: old, to: server.name)
        }
        saveConfig()
    }

    /// Re-point accounts at a renamed server. Pure (nonisolated) — unit-tested
    /// without an AppState (whose saveConfig writes the real config.json).
    nonisolated static func cascadeServerRename(accounts: [Account], from old: String, to new: String) -> [Account] {
        accounts.map { account in
            guard account.server == old else { return account }
            var moved = account
            moved.server = new
            return moved
        }
    }

    func removeServer(named name: String) {
        servers.removeAll { $0.name == name }
        saveConfig()
    }

    /// Verify reachability (unless `force`), then commit. On failure nothing is
    /// written and a reason is returned so the form can offer "Save Anyway".
    func saveServer(_ server: MailServer, replacingName: String?, force: Bool) async -> SaveResult {
        if !force {
            async let imap = Connectivity.check(host: server.imapHost, port: UInt16(server.imapPort),
                                                tlsMode: server.imapTLSMode)
            async let smtp = Connectivity.check(host: server.smtpHost, port: UInt16(server.smtpPort),
                                                tlsMode: server.smtpTLSMode)
            let (imapResult, smtpResult) = await (imap, smtp)
            let imapOK = imapResult == .reachable, smtpOK = smtpResult == .reachable
            if !(imapOK && smtpOK) {
                let which = (!imapOK && !smtpOK) ? "the IMAP and SMTP hosts"
                    : (!imapOK ? "the IMAP host (\(server.imapHost):\(server.imapPort))"
                               : "the SMTP host (\(server.smtpHost):\(server.smtpPort))")
                // A `.blocked` path on a host that resolves to a private address
                // is almost always the macOS Local Network privacy gate.
                let blocked = imapResult == .blocked || smtpResult == .blocked
                let localNetwork = blocked ? await LocalNetwork.anyPrivate([server.imapHost, server.smtpHost]) : false
                let hint = localNetwork
                    ? " It's on your local network — opening System Settings ▸ Privacy & Security ▸ Local Network; enable Vireo there, then Save Anyway."
                    : (blocked ? " If it's on your local network, enable Vireo under System Settings ▸ Privacy & Security ▸ Local Network." : "")
                return .unverified(reason: "Couldn't reach \(which).\(hint)", localNetwork: localNetwork)
            }
        }
        upsertServer(server, replacingName: replacingName)
        return .saved
    }

    // Accounts.
    func upsertAccount(_ account: Account, replacingID: String? = nil) {
        let key = replacingID ?? account.id
        if let i = accounts.firstIndex(where: { $0.id == key }) { accounts[i] = account }
        else { accounts.append(account) }
        saveConfig()
    }

    /// Verify IMAP+SMTP auth (unless `force`), then persist an inline-defined
    /// server, the Keychain password, and the account itself — one commit point.
    func saveAccount(_ account: Account, newServer: MailServer?, password: String?,
                     verifyVia target: (server: MailServer, username: String),
                     auth: SMTPClient.Auth?, replacingID: String?, force: Bool) async -> SaveResult {
        var effectivePassword = password
        if !force {
            guard let auth else { return .unverified(reason: "Enter a password or sign in with Google.", localNetwork: false) }
            do {
                try await verifyAuth(target: target, auth: auth)
            } catch {
                // Google shows app passwords grouped ("abcd efgh ijkl mnop") but they
                // contain no spaces — people paste them with the spaces and auth fails.
                // Retry once with whitespace stripped, and persist that form if it works.
                guard let pw = password, pw.contains(where: \.isWhitespace) else {
                    return await unverifiedResult(error, target: target)
                }
                let stripped = pw.filter { !$0.isWhitespace }
                guard !stripped.isEmpty, stripped != pw,
                      (try? await verifyAuth(target: target, auth: .login(password: stripped))) != nil else {
                    return await unverifiedResult(error, target: target)
                }
                effectivePassword = stripped
            }
        }
        if let newServer { upsertServer(newServer) }
        if let pw = effectivePassword, !pw.isEmpty {
            try? Keychain.set(pw, account: account.address, service: account.keychainService)
            try? OutboxEngine.writeCredentialFile(pw, to: MbsyncConfig.tokenURL(for: account))   // refresh mbsync's file in-hand
            outbox.clearPasswordCache()   // a credential changed → re-read on next use
        }
        upsertAccount(account, replacingID: replacingID)
        if replacingID == nil { refreshMail() }   // pull mail right after adding an account
        return .saved
    }

    /// Verify IMAP + SMTP login for a server/username/auth (throws on failure).
    private func verifyAuth(target: (server: MailServer, username: String), auth: SMTPClient.Auth) async throws {
        try await IMAPClient(server: target.server)
            .verify(username: target.username, auth: auth)
        try await SMTPClient(server: target.server)
            .verify(username: target.username, auth: auth)
    }

    /// Build the `.unverified` result with the standard local-network hint.
    private func unverifiedResult(_ error: Error, target: (server: MailServer, username: String)) async -> SaveResult {
        let localNetwork = await LocalNetwork.anyPrivate([target.server.imapHost, target.server.smtpHost])
        let hint = localNetwork
            ? " It's on your local network — opening System Settings ▸ Privacy & Security ▸ Local Network; enable Vireo there, then Save Anyway."
            : ""
        return .unverified(reason: error.localizedDescription + hint, localNetwork: localNetwork)
    }

    /// Reorder a group in the sidebar strip (drag-and-drop). `index` is the
    /// insertion slot in the pre-move array (same convention as moveFolder).
    func moveGroup(named name: String, toIndex index: Int) {
        guard let from = groups.firstIndex(where: { $0.name == name }) else { return }
        let moved = groups.remove(at: from)
        let dest = min(max(from < index ? index - 1 : index, 0), groups.count)
        groups.insert(moved, at: dest)
        saveConfig()
    }

    // Groups (no side effect — just commit).
    func upsertGroup(_ group: MailGroup, replacingID: String? = nil) {
        let key = replacingID ?? group.id
        if let i = groups.firstIndex(where: { $0.id == key }) { groups[i] = group }
        else { groups.append(group) }
        saveConfig()
    }

    // MARK: - Sync

    /// Launch orchestration: sync once, then on a steady interval — plus the
    /// other launch-time timers (drafts, reminders, workflow scheduler).
    /// Idempotent — safe to call from `.task` (runs once per launch). The
    /// sync interval is user-configurable (Settings ▸ Appearance → Checking
    /// for mail); the timer itself lives on SyncEngine.
    private var autoSyncStarted = false

    func startAutoSync() {
        guard !autoSyncStarted else { return }
        // Test host guard: `xcodebuild test` launches the full app to host the
        // test bundle. Don't sync the user's REAL accounts underneath the tests —
        // the integration suite redirects the maildir/support roots to temp dirs
        // (MbsyncConfig.maildirRootOverride et al.), and a live sync racing those
        // overrides would cross wires between the real store and the fixture.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil { return }
        // `--smoke` boots the real app to introspect its menus/windows, then exits in
        // ~2s (see SmokeTest). It must NOT sync the user's live accounts underneath.
        if SmokeTest.isActive { return }
        autoSyncStarted = true
        restoreDrafts()                 // bring back any drafts left from last session
        syncEngine.refresh()            // first sync as soon as the client opens
        syncEngine.startTimer()
        draftSaveTimer = Timer.scheduledTimer(withTimeInterval: Self.draftSaveInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.saveAllDrafts() }
        }
        // Snooze wake-ups: catch up anything that came due while the app was
        // closed, arm a PRECISE pre-banner wake for everything still pending,
        // then keep a minute-grain sweep as the safety net. Reconcile FIRST:
        // scheduled banners with no matching store entry (a crashed session,
        // an injected test reminder) would otherwise haunt every launch.
        ReminderStore.reconcileNotificationCenter(with: reminders.items)
        processDueReminders()
        reminders.items.forEach(scheduleWake(for:))
        reminderTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.processDueReminders() }
        }
        // The `scheduled` workflow trigger's wake source: catch up anything
        // missed while the app was closed (≤ the grace window), then arm one
        // timer for the earliest next fire. Behind the same test/`--smoke`
        // guards above — tests never tick it.
        startWorkflowScheduler()
        reminderCount = reminders.reminderMessageIDs.count
        reminders.$items
            .receive(on: DispatchQueue.main)
            .sink { [weak self] items in
                let count = items.filter { $0.kind == .reminder }.count
                if let self, self.reminderCount != count { self.reminderCount = count }
            }
            .store(in: &eventCancellables)
    }
    private var reminderTimer: Timer?

    /// React to the user changing the sync interval in Settings (forwarded —
    /// the timer and its tests/`--smoke` no-op guard live on the engine).
    func rescheduleAutoSync() { syncEngine.rescheduleTimer() }

    // MARK: - Draft persistence (local; survives quit/crash)

    private var draftSaveTimer: Timer?
    private static let draftSaveInterval: TimeInterval = 15

    /// 0.0.39 draft polish: continuous autosave. Every ComposeDraft is an
    /// ObservableObject — subscribe to the LIVE ones and snapshot to the
    /// DraftStore 2s after edits stop. Local-only on this path (the server
    /// APPEND stays at the key moments: minimize/window/stash), so typing
    /// never generates IMAP traffic. The 15s timer remains the backstop for
    /// anything unobserved.
    private var draftAutosaves: [UUID: AnyCancellable] = [:]
    private static let draftAutosaveDebounce: TimeInterval = 2

    func observeDraftForAutosave(_ draft: ComposeDraft) {
        guard draftAutosaves[draft.id] == nil else { return }
        draftAutosaves[draft.id] = draft.objectWillChange
            .debounce(for: .seconds(Self.draftAutosaveDebounce), scheduler: DispatchQueue.main)
            .sink { [weak self, weak draft] _ in
                guard let draft, !draft.isEmpty else { return }
                self?.draftStore.save(draft)
            }
    }

    /// Stop observing a draft that was sent or discarded (its snapshot is
    /// already deleted; a late debounce tick must not resurrect it).
    func stopDraftAutosave(_ id: UUID) { draftAutosaves[id] = nil }

    /// Every open/minimized/windowed draft worth keeping.
    private var liveDrafts: [ComposeDraft] {
        ([composeDraft].compactMap { $0 } + minimizedDrafts + Array(windowedDrafts.values))
            .filter { !$0.isEmpty }
    }

    /// Snapshot all live drafts to disk (called on a timer and at key moments).
    func saveAllDrafts() { liveDrafts.forEach { draftStore.save($0) } }

    /// Restore drafts persisted last session as minimized pills.
    private func restoreDrafts() {
        let restored = draftStore.loadAll().filter { d in
            !minimizedDrafts.contains { $0.id == d.id } && !d.isEmpty
        }
        minimizedDrafts.append(contentsOf: restored)
    }

    /// Fire-and-forget sync (UI button / timer). Forwarded to the engine.
    func refreshMail() { syncEngine.refresh() }

    /// Run a sync, serialized on the engine's chain so two `mbsync` runs never
    /// overlap. Returns the Task so callers that need the mail reconciled
    /// before acting can `await` it.
    @discardableResult
    func syncMail() -> Task<Void, Never> { syncEngine.sync() }

    /// `notmuch new` + refresh the list. Serialized by `refreshMail` so two never
    /// overlap (notmuch takes a db write lock). Clears the reader cache since new
    /// mail can extend existing threads.
    private func indexNewMail() async {
        // Quiet pass — `notmuch new` reports nothing added/removed/renamed — skips the
        // whole refresh cascade: no cache clear, no full list re-query, no sidebar
        // folder rescan + unread recount. Steady-state syncs with no new mail otherwise
        // churned every observer for nothing. On error, assume changed (a spurious
        // refresh is safe; a skipped real one is not).
        let changed = (try? await sync.reindex()) ?? true
        if changed {
            await retagAfterIndex()        // inbox hygiene + spam mirror + bogofilter (all fast)
            await notmuch.clearThreadCache()
            mailArrived += 1              // new mail → the list does a full re-query (not a scoped reconcile)
            inboxVersion += 1              // surface new mail NOW — never blocked on the LLM
        }
        // The assistant's LLM review is the slow part (model calls), so run it DETACHED:
        // the list already shows the mail; verdict badges fill in when it finishes.
        // Runs even on a quiet pass (cheap no-op when nothing is unreviewed) so a pass
        // halted by a model outage retries on the next sync tick, as documented there.
        // Self-guards against overlap + an unreachable model.
        Task { await self.assistant.catchUpAssistant() }
        // Human/automated screening (the tags behind `is:human`) also runs detached —
        // the first pass backfills the whole index (tens of thousands of header reads),
        // and even steady-state it must never delay new mail appearing. Runs on quiet
        // passes too (cheap no-op once the backlog is clear). Self-guarded.
        Task { await screenSenders() }
        // Nest notifications: announce new unread matches. Detached; the first
        // pass after launch primes silently.
        if changed {
            Task { await nestNotifier.check(nests: savedSearches, notmuch: notmuch) }
        }
        // Workflows (incl. §8 notification pipelines): evaluate the lastmod
        // window, at-most-once per message per workflow (durable seen-watermark),
        // notify banners batched per workflow per tick. Detached like the nest
        // notifier; overlapped ticks coalesce into a follow-up pass. Runs on
        // QUIET passes too (near-free: one revision read when nothing moved) so
        // an arrival missed under an overlap is caught within one sync interval,
        // not at the whim of the next changed pass.
        Task { await runWorkflows() }
    }

    /// Reconcile the index when the reader hits a stale path (a message file renamed/moved
    /// out from under notmuch). Routes through the SAME `indexNewMail` the sync uses, so the
    /// rename is detected once and the whole refresh cascade runs (cache clear, new-mail
    /// splice, screening, notifications) — a private `notmuch new` in the reader would consume
    /// that one-shot detection and silently drop unrelated new mail.
    func reconcileIndex() async { await indexNewMail() }

    /// Reload key for the message list: query + sync version.
    var reloadKey: String { "\(effectiveQuery.string)#\(inboxVersion)" }

    /// Credential files for mbsync's PassCmd (forwarded — OutboxEngine owns them).
    private func prepareCredentialFiles(accounts: [Account], servers: [MailServer]) async throws {
        try await outbox.prepareCredentialFiles(accounts: accounts, servers: servers)
    }

    /// The persisted servers PLUS any built-in presets an account references (Gmail's
    /// server is implicit and never stored). The sync + credential-file paths look up
    /// servers by name in this list, so without folding the preset back in, a Gmail
    /// account is silently skipped — no channel, no token, no mail.
    var resolvedServers: [MailServer] {
        guard accounts.contains(where: { $0.server == "Gmail" }),
              !servers.contains(where: { $0.name == "Gmail" }) else { return servers }
        return servers + [.gmail]
    }

    /// The default sending account: the configured default, else the first.
    var sendingAccount: Account? {
        accounts.first { $0.id == defaultAccount } ?? accounts.first
    }

    /// Set (or clear) the default sending account and persist it.
    func setDefaultAccount(_ id: String?) {
        defaultAccount = id
        saveConfig()
    }

    /// The server an account cites (Gmail is the implicit built-in preset).
    func mailServer(for account: Account) -> MailServer? {
        if account.server == "Gmail" { return .gmail }   // implicit, not a user-managed server
        return servers.first { $0.name == account.server }
    }

    // MARK: - Sending / auth resolution (forwarded — OutboxEngine owns them)

    /// Outgoing-mail machinery (decomposition cut #6): auth/credential
    /// resolution, SMTP send + optimistic local Sent append, server drafts.
    private(set) lazy var outbox = OutboxEngine(
        mailer: mailer, oauth: oauth,
        hooks: .init(
            accounts: { [weak self] in self?.accounts ?? [] },
            sendingAccount: { [weak self] in self?.sendingAccount },
            mailServer: { [weak self] in self?.mailServer(for: $0) },
            indexNewMail: { [weak self] in await self?.indexNewMail() },
            purgeLocalDraftFiles: { [weak self] in self?.purgeLocalDraftFiles(messageID: $0) }))

    func oauthClient(for server: MailServer) -> (id: String, secret: String)? {
        outbox.oauthClient(for: server)
    }
    func smtpAuth(for account: Account, server: MailServer) async throws -> SMTPClient.Auth {
        try await outbox.smtpAuth(for: account, server: server)
    }
    func sendMessage(_ outgoing: Mailer.Outgoing, account: Account) async throws {
        try await outbox.sendMessage(outgoing, account: account)
    }

    // MARK: - Sidebar organization (single-membership: an account is in one
    // group or none/top-level).

    var ungroupedAccounts: [Account] {
        accounts.filter { a in !groups.contains { $0.accounts.contains(a.id) } }
    }

    func accounts(in group: MailGroup) -> [Account] {
        group.accounts.compactMap { id in accounts.first { $0.id == id } }
    }

    /// A built-in, non-editable pseudo-group spanning every configured account —
    /// drives the pinned "All Accounts" sidebar row and its unified views.
    static let allAccountsName = "All Accounts"
    var allAccountsGroup: MailGroup { MailGroup(name: Self.allAccountsName, accounts: accounts.map(\.id)) }

    /// Resolve a group by name, including the synthetic "All Accounts" pseudo-group,
    /// so the query + folder logic treats it like any real group.
    func resolvedGroup(named name: String) -> MailGroup? {
        name == Self.allAccountsName ? allAccountsGroup : groups.first { $0.name == name }
    }

    // MARK: - Unread badges

    /// Sidebar badge counts (decomposition cut #9): the counter owns them;
    /// the sidebar observes it (`.environmentObject(state.unreadCounter)`).
    /// Persistent body-snippet store for the list's preview line (Appearance ▸
    /// "First characters of the message"): fetch-once, kept forever.
    private(set) lazy var snippetStore = SnippetStore(notmuch: notmuch)

    private(set) lazy var unreadCounter = UnreadCounter(
        notmuch: notmuch, folders: folderStore,
        hooks: .init(
            scope: { [weak self] in
                guard let self else { return .init(groups: [], accounts: [], nests: []) }
                return .init(groups: self.groups + [self.allAccountsGroup],
                             accounts: self.accounts, nests: self.savedSearches)
            },
            allMailExclusion: { [weak self] in self?.allMailFolderExclusion(unless: $0) }))
    func refreshUnreadCounts() { unreadCounter.refresh() }

    /// Threads optimistically shown as read (the dot cleared the instant they're
    /// opened) while notmuch commits the tag in the background. The list applies this
    /// as an overlay and reconciles against notmuch on reload.
    @Published var optimisticallyRead: Set<String> = []

    /// Move an account into `groupName` (or nil = top level), removing it from
    /// any group it was in.
    func moveAccount(_ address: String, toGroup groupName: String?) {
        moveAccount(address, toGroup: groupName, at: nil)   // append
    }

    /// Move `address` into `groupName` (nil = top level) at a specific position.
    /// `index` is the insertion index within that container; nil = append/end.
    /// Drives drag-to-reorder.
    func moveAccount(_ address: String, toGroup groupName: String?, at index: Int?) {
        for i in groups.indices { groups[i].accounts.removeAll { $0 == address } }
        if let groupName, let gi = groups.firstIndex(where: { $0.name == groupName }) {
            var arr = groups[gi].accounts
            arr.insert(address, at: max(0, min(index ?? arr.count, arr.count)))
            groups[gi].accounts = arr
        } else if let index {
            reorderUngrouped(address, toUngroupedIndex: index)   // top-level reorder
        }
        saveConfig()
    }

    /// Reposition a top-level (ungrouped) account within the global `accounts`
    /// array so it lands at ungrouped-index `k`.
    private func reorderUngrouped(_ address: String, toUngroupedIndex k: Int) {
        guard let from = accounts.firstIndex(where: { $0.id == address }) else { return }
        let acct = accounts.remove(at: from)
        let grouped: (String) -> Bool = { id in self.groups.contains { $0.accounts.contains(id) } }
        let ungroupedSlots = accounts.indices.filter { !grouped(accounts[$0].id) }
        let target = k < ungroupedSlots.count ? ungroupedSlots[k] : accounts.count
        accounts.insert(acct, at: target)
    }

    /// Rename an account's display label (its address/id is unchanged, so group
    /// membership is preserved).
    func renameAccount(_ address: String, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, let i = accounts.firstIndex(where: { $0.id == address }) else { return }
        accounts[i].displayName = trimmed
        saveConfig()
    }

    @discardableResult
    func createGroup(named name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !groups.contains(where: { $0.name == trimmed }) else { return false }
        groups.append(MailGroup(name: trimmed, accounts: []))
        saveConfig()
        return true
    }

    func deleteGroup(_ name: String) {
        groups.removeAll { $0.name == name }   // members fall back to top level
        if sidebarSelection == "group:\(name)" { sidebarSelection = "inbox" }
        saveConfig()
    }

    func renameGroup(_ oldName: String, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed != oldName,
              !groups.contains(where: { $0.name == trimmed }),
              let i = groups.firstIndex(where: { $0.name == oldName }) else { return }
        groups[i].name = trimmed
        if sidebarSelection == "group:\(oldName)" { sidebarSelection = "group:\(trimmed)" }
        saveConfig()
    }

    /// Remove an account from config + groups, delete its Keychain password,
    /// remove its downloaded mail, and purge it from the index.
    func deleteAccount(_ address: String) {
        guard let account = accounts.first(where: { $0.id == address }) else { return }
        Keychain.delete(account: account.username, service: account.keychainService)
        try? FileManager.default.removeItem(at: MbsyncConfig.tokenURL(for: account))   // its plaintext credential file
        outbox.clearPasswordCache(username: account.username)
        let maildirPath = "\(MbsyncConfig.maildirRoot)/\(account.maildir)"
        for i in groups.indices { groups[i].accounts.removeAll { $0 == address } }
        accounts.removeAll { $0.id == address }
        if sidebarSelection == address { sidebarSelection = "inbox" }
        saveConfig()
        // Delete downloaded mail and reindex so its messages leave the list.
        Task {
            try? FileManager.default.removeItem(atPath: maildirPath)
            try? await sync.reindex()
            inboxVersion += 1
        }
    }

    func accountName(_ address: String?) -> String {
        guard let address else { return "" }
        return accounts.first(where: { $0.id == address })?.displayName ?? address
    }

    // MARK: - Folders (forwarded — the store owns the cache, verbs, and paths)

    func folders(forAccountID id: String) -> [MailFolder] { folderStore.folders(forAccountID: id) }
    func menuFolders(accountID: String) -> [MailFolder] { folderStore.folders(forAccountID: accountID) }
    func loadFolders(for account: Account) { folderStore.loadFolders(for: account) }
    func refreshLoadedFolders() { folderStore.refreshLoadedFolders() }
    func moveFolder(accountID: String, folderID: String, toIndex: Int) {
        folderStore.moveFolder(accountID: accountID, folderID: folderID, toIndex: toIndex)
    }
    func isFolderHidden(accountID: String, relativePath: String) -> Bool {
        folderStore.isFolderHidden(accountID: accountID, relativePath: relativePath)
    }
    func setFolder(relativePath: String, hidden: Bool, accountID: String, pushToServer: Bool = true) {
        folderStore.setFolder(relativePath: relativePath, hidden: hidden,
                              accountID: accountID, pushToServer: pushToServer)
    }
    func reconcileSubscriptions() { folderStore.reconcileSubscriptions() }
    func createFolder(in account: Account, named name: String) { folderStore.createFolder(in: account, named: name) }
    func folderMessageCount(_ folder: MailFolder) async -> Int { await folderStore.folderMessageCount(folder) }
    func markFolderRead(_ folder: MailFolder) { folderStore.markFolderRead(folder) }
    func renameFolder(_ folder: MailFolder, to newName: String) { folderStore.renameFolder(folder, to: newName) }
    func emptyFolder(_ folder: MailFolder) { folderStore.emptyFolder(folder) }
    func deleteFolder(_ folder: MailFolder) { folderStore.deleteFolder(folder) }
    func commonFolders(inGroup group: MailGroup) -> [CommonFolder] { folderStore.commonFolders(inGroup: group) }

    /// Set (or clear, with nil) which folder an account uses for a role.
    /// Stays here: it edits ACCOUNT config, not the folder cache.
    func setFolderRole(account id: String, role: CommonFolder, folder: String?) {
        guard let i = accounts.firstIndex(where: { $0.id == id }) else { return }
        var roles = accounts[i].folderRoles ?? [:]
        if let folder, !folder.isEmpty { roles[role.rawValue] = folder } else { roles[role.rawValue] = nil }
        accounts[i].folderRoles = roles.isEmpty ? nil : roles
        saveConfig()
    }

    /// Query a group's common folder by unioning each member's matching folder.
    private func query(forGroup group: MailGroup, common: CommonFolder) -> NotmuchQuery {
        // Junk/Trash views show their PHYSICAL contents — same exclusion lift as
        // the per-account folder rows in query(forSidebarID:), or the group's
        // Junk/Trash item shows an empty pane over full folders.
        let liftExclusions = common == .junk || common == .trash
        let parts = group.accounts.flatMap { address in
            folders(forAccountID: address)
                .filter { $0.common == common }
                .map { liftExclusions ? NotmuchQuery.folderContents($0.notmuchPath)
                                      : NotmuchQuery.folder($0.notmuchPath) }
        }
        return parts.isEmpty ? .inbox : .anyOf(parts)
    }

    /// Map the current sidebar selection to a notmuch query.
    var selectedQuery: NotmuchQuery {
        // While a saved search's definition occupies the bar, the bar IS the
        // query — the scope must be all-mail, or edited chips would AND against
        // the stale stored snapshot. Action paths (badges, Mark All as Read) use
        // query(forSidebarID:) directly and keep the stored snapshot.
        if let name = activeSavedSearch, sidebarSelection == "saved:\(name)" {
            // A nest's terms live in the search bar; the scope is all mail —
            // unless the nest is marked Inbox Only, which narrows the scope.
            if let saved = savedSearches.first(where: { $0.name == name }), saved.inboxOnly {
                return .tag("inbox")
            }
            return .freeText("*")
        }
        return query(forSidebarID: sidebarSelection)
    }

    /// Map any sidebar item id to its notmuch query (so actions can target a
    /// right-clicked row, not just the active selection).
    /// True when a sidebar selection shows spam mail: the smart Spam view, an
    /// account's junk-ROLE folder ([Gmail]/Spam, Junk, …), or a group's common
    /// Junk view. The list/reader spam actions key off this — "Not Spam" must be
    /// offered in EVERY spam context, not just the smart view (field find
    /// 2026-07-15: in the Gmail account's Spam FOLDER the menu offered "Mark as
    /// Spam" instead, and rescuing was impossible from there).
    func isSpamContext(_ id: String?) -> Bool {
        Self.isSpamContext(id, junkPaths: junkFolderPaths())
    }
    /// Pure core (tests pin it): `junkPaths` = the accounts' junk-role folder paths.
    nonisolated static func isSpamContext(_ id: String?, junkPaths: [String]) -> Bool {
        guard let id else { return false }
        if id == "spam" { return true }
        if id.hasPrefix("folder:") {
            return junkPaths.contains(String(id.dropFirst("folder:".count)))
        }
        if id.hasPrefix("gfolder:") {
            let rest = id.dropFirst("gfolder:".count)
            if let colon = rest.firstIndex(of: ":") {
                return CommonFolder(rawValue: String(rest[..<colon])) == .junk
            }
        }
        return false
    }

    /// True when a sidebar selection shows trashed mail: an account's trash-ROLE
    /// folder or a group's common Trash view (there is no smart Trash mailbox).
    /// The spam-context twin: in a trash view the triage surfaces offer Restore
    /// instead of Trash — trashing what's already in the Trash is meaningless,
    /// and this catches EXTERNALLY-trashed mail too (moved there by another
    /// client, so it carries no local `deleted` tag for `isTrashed` to see).
    func isTrashContext(_ id: String?) -> Bool {
        Self.isTrashContext(id, trashPaths: trashFolderPaths())
    }
    /// Pure core (tests pin it): `trashPaths` = the accounts' trash-role folder paths.
    nonisolated static func isTrashContext(_ id: String?, trashPaths: [String]) -> Bool {
        guard let id else { return false }
        if id.hasPrefix("folder:") {
            return trashPaths.contains(String(id.dropFirst("folder:".count)))
        }
        if id.hasPrefix("gfolder:") {
            let rest = id.dropFirst("gfolder:".count)
            if let colon = rest.firstIndex(of: ":") {
                return CommonFolder(rawValue: String(rest[..<colon])) == .trash
            }
        }
        return false
    }

    func query(forSidebarID id: String?) -> NotmuchQuery {
        // A specific account folder: "folder:<maildir>/<relpath>". Junk/Trash
        // folder views show their PHYSICAL contents — their mail carries the
        // very tags (`spam`/`deleted`) the standard exclusions strip, which is
        // why clicking Spam used to show an empty pane over thousands of
        // messages (2026-07-14). folderContents names both tags to lift that.
        if let sel = id, sel.hasPrefix("folder:") {
            let path = String(sel.dropFirst("folder:".count))
            if junkFolderPaths().contains(path) || trashFolderPaths().contains(path) {
                return .folderContents(path)
            }
            return .folder(path)
        }
        // A saved search: its stored query IS the mailbox (narrowed to the
        // inbox when the nest is marked Inbox Only — badges and Mark All as
        // Read must agree with what the list shows).
        if let sel = id, sel.hasPrefix("saved:"),
           let saved = savedSearches.first(where: { $0.name == String(sel.dropFirst("saved:".count)) }) {
            let base = NotmuchQuery.freeText(saved.query)
            return saved.inboxOnly ? base.and(.tag("inbox")) : base
        }
        // A group's common folder, unioned across members: "gfolder:<Common>:<group>".
        if let sel = id, sel.hasPrefix("gfolder:") {
            let rest = sel.dropFirst("gfolder:".count)
            if let colon = rest.firstIndex(of: ":"),
               let common = CommonFolder(rawValue: String(rest[..<colon])),
               let group = resolvedGroup(named: String(rest[rest.index(after: colon)...])) {
                return query(forGroup: group, common: common)
            }
        }
        switch id {
        case "unread":  return .tag("unread")
        case "flagged": return .tag("flagged")
        case "spam":    return .tag("spam")
        case "snoozed": return .tag("snoozed")
        case "reminders":
            // Plain reminders touch no tags (by design), so the smart mailbox is
            // an id-list query straight from the store. Empty list → a term that
            // can never match (an empty freeText would mean "everything").
            let ids = reminders.reminderMessageIDs
            guard !ids.isEmpty else { return .freeText("id:vireo-no-pending-reminders") }
            return .freeText("(" + ids.sorted().map(NotmuchClient.idTerm).joined(separator: " or ") + ")")
        case "all":     return .freeText("*")
        case "inbox", .none: return .inbox
        case .some(let id):
            if id.hasPrefix("group:"), let group = resolvedGroup(named: String(id.dropFirst("group:".count))) {
                let paths = group.accounts
                    .compactMap { addr in accounts.first(where: { $0.id == addr })?.maildir }
                    .map { NotmuchQuery.path($0) }
                return paths.isEmpty ? .inbox : .anyOf(paths)
            }
            if let acct = accounts.first(where: { $0.id == id }) { return .path(acct.maildir) }
            return .inbox
        }
    }

    /// Mark every unread message under a sidebar item read, in a single notmuch pass —
    /// independent of how many rows the message list has loaded (so it clears the
    /// whole badge, not just the visible page).
    func markAllRead(sidebarID: String) {
        markRead(matching: query(forSidebarID: sidebarID).and(.tag("unread")), label: sidebarID)
    }

    /// Mark the inbox(es) of the given accounts read — matches what the account/group
    /// unread badge counts (inbox folders only, not spam/trash/archive).
    func markInboxRead(forAccounts ids: [String]) {
        let parts = ids.flatMap { id in
            folders(forAccountID: id).filter { $0.common == .inbox }.map { NotmuchQuery.folder($0.notmuchPath) }
        }
        guard !parts.isEmpty else { return }
        markRead(matching: NotmuchQuery.anyOf(parts).and(.tag("unread")), label: "inbox(\(ids.joined(separator: ",")))")
    }

    /// Mark whole threads read by their top message ids — the nest/pipeline
    /// banner's "Mark as Read" action. One batched tag write.
    func markThreadsRead(messageIDs: [String]) {
        guard !messageIDs.isEmpty else { return }
        let sel = "(" + messageIDs.map { "thread:{\(NotmuchClient.idTerm($0))}" }
            .joined(separator: " or ") + ") and tag:unread"
        Task {
            try? await notmuch.tag(remove: ["unread"], matching: sel)
            inboxVersion += 1
            refreshUnreadCounts()
        }
    }

    /// Shared one-pass "remove unread across a query" used by the mark-all-read paths.
    private func markRead(matching query: NotmuchQuery, label: String) {
        Task {
            do { try await notmuch.tag(remove: ["unread"], matching: query.string) }
            catch { DebugLog.log("mark all read failed (\(label)): \(error)") }
            inboxVersion += 1
            refreshUnreadCounts()
        }
    }

    /// The effective query = selected sidebar item, narrowed by the search chips +
    /// search field. Both go through `SearchQueryTranslator`, so bare words
    /// prefix-match and Datadog-style wildcards/exclusions work (raw notmuch syntax
    /// still passes through untouched).
    /// The search narrowing as the QUERY LAYER sees it — chips live, typed
    /// text debounced+stabilized (see `debouncedSearchText`). The LIVE compile
    /// (`currentSearchQueryString`) is still what save-nest and dirty checks
    /// read — saving must capture what's in the bar right now.
    private var queryLayerSearchString: String {
        SearchSuggestionEngine.compile(
            chips: searchChips, typedText: debouncedSearchText,
            newsletterSenders: newsletterSenders, groupOperators: searchGroupOps)
    }

    var effectiveQuery: NotmuchQuery {
        let terms = queryLayerSearchString
        var q = terms.isEmpty ? selectedQuery : selectedQuery.and(.freeText(terms))
        // Quick filters with a query term (Unread/Flagged/Attachments) narrow
        // the QUERY, not just the loaded rows: client-side filtering inside the
        // 2000-row window silently dropped older matches — an Unread view of 12
        // under a truthful badge of 49. (Threads stays client-side: "multi-
        // message conversation" isn't a notmuch term.) The list reloads on
        // toggle automatically — these terms are part of reloadKey.
        let filterTerms = listFilters.compactMap(\.queryTerm)
        if !filterTerms.isEmpty {
            q = q.and(.freeText(filterTerms.joined(separator: " and ")))
        }
        // All-mail nests never surface the Trash/Spam FOLDERS unless the query
        // names a folder explicitly. Tag exclusions already hide tagged mail;
        // this closes the tag/folder-disagreement gap (a stranded move left a
        // Trash file untagged and it haunted a nest as phantom unread).
        if let sel = sidebarSelection, sel.hasPrefix("saved:"),
           let saved = savedSearches.first(where: { $0.name == String(sel.dropFirst("saved:".count)) }),
           !saved.inboxOnly,
           let exclusion = allMailFolderExclusion(unless: q.string) {
            q = q.and(.freeText(exclusion))
        }
        return q
    }

    /// "not (folder:…Trash… or …Spam… or …Sent…)" over every trash/junk/sent-role
    /// folder — nil when the query already targets folders explicitly (the user's
    /// `folder:` beats the guard) or no such folders exist yet.
    ///
    /// Sent is excluded on purpose: nests are about mail you RECEIVE. Your own
    /// sent messages match nest terms constantly (the screener tags you `known`,
    /// your subjects match subject chips) — but a sent message still surfaces
    /// through its THREAD whenever someone replies, because the inbound reply is
    /// what matches the query. Standalone outbound mail stays in Sent.
    func allMailFolderExclusion(unless query: String) -> String? {
        guard !query.contains("folder:"), !query.contains("path:") else { return nil }
        let paths = trashFolderPaths() + junkFolderPaths() + sentFolderPaths()
        guard !paths.isEmpty else { return nil }
        return "not (" + paths.map { "folder:\"\($0)\"" }.joined(separator: " or ") + ")"
    }

    // MARK: - Saved searches (smart mailboxes from the search bar)

    /// Senders recorded with a List-Unsubscribe header — the data behind
    /// `is:newsletter`. Unsubscribed ones stay in: their old mail is still a
    /// newsletter.
    var newsletterSenders: [String] {
        subscriptions.all.map { $0.senderEmail.lowercased() }
    }

    /// The user's explicit per-field and/or choices for chip groups (the strip's
    /// connector toggle). Fields absent here use the engine's defaults
    /// (or for from/to, and elsewhere). Transient search state, like the chips.
    @Published var searchGroupOps: [String: String] = [:]

    func groupOperator(for field: String) -> String {
        searchGroupOps[field] ?? SearchSuggestionEngine.defaultGroupOperator(for: field)
    }

    func toggleGroupOperator(for field: String) {
        searchGroupOps[field] = groupOperator(for: field) == "or" ? "and" : "or"
    }

    /// Query Workbench: while true the reader pane is a full-height query editor
    /// (multi-line text, live count, cheatsheet). Set ONLY on deliberate raw-mode
    /// entry — clicking {} to melt, or {} again while already raw — never on mere
    /// focus or typing. Cleared by Done/Esc, un-melt, clear, or opening a message.
    @Published var queryWorkbenchActive = false

    /// Snapshot taken when melting, so a PRISTINE raw query (text unchanged since
    /// the melt) can flip straight back to its chips. Any edit forfeits the
    /// return trip — we never reverse-parse.
    private var meltSnapshot: (chips: [SearchChip], ops: [String: String],
                               text: String, melted: String)?

    /// Melt the structured search into FRIENDLY query text in the search field
    /// for hand-editing (`from:(*@a.org OR *@b.org) …`, never compiled regex —
    /// the translator compiles at query time either way). Chips are a view over
    /// query text; this just switches views.
    func meltSearchToQuery() {
        let friendly = SearchSuggestionEngine.friendlyText(
            chips: searchChips, typedText: searchText, groupOperators: searchGroupOps)
        meltSnapshot = (searchChips, searchGroupOps, searchText, friendly)
        searchChips = []
        searchGroupOps = [:]
        searchText = friendly
        commitSearchTextNow()
    }

    /// True while the melted text is untouched — the {} button can restore chips.
    var canUnmeltSearch: Bool {
        searchChips.isEmpty && meltSnapshot?.melted == searchText
    }

    /// Pristine raw query → back to the exact chips/operators it came from.
    func unmeltSearch() {
        guard canUnmeltSearch, let snapshot = meltSnapshot else { return }
        searchChips = snapshot.chips
        searchGroupOps = snapshot.ops
        searchText = snapshot.text
        commitSearchTextNow()
        meltSnapshot = nil
        queryWorkbenchActive = false   // back in chip-land, reader returns
    }

    /// The current search (chips + typed text) compiled to notmuch syntax — the
    /// narrowing part of `effectiveQuery`, and what "Save as Smart Mailbox" stores.
    /// Same-field include chips OR together (see SearchSuggestionEngine.compile).
    var currentSearchQueryString: String {
        SearchSuggestionEngine.compile(chips: searchChips, typedText: searchText,
                                       newsletterSenders: newsletterSenders,
                                       groupOperators: searchGroupOps)
    }

    /// The user is running a DELIBERATE search of their own (typed text / chips),
    /// as opposed to browsing a view. A selected nest also occupies the search
    /// bar, but that's still browsing — its results must match its badge, which
    /// counts with the standard exclusions. Deliberate searches lift the snoozed
    /// exclusion (Gmail model: snoozed mail hides from views, not from search).
    var isExplicitSearch: Bool {
        // Reads the QUERY-layer compile (not the live one) so the snoozed
        // exclusion flips in step with the query the list actually shows.
        activeSavedSearch == nil && !queryLayerSearchString.isEmpty
    }

    /// The saved search whose definition currently occupies the search bar
    /// (set by selecting it in the sidebar). Drives the Save / Save As… / Revert
    /// affordances.
    @Published var activeSavedSearch: String?

    /// Load a saved search's definition into the bar. Legacy entries (compiled
    /// string only) load as raw query text — still editable, and re-saving
    /// upgrades them to the structured form.
    private func loadSavedSearch(_ saved: SavedSearch) {
        searchChips = saved.chips
        searchGroupOps = saved.groupOps
        searchText = (saved.chips.isEmpty && saved.text.isEmpty) ? saved.query : saved.text
        commitSearchTextNow()
        activeSavedSearch = saved.name
    }

    /// The bar has diverged from the active saved search's stored definition.
    var activeSavedSearchIsDirty: Bool {
        guard let name = activeSavedSearch,
              let saved = savedSearches.first(where: { $0.name == name }) else { return false }
        return currentSearchQueryString != saved.query
    }

    /// Datadog's "Save current view": overwrite the active saved search with
    /// what's in the bar now.
    func updateActiveSavedSearch() {
        guard let name = activeSavedSearch,
              let i = savedSearches.firstIndex(where: { $0.name == name }) else { return }
        savedSearches[i].chips = searchChips
        savedSearches[i].text = searchText
        savedSearches[i].groupOps = searchGroupOps
        savedSearches[i].query = currentSearchQueryString
        saveConfig()
        refreshUnreadCounts()
    }

    /// Throw away bar edits and reload the active saved search's definition.
    func revertActiveSavedSearch() {
        guard let name = activeSavedSearch,
              let saved = savedSearches.first(where: { $0.name == name }) else { return }
        loadSavedSearch(saved)
    }

    /// Pin the current search to the sidebar. The saved query is GLOBAL (all
    /// mail), not scoped to whatever sidebar item happens to be selected — "all
    /// emails from X with attachments" shouldn't quietly mean "…in this folder".
    /// On success the new mailbox is selected; its definition stays in the bar,
    /// visible and editable.
    @discardableResult
    func saveCurrentSearch(named name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        let query = currentSearchQueryString
        guard !trimmed.isEmpty, !query.isEmpty,
              !savedSearches.contains(where: { $0.name == trimmed }) else { return false }
        savedSearches.append(SavedSearch(name: trimmed, query: query, chips: searchChips,
                                         text: searchText, groupOps: searchGroupOps))
        saveConfig()
        sidebarSelection = "saved:\(trimmed)"   // didSet loads it back as active
        refreshUnreadCounts()
        return true
    }

    func deleteSavedSearch(_ name: String) {
        savedSearches.removeAll { $0.name == name }
        if activeSavedSearch == name { activeSavedSearch = nil; clearSearch() }
        if sidebarSelection == "saved:\(name)" { sidebarSelection = "inbox" }
        saveConfig()
    }

    /// Set a nest's sidebar icon/color ("Change Icon…"). nil icon = the default
    /// bird; nil color = the default row grey. Live-applied from the picker.
    func setSavedSearchStyle(_ name: String, icon: String?, color: String?) {
        guard let i = savedSearches.firstIndex(where: { $0.name == name }) else { return }
        savedSearches[i].icon = icon
        savedSearches[i].color = color
        saveConfig()
    }

    // MARK: - Notification pipelines (the §8 lens over notify-only workflows)

    /// Add a pipeline = add its notify-only workflow (marked `.pipeline`).
    /// Reuses the workflow enable path so an enabled pipeline primes its
    /// watermark now, exactly like any enabled workflow.
    func addPipeline(_ pipeline: NotificationPipeline) {
        addWorkflow(Workflow(pipeline: pipeline))
        if pipeline.enabled { Task { _ = await ReminderStore.ensureAuthorized() } }
    }

    /// Apply a lens edit to the underlying workflow — enable/disable priming,
    /// grouped undo, and seen-state all flow through `updateWorkflow`.
    func updatePipeline(_ pipeline: NotificationPipeline) {
        guard let existing = workflows.first(where: { $0.id == pipeline.id }) else { return }
        updateWorkflow(existing.applying(pipeline: pipeline))
    }

    func removePipeline(_ id: UUID) { removeWorkflow(id) }

    // MARK: - Workflows (CRUD — the engine lives in WorkflowEngine.swift)

    /// The "make this a workflow" entry points (search bar save menu, a Nest's
    /// context menu, the pane's New Workflow button): create it DISABLED with
    /// no actions yet, and stage the deep-link so Settings ▸ Workflows opens
    /// with it selected in the editor. The caller opens the settings window.
    /// Pass the structured definition (chips/text/groupOps) when the source
    /// has one — the editor then renders the same pills as the search bar.
    @discardableResult
    func createWorkflow(named name: String, condition: String,
                        chips: [SearchChip] = [], text: String = "",
                        groupOps: [String: String] = [:]) -> Workflow {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        let workflow = Workflow(name: trimmed.isEmpty ? "New workflow" : trimmed,
                                condition: condition, chips: chips, text: text,
                                groupOps: groupOps, actions: [])
        workflows.append(workflow)
        saveConfig()
        requestedWorkflowID = workflow.id
        requestedSettingsTab = .workflows
        return workflow
    }

    /// Compile a workflow's structured definition to its executable condition —
    /// the search bar's own compiler, same newsletter-sender context.
    func compiledWorkflowCondition(chips: [SearchChip], text: String,
                                   groupOps: [String: String]) -> String {
        SearchSuggestionEngine.compile(chips: chips, typedText: text,
                                       newsletterSenders: newsletterSenders,
                                       groupOperators: groupOps)
    }

    func addWorkflow(_ workflow: Workflow) {
        workflows.append(workflow)
        saveConfig()
        if workflow.enabled { Task { await runWorkflows() } }   // prime the watermark now
        // Scheduled workflows prime their window stamp at save (first fire =
        // the NEXT scheduled time, never a storm now) and re-arm the timer.
        primeScheduledWorkflowState()
        rescheduleWorkflowTimer()
    }

    func updateWorkflow(_ workflow: Workflow) {
        guard let i = workflows.firstIndex(where: { $0.id == workflow.id }) else { return }
        let wasEnabled = workflows[i].enabled
        workflows[i] = workflow
        saveConfig()
        if workflow.enabled && !wasEnabled {
            // Prime immediately: mail arriving before the next sync tick would
            // otherwise be judged against no watermark and skipped silently.
            Task { await runWorkflows() }
        } else if !workflow.enabled && wasEnabled {
            // Dropping the toggle drops its memory — re-enabling re-primes,
            // so the disabled stretch never fires retroactively.
            workflowState.drop(workflow.id)
        }
        // Covers enable AND a trigger/fire-time edit while enabled: stamp any
        // unstamped scheduled workflow (first fire = next scheduled time) and
        // re-arm for the new landscape.
        primeScheduledWorkflowState()
        rescheduleWorkflowTimer()
    }

    func removeWorkflow(_ id: UUID) {
        workflows.removeAll { $0.id == id }
        workflowState.purge(id)   // delete drops watermark AND llm spend
        saveConfig()
        rescheduleWorkflowTimer()
    }

    /// Grant the `webhook` egress for these hosts — called from the enable
    /// flow after the user explicitly confirms them (never implicitly).
    func authorizeWebhookHosts(_ hosts: [String]) {
        let new = hosts.filter { !authorizedWebhookHosts.contains($0) }
        guard !new.isEmpty else { return }
        authorizedWebhookHosts.append(contentsOf: new)
        saveConfig()
    }

    func revokeWebhookHost(_ host: String) {
        authorizedWebhookHosts.removeAll { $0 == host }
        saveConfig()
    }

    /// A pipeline banner click runs the rule's query as a deliberate all-mail
    /// search — the same view the rule watches.
    func revealSearch(_ query: String) {
        clearSearch()
        sidebarSelection = "all"
        searchText = query
        commitSearchTextNow()
    }

    /// Reorder a nest in the sidebar (drag-and-drop). `index` is the insertion
    /// slot in the pre-move array (same convention as moveFolder). Persists —
    /// the NESTS section order is the savedSearches array order.
    func moveSavedSearch(named name: String, toIndex index: Int) {
        guard let from = savedSearches.firstIndex(where: { $0.name == name }) else { return }
        let moved = savedSearches.remove(at: from)
        let dest = min(max(from < index ? index - 1 : index, 0), savedSearches.count)
        savedSearches.insert(moved, at: dest)
        saveConfig()
    }

    /// Toggle a nest's new-mail notification. Authorization is requested on
    /// first enable — the moment of expressed intent.
    func setSavedSearchNotify(_ name: String, _ on: Bool) {
        guard let i = savedSearches.firstIndex(where: { $0.name == name }) else { return }
        savedSearches[i].notify = on
        saveConfig()
        if on { Task { _ = await ReminderStore.ensureAuthorized() } }
    }

    /// Toggle a nest between all-mail and inbox-only scope. The badge, the live
    /// list, and Mark All as Read all follow (they share the same scoped query).
    func setSavedSearchInboxOnly(_ name: String, _ on: Bool) {
        guard let i = savedSearches.firstIndex(where: { $0.name == name }) else { return }
        savedSearches[i].inboxOnly = on
        saveConfig()
        refreshUnreadCounts()
        if activeSavedSearch == name { inboxVersion += 1 }   // re-query the visible list
    }

    /// Account-row "Change Icon…". Same nil semantics as the nest version.
    func setAccountStyle(_ id: String, icon: String?, color: String?) {
        guard let i = accounts.firstIndex(where: { $0.id == id }) else { return }
        accounts[i].icon = icon
        accounts[i].color = color
        saveConfig()
    }

    /// Group-row "Change Icon…". Same nil semantics as the nest version.
    func setGroupStyle(_ name: String, icon: String?, color: String?) {
        guard let i = groups.firstIndex(where: { $0.name == name }) else { return }
        groups[i].icon = icon
        groups[i].color = color
        saveConfig()
    }

    func renameSavedSearch(_ oldName: String, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed != oldName,
              !savedSearches.contains(where: { $0.name == trimmed }),
              let i = savedSearches.firstIndex(where: { $0.name == oldName }) else { return }
        savedSearches[i].name = trimmed
        if sidebarSelection == "saved:\(oldName)" { sidebarSelection = "saved:\(trimmed)" }
        saveConfig()
    }

    // MARK: - Signatures (the library behind Settings ▸ Signatures)

    /// Attach each signature's rich body to its config metadata: the current
    /// in-memory body when the id is already loaded (never clobber live edits),
    /// else the keyed-archive file, else empty (tolerant of a missing file).
    private func hydratedSignatures(_ metas: [Signature]) -> [Signature] {
        metas.map { meta in
            var sig = meta
            sig.body = liveSignatureBodies[meta.id]
                ?? signatures.first(where: { $0.id == meta.id })?.body
                ?? signatureStore.loadBody(for: meta.id)
                ?? NSAttributedString()
            return sig
        }
    }

    /// Create an empty signature ("New Signature", unique-ified) and return it
    /// so the pane can select it immediately.
    @discardableResult
    func addSignature() -> Signature {
        let name = Signature.uniqueName("New Signature", existing: signatures.map(\.name))
        let signature = Signature(id: UUID(), name: name)
        signatures.append(signature)
        signatureStore.saveBody(signature.body, for: signature.id)
        saveConfig()
        return signature
    }

    func renameSignature(_ id: UUID, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty,
              !signatures.contains(where: { $0.name == trimmed }),
              let i = signatures.firstIndex(where: { $0.id == id }) else { return }
        signatures[i].name = trimmed
        saveConfig()
    }

    /// Delete a signature. Accounts that referenced it fall back to None —
    /// the confirm alert says so before this runs.
    func deleteSignature(_ id: UUID) {
        flushSignatureBodySave()
        signatures.removeAll { $0.id == id }
        accounts = Signature.clearingReferences(to: id, in: accounts)
        signatureStore.deleteBody(for: id)
        liveSignatureBodies[id] = nil
        saveConfig()
    }

    /// Live edit from the Signatures pane's editor. The body goes to a
    /// NON-published cache — keystrokes must never invalidate AppState
    /// observers (rule of the house, 0.0.16/0.0.23: hot-frequency state stays
    /// off app-wide @Published; the first version of this method mutated the
    /// published `signatures` array per keystroke and typed at ~500ms/char).
    /// Reads are cache-first via `signatureBody(id:)`; the disk write stays
    /// debounced; the @Published array carries metadata + load-time bodies only.
    func updateSignatureBody(_ id: UUID, body: NSAttributedString) {
        liveSignatureBodies[id] = body
        pendingSignatureSave = id
        signatureSaveDebounce?.cancel()
        signatureSaveDebounce = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
            self?.flushSignatureBodySave()
        }
    }

    /// Write the pending body now (editor closing, signature deleted, quit).
    func flushSignatureBodySave() {
        signatureSaveDebounce?.cancel()
        signatureSaveDebounce = nil
        guard let id = pendingSignatureSave else { return }
        pendingSignatureSave = nil
        if let body = liveSignatureBodies[id] {
            signatureStore.saveBody(body, for: id)
        }
    }

    private var signatureSaveDebounce: Task<Void, Never>?
    private var pendingSignatureSave: UUID?
    /// Bodies edited this session, keyed by signature id — deliberately NOT
    /// @Published (see updateSignatureBody). Kept for the session: it is the
    /// canonical copy once an edit exists; disk and the array trail it.
    private var liveSignatureBodies: [UUID: NSAttributedString] = [:]

    /// The current rich body for a signature id: the live edit when one exists,
    /// else the loaded copy. EVERY body read goes through here — reading the
    /// array directly can return a stale pre-edit body.
    func signatureBody(id: UUID) -> NSAttributedString? {
        liveSignatureBodies[id] ?? signatures.first { $0.id == id }?.body
    }

    /// The rich signature body a draft from this account should insert — nil
    /// when the account has none (or its signature was deleted).
    func signatureBody(for account: Account?) -> NSAttributedString? {
        guard let id = account?.signatureID else { return nil }
        return signatureBody(id: id)
    }

    // MARK: - Search chips (structured include/exclude tokens)

    /// Add a structured search chip. A chip on the same field+value is flipped in
    /// place rather than duplicated — "exclude X" while already including X just
    /// changes its polarity.
    func addSearchChip(field: String, value: String, negated: Bool = false) {
        let v = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !v.isEmpty else { return }
        if let i = searchChips.firstIndex(where: {
            $0.field == field && $0.value.caseInsensitiveCompare(v) == .orderedSame
        }) {
            searchChips[i] = SearchChip(field: field, value: searchChips[i].value,
                                        negated: negated, id: searchChips[i].id)
        } else {
            searchChips.append(SearchChip(field: field, value: v, negated: negated))
        }
    }

    /// Flip a chip between include and exclude.
    func toggleSearchChip(_ chip: SearchChip) {
        guard let i = searchChips.firstIndex(where: { $0.id == chip.id }) else { return }
        searchChips[i] = chip.toggled()
    }

    func removeSearchChip(_ chip: SearchChip) {
        searchChips.removeAll { $0.id == chip.id }
        if selectedSearchChip == chip.id { selectedSearchChip = nil }
    }

    /// The chip armed for deletion by a first Backspace on the empty field
    /// (compose's two-step recipient-pill pattern; the strip renders it ringed).
    /// Any typing or chip mutation disarms it.
    @Published var selectedSearchChip: UUID?

    /// Clear the whole search — typed text, chips, and operator choices (the ⨯ button).
    func clearSearch() {
        searchText = ""
        commitSearchTextNow()
        searchChips = []
        searchGroupOps = [:]
        selectedSearchChip = nil
        meltSnapshot = nil
        queryWorkbenchActive = false
    }

    /// The sender address of one message — for the include/exclude-sender search
    /// affordances, where the list row only has a display string. Reads the From
    /// header straight from the maildir file; no notmuch show round-trip.
    func senderAddress(ofMessageID id: String) async -> String? {
        guard let file = (try? await notmuch.files(matching: NotmuchClient.idTerm(id)))?.first else { return nil }
        return MailSender.address(file: file)
    }

    /// Memoized suggestion counts (see SuggestionCountCache): typing reshuffles
    /// the dropdown constantly, and identical projected queries must not
    /// re-spawn `notmuch count` subprocesses on the interactive lane.
    private var suggestionCounts = SuggestionCountCache()

    /// The message count a dropdown suggestion would yield if accepted — the
    /// sidebar scope AND the projected search terms. nil on any failure (a count
    /// is decoration; it never blocks the dropdown).
    func count(accepting chip: SearchChip) async -> Int? {
        let terms = SearchSuggestionEngine.projectedQueryTerms(
            accepting: chip, currentChips: searchChips, typedText: searchText,
            newsletterSenders: newsletterSenders, groupOperators: searchGroupOps)
        let key = SuggestionCountCache.key(terms: terms, scope: selectedQuery.string,
                                           includeSnoozed: isExplicitSearch)
        if let cached = suggestionCounts.value(for: key) { return cached }
        guard let n = try? await notmuch.count(selectedQuery.and(.freeText(terms)),
                                               includeSnoozed: isExplicitSearch) else { return nil }
        suggestionCounts.set(n, for: key)
        return n
    }

    /// Suggestion count against an ARBITRARY definition (the workflow condition
    /// editor's staged chips+text), not the live search — same shape as
    /// `count(accepting:)` but the caller owns the context.
    func count(accepting chip: SearchChip, chips: [SearchChip], text: String,
               groupOps: [String: String]) async -> Int? {
        let head = SearchSuggestionEngine.head(of: text)
        let terms = SearchSuggestionEngine.compile(chips: chips + [chip], typedText: head,
                                                   newsletterSenders: newsletterSenders,
                                                   groupOperators: groupOps)
        guard !terms.isEmpty else { return nil }
        let key = SuggestionCountCache.key(terms: terms, scope: "workflow", includeSnoozed: false)
        if let cached = suggestionCounts.value(for: key) { return cached }
        guard let n = try? await notmuch.count(.freeText(terms), lane: .background) else { return nil }
        suggestionCounts.set(n, for: key)
        return n
    }

    /// The message count the current search would yield with `chip` REMOVED —
    /// the zero-results rescue ("drop this chip and you'd have N matches").
    /// nil on failure; the rescue row just doesn't show.
    func count(dropping chip: SearchChip) async -> Int? {
        let remaining = searchChips.filter { $0.id != chip.id }
        let terms = SearchSuggestionEngine.compile(chips: remaining, typedText: searchText,
                                                   newsletterSenders: newsletterSenders,
                                                   groupOperators: searchGroupOps)
        let q = terms.isEmpty ? selectedQuery : selectedQuery.and(.freeText(terms))
        return try? await notmuch.count(q, includeSnoozed: isExplicitSearch)
    }

    /// Tags known to the index, for the search autocomplete. Refreshed lazily when
    /// the search field appears; tags change rarely enough that stale-until-next-
    /// focus is fine.
    @Published var knownTags: [String] = []
    func refreshKnownTags() async {
        let tags = (try? await notmuch.allTags()) ?? knownTags
        if tags != knownTags { knownTags = tags }   // same-value publish = free window invalidation
    }

    /// Apply the active filter chips to an already-loaded thread list. All four
    /// criteria are derivable from `ThreadSummary`, so this is in-memory.
    func filtered(_ threads: [ThreadSummary]) -> [ThreadSummary] {
        guard !listFilters.isEmpty else { return threads }
        return threads.filter { t in
            listFilters.allSatisfy { filter in
                switch filter {
                case .unread:      return t.isUnread
                case .flagged:     return t.isFlagged
                case .attachments: return t.hasAttachment
                case .threads:     return t.total > 1
                }
            }
        }
    }

    // MARK: - Triage (tagging)
    //
    // Every triage verb is a tag edit on a notmuch selector. List actions target
    // the whole thread (`thread:<id>`); reader actions target the open message
    // (`id:<id>`). After the edit we bump `inboxVersion` so the list re-queries
    // and the change is reflected (notmuch search is millisecond-fast).
    //
    // Standard notmuch tag conventions: presence of `unread` = unread;
    // `flagged` = starred; `inbox` = in the inbox (archive removes it);
    // `deleted` = trashed (excluded from every search — see NotmuchClient).

    private func selector(thread: ThreadSummary) -> String { "thread:\(thread.threadID)" }
    private func selector(message id: String) -> String { NotmuchClient.idTerm(id) }

    /// Trash = hide locally (tag `deleted`) for instant feedback AND move the
    /// message(s) to the server's Trash folder so deleted mail ends up where
    /// other clients keep it. The IMAP move is best-effort: if it fails, the
    /// message stays soft-deleted (tagged), which the next sync flags on the
    /// server anyway.
    /// Publish a triage `.outcome` so listeners react: the assistant strikes the affected
    /// verdicts ("Deleted"/"Archived"/"Moved"), and the undo log records the inverse. The
    /// `files` are captured here (before any move) so a subscriber can resolve the source
    /// folders. Used for archive (tag-only); trash and move publish inline so they can
    /// capture the pre-move paths in the same awaited step.
    /// (account maildir, IMAP folder) from a maildir file path — no UID needed.
    /// `<root>/<acct>/<folder…>/{cur|new}/<name>`
    static func folderLocation(_ path: String) -> (accountMaildir: String, folder: String)? {
        let root = MbsyncConfig.maildirRoot + "/"
        guard path.hasPrefix(root) else { return nil }
        let comps = path.dropFirst(root.count).split(separator: "/").map(String.init)
        guard comps.count >= 3, let box = comps.lastIndex(where: { $0 == "cur" || $0 == "new" }), box >= 2 else { return nil }
        return (comps[0], comps[1..<box].joined(separator: "/"))
    }

    /// The bare `Message-ID` (no angle brackets) from a maildir file's headers, to
    /// resolve the live server UID for IMAP commands. Reads only the header block.
    /// `nonisolated` — a pure file read, also called off the main actor (LLM).
    nonisolated static func messageID(fromFile path: String) -> String? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        let head = data.prefix(16384)
        if let text = String(data: head, encoding: .utf8) ?? String(data: head, encoding: .isoLatin1) {
            let headerText = text.replacingOccurrences(of: "\r\n", with: "\n")
            let block = headerText.range(of: "\n\n").map { String(headerText[..<$0.lowerBound]) } ?? headerText
            var value: String?
            var capturing = false
            for line in block.components(separatedBy: "\n") {
                if capturing {
                    if line.first == " " || line.first == "\t" { value? += line; continue }
                    break
                }
                if line.lowercased().hasPrefix("message-id:") {
                    value = String(line.dropFirst("message-id:".count)); capturing = true
                }
            }
            if let v = value {
                let id: String
                if let lt = v.firstIndex(of: "<"),
                   let gt = v[lt...].firstIndex(of: ">"), v.index(after: lt) <= gt {
                    // notmuch normalizes bracketed ids by stripping internal whitespace —
                    // some malformed senders emit e.g. `<a."LOCAL SERVICE"@b>`, and notmuch
                    // indexes it as `a."LOCALSERVICE"@b`.
                    id = String(v[v.index(after: lt)..<gt]).filter { !$0.isWhitespace }
                } else {
                    // NO angle brackets: notmuch does NOT fall back to the file hash —
                    // it indexes the raw trimmed value verbatim (spaces and case kept).
                    // Hashing here instead gave an id the DB doesn't know, so every
                    // id:-keyed tag write silently no-opped and bogofilter re-classified
                    // the same bracket-less-id spam every sync, forever (field find
                    // 2026-07-16: 448 messages × 12 passes/day on Kess's machine).
                    id = v.trimmingCharacters(in: .whitespaces)
                }
                if !id.isEmpty { return normalizedNotmuchID(id) }
            }
        }
        // No usable Message-ID header at all. notmuch synthesizes a stable id as
        // "notmuch-sha1-<sha1 of the whole file>", so we reproduce that EXACT scheme:
        // our id then equals the DB's id, and tag writes, the assistant verdict store,
        // and the inline badge all resolve instead of silently dropping the message.
        let digest = Insecure.SHA1.hash(data: data)
        return "notmuch-sha1-" + digest.map { String(format: "%02x", $0) }.joined()
    }

    /// notmuch caps message-id terms: an id longer than 189 bytes is stored as
    /// "notmuch-sha1-<sha1 of the id INCLUDING its trailing NUL>" (the C
    /// `_notmuch_sha1_of_string` hashes strlen+1 bytes). Verified against the
    /// bundled notmuch: ≤189 kept verbatim, ≥190 compressed.
    nonisolated static func normalizedNotmuchID(_ id: String) -> String {
        var bytes = Array(id.utf8)
        guard bytes.count > 189 else { return id }
        bytes.append(0)
        let digest = Insecure.SHA1.hash(data: Data(bytes))
        return "notmuch-sha1-" + digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Apply a tag edit to a selector, then refresh the list (forwarded).
    private func applyTags(add: [String] = [], remove: [String] = [], to selector: String) {
        triage.applyTags(add: add, remove: remove, to: selector)
    }

    // Thread-level (message list).
    func archive(_ t: ThreadSummary)      { archiveWithMove(selector: selector(thread: t)) }
    func trash(_ t: ThreadSummary)        { trashWithMove(selector: selector(thread: t)) }
    func move(_ t: ThreadSummary, to folder: MailFolder) { moveToFolder(selector: selector(thread: t), to: folder) }
    /// Thread-row star, Gmail model: starring flags the row's REPRESENTATIVE
    /// message (its top/newest), NOT every message in the conversation —
    /// thread-wide tagging lit a star on every sub-row. The row still shows a
    /// star whenever ANY message has one (thread tags are a whole-thread
    /// union), and un-starring clears the whole thread so the row's star
    /// actually goes out wherever the flags sit.
    func toggleFlag(_ t: ThreadSummary) {
        if t.isFlagged {
            applyTags(add: [], remove: ["flagged"], to: selector(thread: t))
        } else {
            applyTags(add: ["flagged"], remove: [], to: selector(message: t.topMessageID))
        }
    }
    func toggleUnread(_ t: ThreadSummary) {
        if !t.isUnread { optimisticallyRead.remove(t.id) }   // explicit "mark unread" wins over an optimistic read
        applyTags(add: t.isUnread ? [] : ["unread"], remove: t.isUnread ? ["unread"] : [], to: selector(thread: t))
    }

    // Batched (multi-select) — ONE selector matching every thread, so the whole set is
    // tagged + relocated + reindexed in a single pass. Doing it per-thread fired N
    // separate reindexes (N full list reloads), which is what made multi-delete slow
    // and flickery.
    private func selector(threads: [ThreadSummary]) -> String {
        "(" + threads.map { "thread:\($0.threadID)" }.joined(separator: " or ") + ")"
    }
    func archive(_ threads: [ThreadSummary]) {
        guard !threads.isEmpty else { return }
        archiveWithMove(selector: selector(threads: threads))
    }
    func trash(_ threads: [ThreadSummary]) {
        guard !threads.isEmpty else { return }
        trashWithMove(selector: selector(threads: threads))
    }
    func move(_ threads: [ThreadSummary], to folder: MailFolder) {
        guard !threads.isEmpty else { return }
        moveToFolder(selector: selector(threads: threads), to: folder)
    }
    func markSpam(_ threads: [ThreadSummary]) {
        guard !threads.isEmpty else { return }
        let inbox = inboxFolderClause()
        let base = selector(threads: threads)
        applySpamLabel(selector: inbox.isEmpty ? base : "\(base) and (\(inbox))", spam: true)
    }
    func markNotSpam(_ threads: [ThreadSummary]) {
        guard !threads.isEmpty else { return }
        applySpamLabel(selector: "\(selector(threads: threads)) and \(notSpamClause())", spam: false)
    }
    /// The clause selecting a thread's rescue-relevant copies for Not Spam:
    /// tagged spam, in an inbox folder (an assistant Flag? being dismissed), or
    /// in a junk-ROLE folder. The junk-folder arm is what makes rescue work on
    /// SERVER-filed spam (Gmail's own filter): those copies carry no local
    /// tag:spam and aren't in an inbox folder, so the old
    /// "(inbox) or tag:spam" selector matched nothing — "Not Spam" from the
    /// Spam folder view silently did nothing for them.
    private func notSpamClause() -> String {
        Self.notSpamClause(inboxClause: inboxFolderClause(), junkPaths: junkFolderPaths())
    }
    /// Pure core (tests pin it) — see the doc comment above.
    nonisolated static func notSpamClause(inboxClause: String, junkPaths: [String]) -> String {
        var clauses = ["tag:spam"]
        if !inboxClause.isEmpty { clauses.append("(\(inboxClause))") }
        clauses += junkPaths.map { "folder:\"\($0)\"" }
        return "(\(clauses.joined(separator: " or ")))"
    }
    /// Batched read/unread for a multi-selection — ONE notmuch pass over a single
    /// selector. Per-thread toggling fired N concurrent `notmuch tag` writes that
    /// collided on notmuch's single-writer lock and silently failed, which is why
    /// marking a large selection read appeared to do nothing.
    func setUnread(_ on: Bool, threads: [ThreadSummary]) {
        guard !threads.isEmpty else { return }
        if on { threads.forEach { optimisticallyRead.remove($0.id) } }   // explicit unread beats an optimistic read
        else  { optimisticallyRead.formUnion(threads.map(\.id)) }        // clear the dots immediately
        applyTags(add: on ? ["unread"] : [], remove: on ? [] : ["unread"], to: selector(threads: threads))
    }

    // Message-level (reader, single-message focus). `source` defaults to the
    // user; the workflow engine passes `.workflow` so events attribute (undo
    // grouping, loop safety) without a second mutation path.
    func archive(messageID id: String, source: MailEventSource = .user) {
        archiveWithMove(selector: selector(message: id), source: source)
    }
    func trash(messageID id: String, source: MailEventSource = .user) {
        trashWithMove(selector: selector(message: id), source: source)
    }
    /// Un-delete a trashed message back to the Inbox. Scoped to the trash-side
    /// copies: locally soft-deleted (`tag:deleted` — named, which also lifts
    /// notmuch's exclusion so the capture resolves files at all) OR physically
    /// in a trash-role folder (externally trashed by another client, which
    /// leaves no local tag).
    func restore(messageID id: String, source: MailEventSource = .user) {
        restoreWithMove(selector: "(\(selector(message: id))) and \(trashSideClause())", source: source)
    }
    /// Thread-level restore (list rows in a Trash view).
    func restore(_ threads: [ThreadSummary]) {
        guard !threads.isEmpty else { return }
        restoreWithMove(selector: "(\(selector(threads: threads))) and \(trashSideClause())")
    }
    /// The clause selecting a message's trash-side copies — see `restore`.
    private func trashSideClause() -> String {
        Self.trashSideClause(trashPaths: trashFolderPaths())
    }
    /// Pure core (tests pin it) — `tag:deleted` plus the trash-role folder arms.
    nonisolated static func trashSideClause(trashPaths: [String]) -> String {
        let arms = ["tag:deleted"] + trashPaths.map { "folder:\"\($0)\"" }
        return "(" + arms.joined(separator: " or ") + ")"
    }
    func move(messageID id: String, to folder: MailFolder, source: MailEventSource = .user) {
        moveToFolder(selector: selector(message: id), to: folder, source: source)
    }
    /// Raw notmuch tag edit on one message — the workflow `tag` action
    /// (power users; feeds nests/queries). Same path as flag/read: tag-only,
    /// not undoable, mbsync propagates flags on the normal cadence.
    func setWorkflowTags(add: [String], remove: [String], messageID id: String) {
        applyTags(add: add, remove: remove, to: selector(message: id))
    }

    // Whole-thread (reader conversation view) — `thread:{id:X}` = the thread
    // containing message X, so the verb hits every message in the conversation.
    func archiveThread(messageID id: String) { archiveWithMove(selector: "thread:{\(NotmuchClient.idTerm(id))}") }
    func trashThread(messageID id: String)   { trashWithMove(selector: "thread:{\(NotmuchClient.idTerm(id))}") }
    func moveThread(messageID id: String, to folder: MailFolder) { moveToFolder(selector: "thread:{\(NotmuchClient.idTerm(id))}", to: folder) }

    // MARK: - Snooze & reminders (UserNotifications)

    /// Persisted snoozes/reminders + their scheduled system banners.
    let reminders = ReminderStore()
    /// Per-nest new-mail notifications (SavedSearch.notify).
    let nestNotifier = NestNotifier()
    /// Workflows engine state: durable per-workflow seen-watermark + firing
    /// receipts. The engine itself is an AppState extension (WorkflowEngine.swift),
    /// evaluated once per index tick from `indexNewMail`.
    let workflowState = WorkflowStateStore()
    let workflowActivity = WorkflowActivityLog()
    /// Engine overlap guard — one evaluation pass at a time.
    var workflowRunInFlight = false
    /// A workflow tick arrived while a pass was running — re-run when it ends.
    var workflowRerunRequested = false
    /// Test seam for the workflow `llm` action: substitute a fake model
    /// client (WorkflowEngineLLM.swift builds the real `LLMClient` otherwise).
    var workflowLLMChatOverride: ((_ model: String) -> LLMChatting)?
    /// Budget-exhaustion DebugLog throttle: workflow id → the local day
    /// already logged (exhaustion is silent in UI; the log notes it once/day).
    var workflowLLMExhaustionLogged: [UUID: String] = [:]
    /// The `scheduled` trigger's wake source (WorkflowScheduler.swift): one
    /// shot armed for the earliest next fire across enabled scheduled
    /// workflows; each tick re-arms.
    var workflowScheduleTimer: Timer?
    /// Set once by `startWorkflowScheduler()` — never in tests/`--smoke`, so
    /// the save-path reschedules can't arm a live timer under the test host.
    var workflowSchedulerActive = false
    /// Snoozed-conversation count — drives the conditional sidebar row.
    // snoozedCount moved to UnreadCounter (cut #9); sidebar observes it there.
    /// Pending "Remind Me" count — drives the conditional Reminders sidebar row.
    /// Mirrored from ReminderStore (its own ObservableObject) at launch and on
    /// every store change so AppState observers see it.
    @Published var reminderCount = 0
    /// A pending "Custom…" date+time pick (sheet presented at the window root).
    @Published var customSnoozeRequest: CustomSnoozeRequest?

    /// Snooze: the conversation leaves every view (`+snoozed -inbox`, and the
    /// standard query exclusions hide the tag) until `date`, when the wake
    /// restores it unread and the scheduled banner announces it. Purely local —
    /// nothing moves on the server, so other clients are untouched.
    /// Snooze & reminder machinery (decomposition cut #7): wake scheduling,
    /// the due sweep, cancellation, and the verb cores live on the engine.
    private(set) lazy var reminderEngine = ReminderEngine(
        notmuch: notmuch, store: reminders,
        hooks: .init(
            bumpInboxVersion: { [weak self] in self?.inboxVersion += 1 },
            refreshUnreadCounts: { [weak self] in self?.refreshUnreadCounts() },
            reminderFired: { [weak self] in await self?.runReminderFiredWorkflows(for: $0) },
            offerAlertStyleTip: { [weak self] in self?.maybeOfferAlertStyleTip() }))

    func snooze(_ threads: [ThreadSummary], until date: Date) { reminderEngine.snooze(threads, until: date) }
    func snoozeThread(messageID id: String, until date: Date, subject: String, sender: String) {
        reminderEngine.snoozeThread(messageID: id, until: date, subject: subject, sender: sender)
    }
    func remind(_ threads: [ThreadSummary], at date: Date) { reminderEngine.remind(threads, at: date) }
    func remindThread(messageID id: String, at date: Date, subject: String, sender: String) {
        reminderEngine.remindThread(messageID: id, at: date, subject: subject, sender: sender)
    }
    func processDueReminders() { reminderEngine.processDueReminders() }
    func scheduleWake(for reminder: MailReminder) { reminderEngine.scheduleWake(for: reminder) }
    func cancelReminder(_ reminder: MailReminder) { reminderEngine.cancelReminder(reminder) }

    /// Menu-bar Message ▸ Snooze/Remind: resolve the selected thread's summary
    /// (authors/subject for the reminder record) and apply — the same
    /// selection-resolution idea as replyToSelection.
    func snoozeSelection(until date: Date) {
        guard let id = selectedMessageID else { return }
        Task {
            guard let t = try? await notmuch.search(.freeText(NotmuchClient.idTerm(id)), limit: 1, includeSnoozed: true).first
            else { return }
            snooze([t], until: date)
        }
    }

    func remindSelection(at date: Date) {
        guard let id = selectedMessageID else { return }
        Task {
            guard let t = try? await notmuch.search(.freeText(NotmuchClient.idTerm(id)), limit: 1, includeSnoozed: true).first
            else { return }
            remind([t], at: date)
        }
    }

    /// One-time, right after the user's FIRST reminder (the moment they care):
    /// macOS Banners-style notifications auto-dismiss in seconds and apps can't
    /// change that — offer the System Settings pane where Alerts-style (stays
    /// until dismissed) lives. Never repeats, never shows if already Alerts.
    @Published var showAlertStyleTip = false
    func maybeOfferAlertStyleTip() {
        let key = "offeredAlertStyleTip"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        Task { @MainActor in
            if await ReminderStore.alertStyleIsBanner() { showAlertStyleTip = true }
        }
    }

    /// System Settings ▸ Notifications (the app can only take the user there).
    nonisolated static func openNotificationSettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!
        NSWorkspace.shared.open(url)
    }

    // MARK: - Spam filtering & inbox hygiene
    //
    // Run after every reindex (see indexNewMail). The first two passes are always
    // on — they're correctness, not filtering:
    //   1. Inbox hygiene — `notmuch new` tags EVERY synced file `inbox`, so without
    //      this, Sent/Trash/Spam-folder mail pollutes the inbox. Here `inbox` is
    //      pinned to mean "physically in an INBOX folder".
    //   2. Server-spam mirror — mail the server filed into a Spam/Junk folder is
    //      tagged `spam` and dropped from the inbox, honoring that decision.
    //   3. bogofilter (opt-in) — classify genuinely NEW inbox arrivals and tag spam.

    /// Rebuild the classifier stack (forwarded — the pipeline owns it).
    private func rebuildSpamFilter() { spamPipeline.rebuildFilter() }

    /// Manually add a trusted sender (from Settings) and refresh the live pipeline
    /// so the change applies to mail classified from now on.
    func trustSender(_ address: String) { senderRules.trust(address); rebuildSpamFilter() }

    /// Manually rule a sender spam (from Settings): their mail files to Spam
    /// before any classifier — including the model — is consulted.
    func ruleSenderSpam(_ address: String) { senderRules.markSpam(address); rebuildSpamFilter() }

    /// Remove a sender ruling (from Settings) and refresh the pipeline.
    func removeSenderRule(_ address: String) { senderRules.removeRule(address); rebuildSpamFilter() }

    /// Legacy name — the "trusted senders" era spelling, kept for callers/tests.
    func untrustSender(_ address: String) { removeSenderRule(address) }

    // MARK: - Scene window openers (injected by RootView)
    //
    // The reader tree is hosted inside an AppKit NSScrollView (the horizontal
    // reader scroller in VireoApp.detailPane), where `@Environment(\.openWindow)`
    // is DISCONNECTED from the scene and silently no-ops. RootView captures the
    // real scene action and injects these; reader code calls them instead.
    var openMessageWindow: ((MessageWindowRequest) -> Void)?
    var openRawSourceWindow: ((RawSourceRequest) -> Void)?
    var openComposeWindow: ((UUID) -> Void)?

    /// Bump to ask the message list to scroll to + open the current selection.
    @Published var revealTick = 0

    /// Bump to ask the message list to advance the selection to the message AFTER the
    /// given thread — used when triage (delete / spam / archive / move) happens from the
    /// reader, which doesn't know the list order. Keeps triage flowing to the next
    /// message (in both the list and the reader) instead of dumping you on empty.
    @Published var advanceTick = 0
    private(set) var advancePastThreadID: String?
    func advanceSelection(pastThreadID id: String) { advancePastThreadID = id; advanceTick += 1 }
    /// Open a message from the Assistant view: select it (the reader loads it) and
    /// scroll the list to it. Pass `in:` to first switch the sidebar to the mailbox
    /// that holds the message (e.g. "spam" for one that's already been moved), so it
    /// actually appears in the list to be highlighted — just like inbox reveals.
    func revealMessage(_ id: String, in selection: String? = nil) {
        if let selection, sidebarSelection != selection { sidebarSelection = selection }
        selectThread(id)   // clears any sub-message focus + selects the thread
        revealTick += 1
    }

    // The Assistant-panel actions are just spam decisions from a different trigger —
    // they call the SAME operations as the message list, so the mail-event listeners
    // (training, log reconcile, llm-* tags, corrections) run uniformly. They no longer
    // poke the activity log directly.

    /// Approve a flag (agree it's spam) → file it as spam for real.
    func approveFlagged(_ entry: LLMActivity) {
        guard let mid = entry.messageID else { return }
        markSpam(messageID: mid)
    }

    /// Reject a flag (it isn't spam) → not-spam it, carrying the user's reason as
    /// guidance to the model.
    func rejectFlagged(_ entry: LLMActivity, reason: String) {
        guard let mid = entry.messageID else { return }
        markNotSpam(messageID: mid, reason: reason)
    }

    /// Undo a move-to-spam: pull it back to the inbox (and teach the model it was wrong).
    func unmarkSpam(_ entry: LLMActivity) {
        guard let mid = entry.messageID else { return }
        markNotSpam(messageID: mid)
    }

    /// Disagree with a "looks fine" verdict → it IS spam: file it and teach the model.
    func flagAsSpam(_ entry: LLMActivity, reason: String) {
        guard let mid = entry.messageID else { return }
        markSpam(messageID: mid, reason: reason)
    }

    // Role-derived folder paths — forwarded to the store.
    private func draftsFolderPaths() -> [String] { folderStore.draftsFolderPaths() }
    private func sentFolderPaths() -> [String] { folderStore.sentFolderPaths() }
    private func trashFolderPaths() -> [String] { folderStore.trashFolderPaths() }
    private func junkFolderPaths() -> [String] { folderStore.junkFolderPaths() }
    private func inboxFolderClause() -> String { folderStore.inboxFolderClause() }
    func sentFolderClause() -> String { folderStore.sentFolderClause() }

    // Post-index pass + is:human screen (forwarded — the pipeline owns them).
    private func retagAfterIndex() async { await spamPipeline.retagAfterIndex() }
    private func screenSenders() async { await spamPipeline.screenSenders() }
    func setSenderOverride(_ verdict: SenderOverrideStore.Verdict?, for address: String) {
        spamPipeline.setSenderOverride(verdict, for: address)
    }

    /// A launch-stable digest of the correspondent set (Swift's hashValue is
    /// seeded per process — useless for cross-launch comparison).
    /// Gate for the whole-stranger re-screen: at most once per interval.
    /// Pure so tests can pin the window arithmetic.
    nonisolated static func shouldRescreenStrangers(last: Date?, now: Date = Date(),
                                                    interval: TimeInterval = 6 * 3600) -> Bool {
        guard let last else { return true }
        return now.timeIntervalSince(last) >= interval
    }

    nonisolated static func stableHash(of senders: Set<String>) -> String {
        var hash: UInt64 = 0xcbf29ce484222325   // FNV-1a
        for byte in senders.sorted().joined(separator: "\n").utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return String(hash, radix: 16)
    }

    /// An `(id:"a" or id:"b" …)` selector for a batch of bare message-ids (never-match
    /// for an empty batch). The single place batched id-set tag writes are built.
    static func idSelector(_ ids: [String]) -> String {
        guard !ids.isEmpty else { return "id:\"\"" }
        return "(" + ids.map { NotmuchClient.idTerm($0) }.joined(separator: " or ") + ")"
    }

    /// Mark message(s) as spam: tag locally + relocate to the server Spam folder, then
    /// publish the decision so every listener reacts (classifiers train, the assistant
    /// syncs). `source: .automatic` is for the app's own auto-filing (skips training).
    func markSpam(messageID id: String, reason: String? = nil, source: MailEventSource = .user) {
        applySpamLabel(selector: NotmuchClient.idTerm(id), spam: true, reason: reason, source: source)
    }
    /// Thread-level: only the received copies in an INBOX folder — never the user's
    /// own Sent copy of a thread they replied to.
    func markSpam(_ t: ThreadSummary) {
        let inbox = inboxFolderClause()
        let sel = inbox.isEmpty ? "thread:\(t.threadID)" : "thread:\(t.threadID) and (\(inbox))"
        applySpamLabel(selector: sel, spam: true)
    }
    /// Rescue from spam: untag, restore the INBOX, publish (classifiers train ham, etc.).
    func markNotSpam(messageID id: String, reason: String? = nil) {
        applySpamLabel(selector: NotmuchClient.idTerm(id), spam: false, reason: reason)
    }
    /// Thread-level not-spam: rescue any spam-tagged OR junk-folder copies AND clear an
    /// assistant flag on the inbox copy (so "Mark as not spam" works whether it's in
    /// Spam — Vireo-filed or server-filed — or just Flag?). See `notSpamClause`.
    func markNotSpam(_ t: ThreadSummary) {
        applySpamLabel(selector: "thread:\(t.threadID) and \(notSpamClause())", spam: false)
    }

    /// Map the mover's unresolved (folder, Message-ID) pairs back to the local
    /// file paths that produced them. Pure so tests can pin the matching.
    static func orphanPaths(pending: [(path: String, folder: String, messageID: String)],
                            unresolved: [(folder: String, messageID: String)]) -> [String] {
        let missing = Set(unresolved.map { "\($0.folder)\u{0}\($0.messageID)" })
        return pending.filter { missing.contains("\($0.folder)\u{0}\($0.messageID)") }.map(\.path)
    }

    // The four post-sync routing reconciles live on TriageEngine; forwarded
    // for the sync engine's afterSync hook and tests.
    func reconcileSpamRouting() async { await triage.reconcileSpamRouting() }
    func reconcileTrashRouting() async { await triage.reconcileTrashRouting() }
    func reconcileRestoreRouting() async { await triage.reconcileRestoreRouting() }
    func reconcileNotSpamRouting() async { await triage.reconcileNotSpamRouting() }

    /// Selector for rescued-but-stranded messages — the not-spam mirror of the
    /// `tag:spam and (inbox)` query above. A rescue tags `+spam-checked -spam`,
    /// and that pair SURVIVES every retag pass even when the move to INBOX never
    /// lands: hygiene (step 1) only strips `inbox`, and the server mirror
    /// (step 2) skips anything `spam-checked`. So "in a junk folder, checked,
    /// not spam" can only mean a rescue whose move is still owed to the server.
    /// (`deleted` needs no exclusion: files() honors notmuch's exclude_tags.)
    static func strandedRescueSelector(junkPaths: [String]) -> String? {
        guard !junkPaths.isEmpty else { return nil }
        let clause = junkPaths.map { "folder:\"\($0)\"" }.joined(separator: " or ")
        return "(\(clause)) and tag:spam-checked and not tag:spam"
    }

    /// Of a message's files, only those physically inside one of the junk
    /// folders — a duplicate copy in INBOX / All Mail / Archive is already
    /// where it belongs and must not be dragged into INBOX by a reconcile.
    static func junkFolderFiles(_ files: [String], junkPaths: [String]) -> [String] {
        let junk = Set(junkPaths)
        return files.filter { path in
            guard let (acct, folder) = folderLocation(path) else { return false }
            return junk.contains("\(acct)/\(folder)")
        }
    }

    /// Selector for spam filings VIREO still owes the server: tagged `spam` with
    /// the `spam-routing` marker (set by every local filing, cleared once a
    /// junk-folder copy is observed) and a file still in an INBOX folder. Only
    /// these may be re-routed — a spam-tagged INBOX file WITHOUT the marker is
    /// the opposite situation (see `externalRescueSelector`). Naming `tag:spam`
    /// lifts notmuch's default exclusion.
    static func strandedSpamSelector(inboxClause: String) -> String? {
        guard !inboxClause.isEmpty else { return nil }
        return "tag:spam and tag:spam-routing and (\(inboxClause))"
    }

    /// Selector for external rescues: a spam-tagged message whose file is back in
    /// an INBOX folder with NO pending Vireo move can only have been put there by
    /// the server — someone clicked "Not spam" in another client. The reconcile
    /// honors it (clears `spam`) instead of re-filing; re-filing is the move-it-back
    /// war where every sync re-spams a Gmail rescue forever (2026-07-14 field find).
    static func externalRescueSelector(inboxClause: String) -> String? {
        guard !inboxClause.isEmpty else { return nil }
        return "tag:spam and not tag:spam-routing and (\(inboxClause))"
    }

    /// Selector for user deletes the server never heard about: tagged `deleted`
    /// but the file still sits in an INBOX folder (the trash move failed or the
    /// pre-queue app died first). Naming `tag:deleted` lifts notmuch's default
    /// exclusion, same rule as the spam direction.
    static func strandedTrashSelector(inboxClause: String) -> String? {
        guard !inboxClause.isEmpty else { return nil }
        return "tag:deleted and (\(inboxClause))"
    }

    /// Selector for undone-trash restores the server still owes: the undo tagged
    /// `restore-pending`, hygiene clears it once the file leaves Trash — so
    /// "in a trash folder AND restore-pending" is precisely an unlanded restore.
    /// (Externally-trashed mail never carries the tag, so it is never touched.)
    static func strandedRestoreSelector(trashPaths: [String]) -> String? {
        guard !trashPaths.isEmpty else { return nil }
        let clause = trashPaths.map { "folder:\"\($0)\"" }.joined(separator: " or ")
        return "(\(clause)) and tag:restore-pending"
    }

    func retrainSpamFilter() { spamPipeline.retrain() }

    // MARK: - Undo
    //
    // The undo log records every USER-initiated reversible op (trash / archive / move /
    // mark spam / mark not-spam) as it's published on `mailEvents`, capturing the inverse:
    // the source folders (from the pre-move maildir paths) and where the op sent the mail.
    // `undo()` replays that inverse — a local notmuch re-tag plus a server move-back
    // (IMAPClient.move, resolving the live UID by Message-ID) — directly through the
    // primitives, so the undo itself never publishes a recordable event (no "redo" cruft).

    /// The triage machinery (decomposition cut #3): verb cores, the op queue,
    /// routing + the post-sync reconciles, and the undo inverses. The undo
    /// STACK stays here (observed UI state — Edit menu + list toast); the
    /// engine records via the pushUndo hook and AppState's undo() hands ops
    /// back to applyInverse.
    private(set) lazy var triage = TriageEngine(
        notmuch: notmuch, llmActivity: llmActivity, senderRules: senderRules,
        folders: folderStore, mailEvents: mailEvents,
        hooks: .init(
            accounts: { [weak self] in self?.accounts ?? [] },
            mailServer: { [weak self] in self?.mailServer(for: $0) },
            smtpAuth: { [weak self] account, server in
                guard let self else { throw IMAPClient.IMAPError.connectionClosed }
                return try await self.smtpAuth(for: account, server: server)
            },
            bumpInboxVersion: { [weak self] in self?.inboxVersion += 1 },
            refreshMail: { [weak self] in self?.refreshMail() },
            sync: { [weak self] in self?.syncMail() ?? Task {} },
            pendingSync: { [weak self] in self?.syncEngine.pendingSync },
            reindexAfterPurge: { [weak self] in
                guard let self else { return }
                _ = try? await self.sync.reindex()
                await self.notmuch.clearThreadCache()
                self.inboxVersion += 1
            },
            rebuildSpamFilter: { [weak self] in self?.rebuildSpamFilter() },
            pushUndo: { [weak self] in self?.pushUndo($0) }))

    /// The op queue, owned by the triage engine (forwarded — the E2E harness
    /// quiesces it, and diagnostics read its pending count).
    var mailOps: MailOpQueue { triage.mailOps }

    // Verb cores forwarded to the engine (the wrappers below keep their shape).
    private func trashWithMove(selector: String, source: MailEventSource = .user) {
        triage.trashWithMove(selector: selector, source: source)
    }
    private func restoreWithMove(selector: String, source: MailEventSource = .user) {
        triage.restoreWithMove(selector: selector, source: source)
    }
    private func archiveWithMove(selector: String, source: MailEventSource = .user) {
        triage.archiveWithMove(selector: selector, source: source)
    }
    private func moveToFolder(selector: String, to folder: MailFolder,
                              source: MailEventSource = .user) {
        triage.moveToFolder(selector: selector, to: folder, source: source)
    }
    private func applySpamLabel(selector: String, spam: Bool, reason: String? = nil,
                                source: MailEventSource = .user) {
        triage.applySpamLabel(selector: selector, spam: spam, reason: reason, source: source)
    }

    /// Push an op onto the (capped) stack and surface it as the list toast.
    /// Grouped (workflow) ops MERGE into their group's existing entry of the
    /// same kind — a 50-message firing is one stack slot, not 50 (the cap
    /// would otherwise silently truncate the batch) — and never toast: the
    /// user isn't mid-gesture; the activity log is their receipt.
    private func pushUndo(_ op: UndoableOperation) {
        guard !op.messageIDs.isEmpty else { return }
        if let gid = op.groupID {
            if let i = undoStack.lastIndex(where: { $0.groupID == gid && $0.kind == op.kind }) {
                undoStack[i].merge(op)
                return
            }
            undoStack.append(op)
            if undoStack.count > undoStackLimit { undoStack.removeFirst(undoStack.count - undoStackLimit) }
            return
        }
        undoStack.append(op)
        if undoStack.count > undoStackLimit { undoStack.removeFirst(undoStack.count - undoStackLimit) }
        undoToast = op
    }

    /// Reverse the most recent reversible op (⌘Z / the list toast's Undo). LIFO.
    /// A held send outranks mailbox ops — ⌘Z right after clicking Send means
    /// "stop that email", not "un-archive something from earlier".
    /// A grouped entry pulls its whole group (a workflow firing that produced
    /// ops of different kinds still reverses as one gesture).
    func undo() {
        if let pending = pendingSends.last(where: { $0.canUndo }) {
            undoSend(pending)
            return
        }
        guard let op = undoStack.popLast() else { return }
        var ops = [op]
        if let gid = op.groupID {
            while let i = undoStack.lastIndex(where: { $0.groupID == gid }) {
                ops.append(undoStack.remove(at: i))
            }
        }
        undoToast = nil
        Task { for o in ops { await self.triage.applyInverse(o) } }
    }

    func setFlag(_ on: Bool, messageID id: String) {
        optimisticFlagState[id] = on   // menus read the effective state before notmuch commits
        applyTags(add: on ? ["flagged"] : [], remove: on ? [] : ["flagged"], to: selector(message: id))
    }

    // MARK: - Live message-action state (the oracle's inputs)

    /// Flag writes are async — this overlay is what a menu opening mid-write
    /// sees. Keyed by message id; pruned on reload like `optimisticallyRead`.
    @Published var optimisticFlagState: [String: Bool] = [:]

    /// The message's CURRENT read state: loaded tags corrected by the
    /// optimistic layer (opening a message marks it read at view time; the
    /// loaded `ParsedMessage` snapshot never learns — the reader body menu
    /// offered "Mark as Read" on the very message being read).
    func effectiveIsUnread(_ m: ParsedMessage) -> Bool {
        if optimisticallyRead.contains(m.id) { return false }
        return m.isUnread
    }
    func effectiveIsFlagged(_ m: ParsedMessage) -> Bool {
        optimisticFlagState[m.id] ?? m.isFlagged
    }

    /// THE way to build a menu/toolbar's decisions for one message: resolves
    /// the live inputs (optimistic overlays, spam/snoozed context) and hands
    /// back the pure oracle. Call it when the menu OPENS, not when the row
    /// rendered — a frozen snapshot is how the stale labels happened.
    func messageActions(for m: ParsedMessage,
                        scope: MessageActions.Scope = .message) -> MessageActions {
        MessageActions(isUnread: effectiveIsUnread(m),
                       isFlagged: effectiveIsFlagged(m),
                       isDraft: m.isDraft,
                       inSpamContext: isSpamContext(sidebarSelection),
                       inSnoozedContext: sidebarSelection == "snoozed",
                       // Message state OR view context: a Trash-folder view shows
                       // externally-trashed mail with no local `deleted` tag.
                       isTrashed: m.isTrashed || isTrashContext(sidebarSelection),
                       scope: scope)
    }

    /// Thread-row variant (list surfaces). The row's `ThreadSummary` already
    /// carries the optimistic-read overlay when rebuilt on right-click; the
    /// overlay is applied again here so a caller with a stale summary still
    /// gets the live answer.
    func messageActions(for t: ThreadSummary, count: Int = 1) -> MessageActions {
        MessageActions(isUnread: optimisticallyRead.contains(t.id) ? false : t.isUnread,
                       isFlagged: t.isFlagged,
                       isDraft: t.isDraftOnly,
                       inSpamContext: isSpamContext(sidebarSelection),
                       inSnoozedContext: sidebarSelection == "snoozed",
                       isTrashed: t.tags.contains("deleted") || isTrashContext(sidebarSelection),
                       scope: .thread,
                       count: count)
    }
    func setUnread(_ on: Bool, messageID id: String) {
        if on { optimisticallyRead.remove(id) }   // explicit "mark unread" wins over an optimistic read
        applyTags(add: on ? ["unread"] : [], remove: on ? [] : ["unread"], to: selector(message: id))
    }

    /// Mark the opened message's whole thread read (called when the reader opens it).
    /// Fire-and-forget for the LIST (the reader already cleared the dot via
    /// `optimisticallyRead`, so no re-query), but the unread BADGES must be recounted
    /// here: quiet sync passes skip the whole refresh cascade, so "the next sync will
    /// reconcile" no longer holds — reading the last unread message left its sidebar
    /// pill stuck at 1 until some other action bumped `inboxVersion`.
    func markThreadRead(messageID id: String) {
        Task {
            try? await notmuch.markThreadRead(messageID: id)
            refreshUnreadCounts()
        }
    }

    /// Warm the reader cache for the top of a freshly-loaded list so the first
    /// clicks are instant. Runs in the background at low priority with a few
    /// loads in flight at once (each is a separate `notmuch` process), so the
    /// visible top warms in a couple seconds rather than serially.
    func prefetchThreads(_ summaries: [ThreadSummary], limit: Int = 20) {
        // Skip while syncing: the reader cache is cleared on every index pass, so
        // warming it mid-sync is wasted work competing with mbsync. The post-sync
        // reload warms it once things settle.
        guard syncEngine.status != .syncing else { return }
        let ids = summaries.prefix(limit).map(\.topMessageID)
        guard !ids.isEmpty else { return }
        let maxInFlight = 4
        let client = notmuch
        // DETACHED so the group coordination runs off the main actor — a
        // main-inherited Task would interleave its continuations with the UI and
        // delay the reader's own cache-hit resume (the work itself is already on
        // the notmuch actor; it's the coordination that must stay off main).
        Task.detached(priority: .utility) {
            await withTaskGroup(of: Void.self) { group in
                var next = ids.makeIterator()
                for _ in 0..<maxInFlight {
                    if let id = next.next() { group.addTask { await client.prefetchThread(messageID: id) } }
                }
                while await group.next() != nil {
                    if let id = next.next() { group.addTask { await client.prefetchThread(messageID: id) } }
                }
            }
        }
    }

    // MARK: - Attachments

    /// Fetch an attachment's bytes and open it in the default app (quick view).
    func openAttachment(_ att: Attachment, of messageID: String) {
        Task {
            guard let data = try? await notmuch.attachmentData(messageID: messageID, partID: att.partID) else { return }
            AttachmentOpener.open(data: data, filename: att.filename)
        }
    }

    /// Fetch an attachment's bytes and open it with a user-chosen app.
    func openAttachmentWith(_ att: Attachment, of messageID: String) {
        Task {
            guard let data = try? await notmuch.attachmentData(messageID: messageID, partID: att.partID) else { return }
            AttachmentOpener.openWith(data: data, filename: att.filename)
        }
    }

    /// Drag-out payload for an attachment chip — the destination (Finder,
    /// another app) redeems the file promise on drop, fetching the bytes then.
    func attachmentDragItem(_ att: Attachment, of messageID: String) -> AttachmentDragItem {
        AttachmentDragItem(filename: att.filename, mimeType: att.mimeType) { [notmuch] in
            try await notmuch.attachmentData(messageID: messageID, partID: att.partID)
        }
    }

    /// Save an attachment via a save panel (the user picks the destination).
    func saveAttachment(_ att: Attachment, of messageID: String) {
        Task {
            guard let data = try? await notmuch.attachmentData(messageID: messageID, partID: att.partID) else { return }
            let panel = NSSavePanel()
            panel.nameFieldStringValue = att.filename
            guard panel.runModal() == .OK, let url = panel.url else { return }
            try? data.write(to: url)
        }
    }

    /// Save a message as a raw .eml — a byte-for-byte copy of its primary
    /// maildir file, via a save panel. Overload for callers holding the parsed
    /// message (the conversation blocks), whose `filenames` skip the lookup.
    func exportMessage(_ m: ParsedMessage) {
        exportMessage(messageID: m.id, subject: m.subject, knownFiles: m.filenames)
    }

    /// Save a message as .eml by id (the list rows only carry a thread summary,
    /// so the maildir paths resolve through notmuch here).
    func exportMessage(messageID: String, subject: String, knownFiles: [String] = []) {
        Task {
            // Captured paths go stale: maildir flag changes RENAME files (reading a
            // message turns `…:2,` into `…:2,S`), so a ParsedMessage's filenames can
            // be dead by the time the user exports. Filter by existence, then always
            // fall back to a fresh notmuch lookup before giving up.
            var paths = knownFiles.filter { FileManager.default.fileExists(atPath: $0) }
            if paths.isEmpty {
                paths = (try? await notmuch.files(matching: NotmuchClient.idTerm(messageID))) ?? []
            }
            guard let source = paths.first(where: { FileManager.default.fileExists(atPath: $0) }) else {
                DebugLog.log("export .eml: no maildir file for id=\(messageID)")
                let alert = NSAlert()
                alert.messageText = "Couldn't export this message"
                alert.informativeText = "Its file wasn't found in the local mail store. Try again after the next sync."
                alert.alertStyle = .warning
                alert.runModal()
                return
            }
            let panel = NSSavePanel()
            panel.nameFieldStringValue = Self.emlFilename(for: subject)
            if let eml = UTType(filenameExtension: "eml") { panel.allowedContentTypes = [eml] }
            guard panel.runModal() == .OK, let url = panel.url else { return }
            do { try Data(contentsOf: URL(fileURLWithPath: source)).write(to: url) }
            catch { DebugLog.log("export .eml failed: \(error.localizedDescription)") }
        }
    }

    /// Export the current selection (File ▸ Save As…): the sub-message singled
    /// out in the reader when there is one, else the newest message of the
    /// selected thread — the message the reader is showing.
    func exportSelectedMessage() {
        guard let id = selectedMessageID else { return }
        Task {
            guard let thread = try? await notmuch.showThread(messageID: id),
                  !thread.isEmpty else { return }
            let target = focusedMessageID.flatMap { fid in thread.first { $0.id == fid } }
                ?? thread.last
            if let target { exportMessage(target) }
        }
    }

    /// The default save-panel name for an exported message: the subject with
    /// filesystem-hostile characters flattened, "Message" when it's empty.
    nonisolated static func emlFilename(for subject: String) -> String {
        let flattened = subject.map { c -> Character in
            (c == "/" || c == ":" || c == "\\" || c.isNewline) ? "-" : c
        }
        let name = String(flattened).trimmingCharacters(in: .whitespacesAndNewlines)
        return (name.isEmpty ? "Message" : name) + ".eml"
    }

    /// The message's maildir file, verbatim — backs "View Raw Source" (message-list
    /// and reader context menus). `unexcludedSelector` names notmuch's exclude tags so
    /// this works on spam and trashed mail too, not just what's currently visible. Like
    /// `exportMessage`, a message can have more than one indexed file (a flag-rename
    /// left a stale path); take the first that still exists on disk. nil when nothing
    /// resolves (not yet synced, or the file was removed).
    func rawSource(forMessageID id: String) async -> RawMessageSource.Content? {
        let paths = (try? await notmuch.files(matching: NotmuchClient.unexcludedSelector(forMessageID: id))) ?? []
        guard let path = paths.first(where: { FileManager.default.fileExists(atPath: $0) }) else { return nil }
        return RawMessageSource.load(path: path)
    }

    // MARK: - Compose

    /// Settings ▸ Appearance ▸ Messaging: where a brand-NEW message starts —
    /// the slide-over compose panel (default) or its own window. Replies and
    /// forwards always use the panel: they compose over the conversation they
    /// answer.
    static let composeNewInWindowKey = "pmComposeNewInWindow"

    /// Present a fresh draft where the user asked new messages to start. The
    /// window path parks the draft in `windowedDrafts` (same home as a
    /// popped-out composer) and opens the compose window scene; it falls back
    /// to the panel if the scene closure isn't wired yet (pre-RootView).
    private func startNewDraft(_ d: ComposeDraft) {
        if UserDefaults.standard.bool(forKey: Self.composeNewInWindowKey),
           let openComposeWindow {
            windowedDrafts[d.id] = d
            openComposeWindow(d.id)
        } else {
            stashCurrent()
            composeDraft = d
        }
    }

    func newDraft() {
        let account = sendingAccount
        let draft = ComposeDraft(body: DraftBody.newMessage(signature: signatureBody(for: account)),
                                 fromAddress: account?.address)
        draft.markBodyAsPrefill()
        startNewDraft(draft)
    }

    /// Start a new message addressed to one person (contact-card action).
    func composeNew(to recipient: EmailAddress) {
        let account = sendingAccount
        let draft = ComposeDraft(to: [recipient],
                                 body: DraftBody.newMessage(signature: signatureBody(for: account)),
                                 fromAddress: account?.address)
        draft.markBodyAsPrefill()
        startNewDraft(draft)
    }

    /// System `mailto:` open (Vireo as the default email client) → a pre-filled
    /// compose. Ignored with no account (composing without a sender is undefined)
    /// or mid-onboarding — a first-run user clicking a mail link elsewhere
    /// shouldn't have a compose slab shoved over the wizard.
    func openMailto(_ url: URL) {
        guard let mailto = MailtoURL(url), !accounts.isEmpty, !showOnboarding else { return }
        let account = sendingAccount
        // DraftBody applies the editor's own body attributes to the prefill (a
        // bare NSAttributedString renders default-BLACK ink, unreadable in dark
        // mode) and appends the account's signature below it.
        let body = DraftBody.newMessage(signature: signatureBody(for: account), prefill: mailto.body)
        let draft = ComposeDraft(
            to: mailto.to.map { EmailAddress(name: nil, address: $0) },
            cc: mailto.cc.map { EmailAddress(name: nil, address: $0) },
            bcc: mailto.bcc.map { EmailAddress(name: nil, address: $0) },
            subject: mailto.subject,
            body: body,
            fromAddress: account?.address)
        // The mailto's own body text is caller content, not furniture — the
        // blank-send baseline is what the assembly ADDS around it.
        draft.prefillFurniturePlain = DraftBody.newMessage(signature: signatureBody(for: account)).string
        startNewDraft(draft)
    }

    /// Reply to the current selection from anywhere (⌘R / ⇧⌘R): the sub-message
    /// singled out in the reader when there is one, else the newest inbound
    /// message of the selected thread — the same target the reader's Reply
    /// button resolves. No-op while the composer is already open.
    func replyToSelection(all: Bool) {
        guard composeDraft == nil, let id = selectedMessageID else { return }
        Task {
            guard let thread = try? await notmuch.showThread(messageID: id),
                  !thread.isEmpty else { return }
            let target = focusedMessageID.flatMap { fid in thread.first { $0.id == fid } }
                ?? replyTarget(in: thread)
            if let target { reply(to: target, all: all) }
        }
    }

    // MARK: - Subscriptions / unsubscribe

    /// Remember a list the user is on, when a message advertises List-Unsubscribe.
    /// Called as mail is opened; repeats from the same sender collapse to one entry.
    /// No header? Scavenge the body for an unsubscribe link (footer links are
    /// common on senders that skip the header) — browser hand-off only.
    func noteSubscription(_ m: ParsedMessage) {
        var info = m.unsubscribe
        if info == nil, m.isHTML, let link = UnsubscribeLinkScanner.scan(html: m.body) {
            info = UnsubscribeInfo(httpURL: link, fromBody: true)
        }
        guard let info else { return }
        let key = m.from.address.lowercased()
        guard !key.isEmpty else { return }
        subscriptions.record(Subscription(id: key, senderName: m.from.name ?? m.from.address,
                                          senderEmail: m.from.address, info: info,
                                          lastSubject: m.subject, lastSeen: m.date))
    }

    /// A link the reader just handed to the browser. If it's the sender's known
    /// unsubscribe target, that click IS the unsubscribe hand-off — record it
    /// exactly like the Unsubscribe button's browser path. A merely
    /// unsubscribe-looking link still gets an attempt on the log, but doesn't
    /// flip the flag: "manage preferences" clicks aren't proof of intent.
    func noteUnsubscribeClick(_ url: URL, in message: ParsedMessage?) {
        guard let message else { return }
        let key = message.from.address.lowercased()
        guard let sub = subscriptions.items[key], !sub.unsubscribed else { return }
        let clicked = url.absoluteString
        let attempt = UnsubscribeAttempt(date: Date(), method: .browser, target: clicked)
        if let target = sub.info.httpURL, Self.sameUnsubscribeTarget(clicked, target) {
            DebugLog.info("unsubscribe: reader click on known target \(clicked) (\(key))")
            // A click is a hand-off, not a completion — the flag stays down until
            // something knowable confirms it (or the user says so via the row menu).
            subscriptions.recordAttempt(attempt, for: key, markUnsubscribed: false)
        } else if UnsubscribeLinkScanner.hrefMatches(clicked) {
            DebugLog.info("unsubscribe: reader click on unsubscribe-looking link \(clicked) (\(key))")
            subscriptions.recordAttempt(attempt, for: key, markUnsubscribed: false)
        }
    }

    /// Same endpoint, tolerant of query-string differences (per-message tokens).
    nonisolated static func sameUnsubscribeTarget(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        guard let ua = URL(string: a), let ub = URL(string: b),
              let ha = ua.host?.lowercased(), let hb = ub.host?.lowercased() else { return false }
        return ha == hb && ua.path == ub.path
    }

    /// A browser unsubscribe hand-off whose host the SYSTEM DNS blackholes
    /// (Pi-hole & friends) — the sheet at the window root offers alternatives
    /// instead of opening a browser tab that's doomed to a connection error.
    struct UnsubscribeBlockedRequest: Identifiable {
        let id = UUID()
        let info: UnsubscribeInfo
        let sender: EmailAddress
        let url: URL
        var host: String { url.host ?? "" }
    }
    @Published var unsubscribeBlockedRequest: UnsubscribeBlockedRequest?

    /// Unsubscribe from a list: prefer RFC 8058 one-click (a silent POST), else open
    /// the https page in the browser, else open a pre-filled unsubscribe email the
    /// user sends. Every attempt is recorded on the subscription — the drawer row
    /// shows the raw result — and one-click only marks unsubscribed on a 2xx, so a
    /// failed POST leaves the button in place to retry.
    func unsubscribe(_ info: UnsubscribeInfo, from sender: EmailAddress) {
        let key = sender.address.lowercased()
        if info.oneClick, let s = info.httpURL, let url = URL(string: s) {
            let dns = UnsubscribeDNS.current
            DebugLog.info("unsubscribe: one-click POST \(s) (\(key))\(dns.attemptNote.map { " \($0)" } ?? "")")
            Task { [weak self] in
                let attempt = await Self.performOneClick(url, dns: dns)
                let ok = attempt.succeeded == true
                if ok {
                    DebugLog.info("unsubscribe: \(key) HTTP \(attempt.httpStatus ?? 0) — marked unsubscribed")
                } else {
                    let why = attempt.httpStatus.map { "HTTP \($0)" } ?? (attempt.error ?? "no response")
                    DebugLog.warn("unsubscribe FAILED: \(key) — \(why); left subscribed for retry")
                }
                self?.subscriptions.recordAttempt(attempt, for: key, markUnsubscribed: ok)
            }
        } else if let s = info.httpURL, let url = URL(string: s) {
            // Preflight the hand-off: if the system DNS blackholes the host, a
            // browser tab dies with an inscrutable connection error — surface
            // the block and offer real alternatives instead (the DoH fetch /
            // browser-anyway / mailto sheet). Milliseconds when unblocked.
            Task { [weak self] in
                guard let self else { return }
                if let host = url.host, await UnsubscribePreflight.hostBlackholed(host) {
                    DebugLog.warn("unsubscribe: \(host) blackholed by system DNS — offering alternatives (\(key))")
                    var attempt = UnsubscribeAttempt(date: Date(), method: .browser, target: s)
                    attempt.error = "Blocked by the network's DNS filter"
                    attempt.succeeded = false
                    self.subscriptions.recordAttempt(attempt, for: key, markUnsubscribed: false)
                    self.unsubscribeBlockedRequest = UnsubscribeBlockedRequest(info: info, sender: sender, url: url)
                } else {
                    NSWorkspace.shared.open(url)   // open the page; the user confirms there
                    DebugLog.info("unsubscribe: opened \(s) in browser (\(key))")
                    // Hand-off only — "opened the page" is not "unsubscribed".
                    self.subscriptions.recordAttempt(UnsubscribeAttempt(date: Date(), method: .browser, target: s),
                                                     for: key, markUnsubscribed: false)
                }
            }
        } else if info.mailto != nil {
            draftUnsubscribeEmail(info, key: key)
        }
    }

    /// The mailto path: open a pre-filled unsubscribe draft. Shared by the
    /// normal fallback chain and the DNS-blocked sheet's "email instead".
    private func draftUnsubscribeEmail(_ info: UnsubscribeInfo, key: String) {
        guard let mailto = info.mailto else { return }
        stashCurrent()
        let draft = ComposeDraft(to: [EmailAddress(name: nil, address: mailto)],
                                 subject: info.mailtoSubject ?? "unsubscribe",
                                 fromAddress: sendingAccount?.address)
        draft.allowsBlankSend = true   // unsubscribe mails are empty by convention
        composeDraft = draft
        DebugLog.info("unsubscribe: drafted mailto \(mailto) (\(key))")
        // Hand-off only — the draft may never be sent.
        subscriptions.recordAttempt(UnsubscribeAttempt(date: Date(), method: .mailto, target: mailto),
                                    for: key, markUnsubscribed: false)
    }

    /// Blocked-sheet escape hatches: the user overrides the preflight (maybe
    /// they're off the filtered network), or falls back to the mailto draft.
    func openUnsubscribeInBrowserAnyway(_ request: UnsubscribeBlockedRequest) {
        let key = request.sender.address.lowercased()
        NSWorkspace.shared.open(request.url)
        DebugLog.info("unsubscribe: opened \(request.url.absoluteString) in browser DESPITE DNS block (\(key))")
        subscriptions.recordAttempt(UnsubscribeAttempt(date: Date(), method: .browser,
                                                       target: request.url.absoluteString),
                                    for: key, markUnsubscribed: false)   // hand-off only
    }
    func draftUnsubscribeEmail(for request: UnsubscribeBlockedRequest) {
        draftUnsubscribeEmail(request.info, key: request.sender.address.lowercased())
    }

    /// The RFC 8058 silent POST itself. System DNS goes through URLSession; an
    /// alternate resolver (Settings ▸ Subscriptions) goes through
    /// `UnsubscribeHTTP`, whose connection resolves names via DNS-over-HTTPS —
    /// the fix for Pi-hole-style blockers blackholing unsubscribe domains.
    private static func performOneClick(_ url: URL, dns: UnsubscribeDNS) async -> UnsubscribeAttempt {
        let body = Data("List-Unsubscribe=One-Click".utf8)
        let contentType = "application/x-www-form-urlencoded"
        var attempt = UnsubscribeAttempt(date: Date(), method: .oneClick, target: url.absoluteString)
        attempt.via = dns.attemptNote
        if let resolver = dns.resolver {
            do {
                let resp = try await UnsubscribeHTTP.post(url, body: body, contentType: contentType,
                                                          resolver: resolver)
                attempt.httpStatus = resp.status
                attempt.responseSnippet = responseSnippet(resp.body)
                attempt.succeeded = (200..<300).contains(resp.status)
            } catch {
                attempt.error = error.localizedDescription
                attempt.succeeded = false
            }
        } else {
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue(contentType, forHTTPHeaderField: "Content-Type")
            req.httpBody = body
            req.timeoutInterval = 20
            do {
                let (data, resp) = try await URLSession.shared.data(for: req)
                let code = (resp as? HTTPURLResponse)?.statusCode
                attempt.httpStatus = code
                attempt.responseSnippet = responseSnippet(data)
                attempt.succeeded = code.map { (200..<300).contains($0) } ?? false
            } catch {
                attempt.error = error.localizedDescription
                attempt.succeeded = false
            }
        }
        return attempt
    }

    /// The blocked-page sheet's "fetch it for me" action: GET the unsubscribe
    /// page through `dns`'s DoH resolver and record the honest result. Marked
    /// unsubscribed ONLY when the response actually READS as a completed
    /// unsubscribe — a bare 200 may just be the confirmation form, and claiming
    /// success on it would be the dishonesty the attempt log exists to prevent.
    /// When the page ISN'T confirmed done, the fetched HTML is scanned for a
    /// simple confirm form (`UnsubscribeLinkScanner.confirmForm`) so the sheet
    /// can offer "Confirm for Me". Returns both for inline display.
    func fetchUnsubscribePage(_ request: UnsubscribeBlockedRequest,
                              dns: UnsubscribeDNS) async -> (attempt: UnsubscribeAttempt, confirmForm: UnsubscribeForm?) {
        let key = request.sender.address.lowercased()
        var attempt = UnsubscribeAttempt(date: Date(), method: .dohFetch, target: request.url.absoluteString)
        attempt.via = dns.attemptNote
        guard let resolver = dns.resolver else {
            attempt.error = "No DoH resolver selected"
            attempt.succeeded = false
            subscriptions.recordAttempt(attempt, for: key, markUnsubscribed: false)
            return (attempt, nil)
        }
        var form: UnsubscribeForm?
        do {
            let resp = try await UnsubscribeHTTP.get(request.url, resolver: resolver)
            attempt.httpStatus = resp.status
            attempt.responseSnippet = Self.responseSnippet(resp.body)
            if (200..<300).contains(resp.status) {
                if Self.readsAsUnsubscribed(html: resp.body) {
                    attempt.succeeded = true
                } else {
                    // nil = fetched but unknowable; a detected confirm form is
                    // the sheet's next move.
                    attempt.succeeded = nil
                    form = UnsubscribeLinkScanner.confirmForm(
                        inHTML: String(decoding: resp.body, as: UTF8.self), pageURL: request.url)
                }
            } else {
                attempt.succeeded = false
            }
        } catch {
            attempt.error = error.localizedDescription
            attempt.succeeded = false
        }
        let ok = attempt.succeeded == true
        DebugLog.info("unsubscribe: DoH fetch \(request.url.absoluteString) (\(key)) → "
                      + (attempt.httpStatus.map { "HTTP \($0)" } ?? (attempt.error ?? "?"))
                      + (ok ? " — confirmed unsubscribed" : form != nil ? " — confirm form found" : ""))
        subscriptions.recordAttempt(attempt, for: key, markUnsubscribed: ok)
        return (attempt, form)
    }

    /// "Confirm for Me": submit the detected confirm form through DoH — what a
    /// browser would do on that one click, nothing more. Same honesty rule and
    /// logging as the fetch.
    func submitUnsubscribeForm(_ form: UnsubscribeForm, for request: UnsubscribeBlockedRequest,
                               dns: UnsubscribeDNS) async -> UnsubscribeAttempt {
        let key = request.sender.address.lowercased()
        var attempt = UnsubscribeAttempt(date: Date(), method: .dohFetch, target: form.action.absoluteString)
        attempt.via = dns.attemptNote
        guard let resolver = dns.resolver else {
            attempt.error = "No DoH resolver selected"
            attempt.succeeded = false
            subscriptions.recordAttempt(attempt, for: key, markUnsubscribed: false)
            return attempt
        }
        do {
            let resp = form.method == "POST"
                ? try await UnsubscribeHTTP.post(form.action, body: Data(form.encodedFields.utf8),
                                                 contentType: "application/x-www-form-urlencoded",
                                                 resolver: resolver)
                : try await UnsubscribeHTTP.get(form.getURL, resolver: resolver)
            attempt.httpStatus = resp.status
            attempt.responseSnippet = Self.responseSnippet(resp.body)
            if (200..<300).contains(resp.status) {
                attempt.succeeded = Self.readsAsUnsubscribed(html: resp.body) ? true : nil
            } else {
                attempt.succeeded = false
            }
        } catch {
            attempt.error = error.localizedDescription
            attempt.succeeded = false
        }
        let ok = attempt.succeeded == true
        DebugLog.info("unsubscribe: confirm-form \(form.method) \(form.action.absoluteString) (\(key)) → "
                      + (attempt.httpStatus.map { "HTTP \($0)" } ?? (attempt.error ?? "?"))
                      + (ok ? " — confirmed unsubscribed" : ""))
        subscriptions.recordAttempt(attempt, for: key, markUnsubscribed: ok)
        return attempt
    }

    /// Fire the user's blocked-page webhook (Settings ▸ Subscriptions) so home
    /// automation can whitelist the domain. Explicit-click only; plain
    /// URLSession/system DNS — the target is typically ON the filtered LAN.
    /// Returns whether the webhook answered 2xx.
    func fireUnsubscribeBlockedWebhook(_ request: UnsubscribeBlockedRequest) async -> Bool {
        guard let endpoint = UnsubscribeWebhook.url else { return false }
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = Self.blockedWebhookPayload(host: request.host,
                                                  url: request.url.absoluteString,
                                                  sender: request.sender.address)
        req.timeoutInterval = 10
        do {
            let (_, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            DebugLog.info("unsubscribe: blocked-page webhook → HTTP \(code) (\(request.host))")
            return (200..<300).contains(code)
        } catch {
            DebugLog.warn("unsubscribe: blocked-page webhook failed — \(error.localizedDescription)")
            return false
        }
    }

    /// The webhook's JSON body. Pure (tests pin the shape).
    nonisolated static func blockedWebhookPayload(host: String, url: String, sender: String) -> Data {
        let payload: [String: String] = ["event": "unsubscribe-page-blocked",
                                         "host": host, "url": url, "sender": sender]
        return (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])) ?? Data()
    }

    /// Does a fetched unsubscribe page SAY the unsubscribe completed? Positive
    /// phrases only, matched on the page's visible text — conservative on
    /// purpose: false negatives leave the row subscribed with the snippet to
    /// judge by; a false positive silently lies.
    nonisolated static func readsAsUnsubscribed(html body: Data) -> Bool {
        guard !body.isEmpty else { return false }
        let text = HTMLSanitizer.plainText(from: String(decoding: body.prefix(64 * 1024), as: UTF8.self))
            .lowercased()
        // Past/completed formulations only — "click here to be removed from
        // this list" is an INSTRUCTION and must not read as done.
        let phrases = ["unsubscribed", "been removed", "successfully removed",
                       "no longer receive", "opt-out successful",
                       "successfully opted out", "unsubscribe successful"]
        return phrases.contains { text.contains($0) }
    }

    /// First ~2 KB of an unsubscribe response, printable text only — enough to see
    /// "you have been removed" vs an error page in the attempt detail, bounded so
    /// the subscriptions store can't bloat.
    private static func responseSnippet(_ body: Data) -> String? {
        guard !body.isEmpty else { return nil }
        let text = String(decoding: body.prefix(2048), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    // MARK: - Contact cards

    /// Show all mail involving this person (contact-card action).
    func filterMail(involving address: String) {
        searchText = address
        commitSearchTextNow()
    }

    /// True if the message was sent by one of the user's own accounts — so reply
    /// targets the latest message from the *other* party, not your own last send.
    func isFromMe(_ m: ParsedMessage) -> Bool {
        let mine = Set(accounts.map { $0.address.lowercased() })
        return mine.contains(m.from.address.lowercased())
    }

    /// The message a thread-level reply/forward should act on: the most recent
    /// message NOT sent by you (what you'd quote when replying), falling back to the
    /// newest message if every one is your own.
    func replyTarget(in messages: [ParsedMessage]) -> ParsedMessage? {
        messages.last { !isFromMe($0) } ?? messages.last
    }

    func reply(to m: ParsedMessage, all: Bool) {
        stashCurrent()
        let subject = m.subject.lowercased().hasPrefix("re:") ? m.subject : "Re: \(m.subject)"
        let own = Set(accounts.map { $0.address.lowercased() })   // every email registered in Vireo
        // Reply FROM the account that SENT it (if it was one of mine) else the one that
        // received it; fall back to the default sending account.
        let recipientAddrs = Set((m.to + m.cc).map { $0.address.lowercased() })
        let fromAccount = accounts.first { $0.address.lowercased() == m.from.address.lowercased() }
            ?? accounts.first { recipientAddrs.contains($0.address.lowercased()) }
            ?? sendingAccount

        // Build To/Cc, never including any of my own accounts, deduped, order preserved.
        var to: [EmailAddress]
        var cc: [EmailAddress] = []
        var seen = Set<String>()
        func clean(_ list: [EmailAddress]) -> [EmailAddress] {
            list.filter { p in
                let a = p.address.lowercased()
                guard !a.isEmpty, !own.contains(a) else { return false }   // drop my accounts + empties
                return seen.insert(a).inserted                              // dedup across To+Cc
            }
        }

        if own.contains(m.from.address.lowercased()) {
            // I sent this message → don't reply to myself; address the original recipients.
            // Reply-all keeps everyone (To + Cc); a plain reply targets the To line.
            to = clean(m.to)
            cc = all ? clean(m.cc) : []
            if to.isEmpty {   // I only put people in Cc → promote one to be the addressee
                if !cc.isEmpty { to = [cc.removeFirst()] }
                else if let first = clean(m.cc).first { to = [first] }   // plain reply: pull from Cc
            }
        } else {
            // Normal: reply to the sender; reply-all adds the rest, minus ALL my accounts.
            to = [m.from]
            seen.insert(m.from.address.lowercased())   // so the sender isn't duplicated into Cc
            if all { cc = clean(m.to + m.cc) }
        }

        let draft = ComposeDraft(
            to: to,
            cc: cc,
            subject: subject,
            body: DraftBody.replyOrForward(signature: signatureBody(for: fromAccount),
                                           quote: quotedHeader(for: m)),
            fromAddress: fromAccount?.address,
            inReplyTo: m.id,
            references: m.references.isEmpty ? [m.id] : m.references + [m.id])
        draft.markBodyAsPrefill()
        composeDraft = draft
    }

    func forward(_ m: ParsedMessage) {
        stashCurrent()
        let account = sendingAccount
        let subject = m.subject.lowercased().hasPrefix("fwd:") ? m.subject : "Fwd: \(m.subject)"
        let draft: ComposeDraft
        if m.isHTML {
            // An HTML original rides the draft opaquely and goes out VERBATIM
            // (see ForwardedOriginal) — flattening it into editable quote text
            // forwarded Vireo's *view* of the message, not the message. The
            // editor holds only the user's own words + signature.
            draft = ComposeDraft(subject: subject,
                                 body: DraftBody.newMessage(signature: signatureBody(for: account)),
                                 fromAddress: account?.address)
            draft.forwardedOriginal = ForwardedOriginal(
                of: m,
                html: HTMLSanitizer.forwardableHTML(m.body),
                plain: HTMLSanitizer.plainText(from: m.body))
        } else {
            // A plain-text original: the quoted text IS the original, so it
            // stays in the editor where the user can trim it.
            draft = ComposeDraft(subject: subject,
                                 body: DraftBody.replyOrForward(signature: signatureBody(for: account),
                                                                quote: quotedHeader(for: m)),
                                 fromAddress: account?.address)
        }
        draft.markBodyAsPrefill()
        composeDraft = draft
        // Embedded images the original's HTML shows via cid: — loaded async
        // like the file attachments below, then merged into the outgoing
        // message as inline parts under their original Content-IDs.
        if let fwd = draft.forwardedOriginal, !m.inlineParts.isEmpty {
            Task {
                let images = await Self.forwardedInlineImages(of: m, referencedIn: fwd.html) { id, part in
                    try await notmuch.attachmentData(messageID: id, partID: part)
                }
                guard !images.isEmpty, var updated = draft.forwardedOriginal else { return }
                updated.inlineImages = images
                draft.forwardedOriginal = updated
            }
        }
        // A forward carries the original's file attachments (inline images the
        // quoted body renders are already excluded from `attachments`). Bytes
        // load async via notmuch; the draft is a reference type, so the chips
        // appear as they land — same staging as a manual attach.
        guard !m.attachments.isEmpty else { return }
        Task {
            let attachments = await Self.forwardedAttachments(of: m) { id, part in
                try await notmuch.attachmentData(messageID: id, partID: part)
            }
            // Carried files are prefill, not user content — a comment-less
            // forward still reads as blank to the send confirmation.
            draft.prefillAttachmentIDs.formUnion(attachments.map(\.id))
            draft.attachments.append(contentsOf: attachments)
        }
    }

    /// Assemble a forward's staged attachments: filename/MIME carried over from
    /// the original's parts, bytes loaded per part (the same notmuch path the
    /// attachment chips use). A part whose bytes can't load is skipped — never
    /// attach an empty file — and order is preserved.
    nonisolated static func forwardedAttachments(
        of m: ParsedMessage,
        dataFor: (String, Int) async throws -> Data
    ) async -> [ComposeAttachment] {
        var result: [ComposeAttachment] = []
        for att in m.attachments {
            guard let data = try? await dataFor(m.id, att.partID), !data.isEmpty else { continue }
            result.append(ComposeAttachment(filename: att.filename, mimeType: att.mimeType, data: data))
        }
        return result
    }

    /// Assemble a forward's inline images: only parts the carried HTML actually
    /// references (via `cid:`), deduped by Content-ID, bytes loaded per part.
    /// A part whose bytes can't load is skipped — a missing image beats a
    /// zero-byte one. Pure for tests, like `forwardedAttachments`.
    nonisolated static func forwardedInlineImages(
        of m: ParsedMessage,
        referencedIn html: String,
        dataFor: (String, Int) async throws -> Data
    ) async -> [ForwardedOriginal.InlineImage] {
        var result: [ForwardedOriginal.InlineImage] = []
        var seen = Set<String>()
        for part in m.inlineParts
        where html.contains("cid:\(part.contentID)") && seen.insert(part.contentID).inserted {
            guard let data = try? await dataFor(m.id, part.partID), !data.isEmpty else { continue }
            result.append(ForwardedOriginal.InlineImage(cid: part.contentID,
                                                        mimeType: part.mimeType, data: data))
        }
        return result
    }

    // MARK: - Resume a draft message in the composer

    /// Open a draft *message* (the copy in a Drafts folder, seen in the reader
    /// or the message list) in the composer. If a live compose session already
    /// owns this draft — open panel, minimized pill, or its own window — that
    /// session is FOCUSED instead: two editors on one draft is data loss
    /// waiting to happen. Returns the id of a windowed session the caller must
    /// bring forward via `openWindow(id: "compose", value:)` (AppState can't
    /// front SwiftUI windows itself); nil when the slide-in panel handled it.
    @discardableResult
    func editDraft(_ m: ParsedMessage) -> UUID? {
        if let live = liveComposeSession(forDraftMessageID: m.id) {
            if windowedDrafts[live.id] != nil { return live.id }
            if composeDraft?.id != live.id { reopen(live) }
            return nil
        }
        stashCurrent()
        let file = m.filenames.first
        let headers = file.flatMap { Self.rawHeaders(atPath: $0) } ?? [:]
        let draft = DraftOpener.compose(
            from: m,
            headers: headers,
            accounts: accounts,
            accountMaildir: file.flatMap(Self.folderLocation)?.accountMaildir,
            defaultAccount: sendingAccount)
        composeDraft = draft
        rehydrateAttachments(into: draft, from: m)
        return nil
    }

    /// 0.0.39 draft polish: a resumed draft's attachments come back too. The
    /// bytes live in the message's MIME parts — fetched async (they can be
    /// big), appended as the fetches land; the composer's chips fill in live.
    /// Best-effort per part: a missing/corrupt part is skipped, the rest and
    /// the text still resume.
    private func rehydrateAttachments(into draft: ComposeDraft, from m: ParsedMessage) {
        guard !m.attachments.isEmpty, draft.attachments.isEmpty else { return }
        Task {
            for att in m.attachments {
                guard let data = try? await notmuch.attachmentData(messageID: m.id, partID: att.partID),
                      !data.isEmpty else { continue }
                draft.attachments.append(ComposeAttachment(filename: att.filename,
                                                           mimeType: att.mimeType, data: data))
            }
        }
    }

    /// Message-list path: resolve the thread and open its draft message (the
    /// newest, if several) for editing. Same windowed-id contract as
    /// `editDraft(_:)`.
    func editDraft(inThread topMessageID: String) async -> UUID? {
        guard let messages = try? await notmuch.showThread(messageID: topMessageID),
              let draft = messages.last(where: { $0.isDraft }) else { return nil }
        return editDraft(draft)
    }

    /// Discard a draft *message* from the reader / message list — the same
    /// cleanup the composer's Discard does, via the SAME path (never a second
    /// delete implementation): if a live compose session owns this draft it is
    /// discarded (panel/pill closes, a window auto-dismisses via
    /// ComposeWindowView); otherwise the message maps through `DraftOpener`
    /// into a session-shaped stand-in so `discard(_:)` targets the right
    /// identities — the embedded Vireo UUID (server copy + DraftStore
    /// snapshot) or the foreign original via `origin`. Callers confirm BEFORE
    /// calling this (DESIGN.md: destructive actions always confirm).
    func discardDraftMessage(_ m: ParsedMessage) {
        if let live = liveComposeSession(forDraftMessageID: m.id) {
            discard(live)
            return
        }
        let file = m.filenames.first
        let headers = file.flatMap { Self.rawHeaders(atPath: $0) } ?? [:]
        discard(DraftOpener.compose(
            from: m,
            headers: headers,
            accounts: accounts,
            accountMaildir: file.flatMap(Self.folderLocation)?.accountMaildir,
            defaultAccount: sendingAccount))
    }

    /// Message-list path: resolve the thread and discard its draft message
    /// (the newest, if several).
    func discardDraft(inThread topMessageID: String) async {
        guard let messages = try? await notmuch.showThread(messageID: topMessageID),
              let draft = messages.last(where: { $0.isDraft }) else { return }
        discardDraftMessage(draft)
    }

    /// The live compose session that owns a draft message, if any: matched by
    /// the UUID a Vireo-authored Message-ID embeds, or by the foreign original
    /// a session was opened from.
    private func liveComposeSession(forDraftMessageID mid: String) -> ComposeDraft? {
        let uuid = DraftOpener.draftUUID(fromMessageID: mid)
        func owns(_ d: ComposeDraft) -> Bool { d.id == uuid || d.origin?.messageID == mid }
        if let d = composeDraft, owns(d) { return d }
        return minimizedDrafts.first(where: owns) ?? windowedDrafts.values.first(where: owns)
    }

    /// Raw header map of a maildir file (Bcc / In-Reply-To / References — the
    /// fields notmuch's JSON omits). Header block only, never the body.
    nonisolated static func rawHeaders(atPath path: String) -> [String: String]? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return NotmuchClient.headerBlock(data.prefix(65536))
    }

    /// Collapse the open draft to a pill (keeping it) so the user can browse.
    /// Empty drafts are dropped rather than cluttering the tray.
    /// Drafts that have been popped out into their own window (no pill while open).
    @Published var windowedDrafts: [UUID: ComposeDraft] = [:] {
        didSet { windowedDrafts.values.forEach(observeDraftForAutosave) }
    }

    func minimizeCompose() {
        guard let d = composeDraft else { return }
        composeDraft = nil
        guard !d.isEmpty else { return }
        if !minimizedDrafts.contains(where: { $0.id == d.id }) { minimizedDrafts.append(d) }
        draftStore.save(d)
        serverSaveDraft(d)
    }

    /// Move the open compose panel into its own window. Returns the draft id to
    /// open the window with. The draft leaves the panel and gets no pill — the
    /// window IS its presence.
    func popOutCompose() -> UUID? {
        guard let d = composeDraft else { return nil }
        composeDraft = nil
        windowedDrafts[d.id] = d
        if !d.isEmpty { draftStore.save(d); serverSaveDraft(d) }
        return d.id
    }

    func reopen(_ draft: ComposeDraft) {
        stashCurrent()
        minimizedDrafts.removeAll { $0.id == draft.id }
        composeDraft = draft
    }

    func discard(_ draft: ComposeDraft) {
        minimizedDrafts.removeAll { $0.id == draft.id }
        windowedDrafts[draft.id] = nil
        if composeDraft?.id == draft.id { composeDraft = nil }
        stopDraftAutosave(draft.id)     // a late debounce tick must not resurrect it
        draftStore.delete(draft.id)     // sent or discarded → drop the saved copy
        serverDeleteDraft(draft)        // …and the server copy, if it was synced there
        purgeLocalDraftFiles(messageID: Self.draftMessageID(for: draft))   // …and any already-synced maildir copies, NOW
        outbox.supersedeOrigin(of: draft)      // …and the foreign original it was opened from
    }

    /// Remove a retired draft's local maildir copies immediately, not at the next
    /// sync. `Expunge Near` cleans them up eventually, but in the window between
    /// send and the next mbsync the thread view would still show the draft — and
    /// notmuch dedup can serve a STALE earlier save of it, which reads as "my sent
    /// email is missing a paragraph".
    private func purgeLocalDraftFiles(messageID mid: String) {
        Task {
            guard let paths = try? await notmuch.files(matching: NotmuchClient.idTerm(mid)),
                  !paths.isEmpty else { return }
            var removed = false
            for p in paths where p.hasPrefix("\(MbsyncConfig.maildirRoot)/") {
                if (try? FileManager.default.removeItem(atPath: p)) != nil { removed = true }
            }
            guard removed else { return }
            try? await sync.reindex()            // drop them from the notmuch index too
            await notmuch.clearThreadCache()
            inboxVersion += 1                    // an open thread re-fetches without the ghost
        }
    }

    /// A popped-out compose window closed by hand (red ✕ / ⌘W): keep a non-empty draft as a
    /// minimized pill so nothing is lost. Discarding or sending already removed it from
    /// `windowedDrafts`, so this no-ops in those cases.
    func windowClosed(draftID: UUID) {
        guard let d = windowedDrafts.removeValue(forKey: draftID), !d.isEmpty else { return }
        if !minimizedDrafts.contains(where: { $0.id == d.id }) { minimizedDrafts.append(d) }
        draftStore.save(d)
    }

    private func stashCurrent() { minimizeCompose() }

    // MARK: - Undo send (a short hold before SMTP fires)

    /// How long a send is held before SMTP actually fires. Fixed on purpose —
    /// no setting, per Vireo minimalism.
    static let sendHoldDuration: TimeInterval = 5   // short: the toast reads as done, Undo is the escape hatch

    /// Send clicked: close the composer NOW and hold the message for a short
    /// undo window (the "Sending — Undo" toast). On expiry the existing
    /// `sendMessage` path fires; Undo reopens the composer with the draft
    /// intact; a failure after the composer is gone reopens it with the error
    /// in its status line. The draft is snapshotted to disk first so a crash
    /// during the hold restores it as a pill instead of losing the mail.
    func queueSend(_ outgoing: Mailer.Outgoing, account: Account, draft: ComposeDraft) {
        draft.sendError = nil
        if composeDraft?.id == draft.id { composeDraft = nil }
        windowedDrafts[draft.id] = nil          // its window auto-closes (ComposeWindowView)
        minimizedDrafts.removeAll { $0.id == draft.id }
        draftStore.save(draft)

        let pending = PendingSend(draft: draft, outgoing: outgoing, account: account,
                                  fireDate: Date().addingTimeInterval(Self.sendHoldDuration))
        pendingSends.append(pending)
        pending.countdown = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.sendHoldDuration * 1_000_000_000))
            guard !Task.isCancelled else { return }   // undone or quit-flushed
            await self?.performSend(pending)
        }
    }

    /// Stop a held send (toast Undo / ⌘Z) and put the composer back exactly as
    /// it was. No-ops once SMTP is in flight.
    func undoSend(_ pending: PendingSend) {
        guard pending.canUndo else { return }
        pending.countdown?.cancel()
        pendingSends.removeAll { $0.id == pending.id }
        reopen(pending.draft)
    }

    /// The hold expired: fire the real send. The toast disappeared when the hold
    /// ended (SendToast renders only while canUndo) — it already said "sent!",
    /// so success is silent; failure reopens the composer with the error.
    private func performSend(_ pending: PendingSend) async {
        guard pending.canUndo else { return }   // already fired or undone
        pending.phase = .sending
        do {
            try await sendMessage(pending.outgoing, account: pending.account)
            pending.phase = .sent
            discard(pending.draft)              // local/server/store draft copies are obsolete
            pendingSends.removeAll { $0.id == pending.id }
        } catch {
            pendingSends.removeAll { $0.id == pending.id }
            pending.draft.sendError = "Send failed: \(error.localizedDescription)"
            reopen(pending.draft)
        }
    }

    /// Quit must not lose mail: fire every held send immediately (no undo window
    /// on the way out) and let anything already mid-SMTP finish, bounded. Called
    /// from `applicationShouldTerminate` (NotificationDelegate) with the quit
    /// deferred until this returns. A failed flush keeps the saved draft, which
    /// comes back as a pill next launch.
    func flushPendingSends() async {
        for pending in pendingSends where pending.canUndo {
            pending.countdown?.cancel()
            pending.phase = .sending
            do {
                try await sendMessage(pending.outgoing, account: pending.account)
                pending.phase = .sent
                discard(pending.draft)
            } catch {
                DebugLog.log("quit-flush send failed: \(error.localizedDescription)")
                draftStore.save(pending.draft)
            }
        }
        let deadline = Date().addingTimeInterval(15)
        while pendingSends.contains(where: { $0.phase == .sending }), Date() < deadline {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        pendingSends.removeAll()
    }

    // MARK: - Server drafts (IMAP APPEND to the Drafts folder)

    /// A stable Message-ID per draft, so re-saving replaces the server copy (no dupes).
    static func draftMessageID(for draft: ComposeDraft) -> String {
        "draft-\(draft.id.uuidString)@vireo.local"
    }
    // Server-draft lifecycle (forwarded — OutboxEngine owns it).
    private func serverSaveDraft(_ draft: ComposeDraft) { outbox.serverSaveDraft(draft) }
    private func serverDeleteDraft(_ draft: ComposeDraft) { outbox.serverDeleteDraft(draft) }

    /// The quoted history of a reply/forward: the attribution line, then the
    /// FULL prior message as a quote block. The caret paragraphs (and the
    /// account signature) above it are prepended by `DraftBody.replyOrForward`.
    private func quotedHeader(for m: ParsedMessage) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let attribution = "On \(m.date.formatted(date: .abbreviated, time: .shortened)), \(m.from.display) wrote:\n"
        result.append(NSAttributedString(string: attribution, attributes: [
            .font: EditorFont.body,
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: BlockStyle.body.paragraphStyle(),
        ]))
        let text = (m.isHTML ? HTMLSanitizer.plainText(from: m.body) : m.body)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty {
            result.append(NSAttributedString(string: text, attributes: [
                .font: EditorFont.body,
                .foregroundColor: NSColor.secondaryLabelColor,
                .paragraphStyle: BlockStyle.quote.paragraphStyle(),
                .pmBlock: BlockStyle.quote.rawValue,   // serializes to <blockquote>
            ]))
        }
        return result
    }
}

private extension ParsedMessage {
    /// References chain — not parsed from headers yet, so empty for now.
    var references: [String] { [] }
}

/// Persisted record of mailing lists the user is on — harvested from
/// `List-Unsubscribe` headers as mail is opened. A single JSON dict in Application
/// Support, keyed by sender address so repeats collapse to one entry.
@MainActor
final class SubscriptionStore: ObservableObject {
    @Published private(set) var items: [String: Subscription] = [:]
    /// Bumps on every mutation so a `NativeList` knows to reload (in-place changes to
    /// the dict aren't a scalar the table can diff).
    @Published private(set) var revision = 0
    private var storeURL: URL { BundledTools.supportDirectory.appendingPathComponent("subscriptions.json") }

    init() { load() }

    /// All subscriptions, most-recently-seen first.
    var all: [Subscription] { items.values.sorted { $0.lastSeen > $1.lastSeen } }

    func record(_ sub: Subscription) {
        if var existing = items[sub.id] {
            // Never downgrade real List-Unsubscribe header info to a scavenged
            // body link — one HTML-only mail from the sender must not cost the
            // one-click POST every other mail advertises.
            if sub.info.fromBody != true || existing.info.fromBody == true {
                existing.info = sub.info
            }
            existing.senderName = sub.senderName
            existing.lastSubject = sub.lastSubject
            existing.lastSeen = sub.lastSeen
            items[sub.id] = existing
        } else {
            items[sub.id] = sub
        }
        revision += 1
        persist()
    }

    /// The user's manual override (row context menu): they finished — or undid —
    /// an unsubscribe in the browser, and Vireo has no way to know. Their word
    /// is recorded as their word, in both directions.
    func setUnsubscribed(_ key: String, _ value: Bool) {
        guard var s = items[key.lowercased()] else { return }
        s.unsubscribed = value
        items[key.lowercased()] = s
        revision += 1
        persist()
    }

    /// Keep the last N attempts per subscription — enough history to debug a
    /// flaky endpoint without the store growing forever.
    static let attemptCap = 10

    /// Append an unsubscribe attempt (the row's detail popover shows it raw) and
    /// optionally flip the unsubscribed flag. Since 0.0.49 the flag flips ONLY on
    /// KNOWABLE success (a one-click 2xx, a DoH fetch whose page reads as done) —
    /// hand-offs (browser, mailto) record the attempt and leave the row subscribed;
    /// "opened the page" is not "unsubscribed" (field incident 2026-07-18: a
    /// failed browser hand-off displayed as success and got the entry forgotten).
    func recordAttempt(_ attempt: UnsubscribeAttempt, for key: String, markUnsubscribed: Bool) {
        guard var s = items[key.lowercased()] else { return }
        s.attempts = Array((s.attemptLog + [attempt]).suffix(Self.attemptCap))
        if markUnsubscribed { s.unsubscribed = true }
        items[key.lowercased()] = s
        revision += 1
        persist()
    }

    func remove(_ key: String) { items[key.lowercased()] = nil; revision += 1; persist() }

    private func load() {
        guard let data = try? Data(contentsOf: storeURL) else { return }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        if let stored = try? dec.decode([String: Subscription].self, from: data) { items = stored }
    }

    private func persist() {
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        guard let data = try? enc.encode(items) else { return }
        try? data.write(to: storeURL, options: .atomic)
    }
}
