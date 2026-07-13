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

    // Sync.
    enum SyncStatus: Equatable { case idle, syncing, failed(String) }
    @Published var syncStatus: SyncStatus = .idle
    @Published var inboxVersion = 0   // bump → message list reloads (triage OR new mail)
    @Published var mailArrived = 0    // bump ONLY when sync indexes new mail — lets the list
                                      // tell "new mail" (whole re-query) from "you triaged"
                                      // (reconcile just the touched threads). See indexNewMail.

    /// Live mbsync progress (near-side message additions; nil = no count yet) lives in
    /// its OWN ObservableObject, not a @Published here: it updates ~100× per big pull,
    /// and each @Published change on AppState re-renders every observing view. Only the
    /// footer views that declare SyncActivity re-render on a progress tick.
    let syncActivity = SyncActivity()

    /// When the last sync completed successfully (nil = never this launch).
    @Published var lastSyncDate: Date?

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
    @Published var composeDraft: ComposeDraft?
    /// Drafts the user minimized — kept intact so they can browse and reopen.
    @Published var minimizedDrafts: [ComposeDraft] = []
    /// Sends held for the undo window, oldest first (see `queueSend`). Each shows
    /// as a "Sending — Undo" toast at the bottom of the window.
    @Published var pendingSends: [PendingSend] = []

    /// Deduped correspondents for To:/Cc: autocomplete.
    @Published var contacts: [Contact] = []

    /// Discovered folders per account (account.id → folders), populated lazily
    /// when an account is expanded in the sidebar and refreshed after each sync.
    @Published var accountFolders: [String: [MailFolder]] = [:]

    /// User's custom folder order per account (account.id → folder relativePaths),
    /// persisted. Folders not listed keep the default common-first order.
    @Published var folderOrder: [String: [String]] = [:]

    /// Folders hidden per account (account.id → relativePaths). For CUSTOM
    /// folders this now mirrors the server's IMAP subscription state: every
    /// sync reconciles it from LSUB, and Hide/Show pushes
    /// UNSUBSCRIBE/SUBSCRIBE back — so the sidebar auto-matches Postbox in
    /// both directions. Common folders (Inbox/Sent/…) stay local-only hides.
    /// Persisted; sidebar-only (mail still syncs). Reveal with `showHiddenFolders`.
    @Published var hiddenFolders: [String: Set<String>] = [:]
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
    private(set) var spamFilter = SpamFilter()
    /// Senders the user trusts — their mail is never spam and never reaches the LLM.
    /// Seeded from your Contacts + people you've emailed, grown by every "Not Spam".
    let senderRules = SenderRuleStore()
    /// Per-sender screening verdicts ("Treat sender as automated / as a person") —
    /// consulted before the header heuristics; the correction loop for `is:human`.
    let senderOverrides = SenderOverrideStore()
    @Published var spamFilteringEnabled = (UserDefaults.standard.object(forKey: "spamFilteringEnabled") as? Bool ?? true) {
        didSet { UserDefaults.standard.set(spamFilteringEnabled, forKey: "spamFilteringEnabled") }
    }
    private var spamBootstrapped: Bool {
        get { UserDefaults.standard.bool(forKey: "spamBootstrapped") }
        set { UserDefaults.standard.set(newValue, forKey: "spamBootstrapped") }
    }
    private var isRetagging = false   // re-entrancy guard for the post-index pass
    private var isScreening = false   // re-entrancy guard for the human/automated screen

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
                "sync": String(describing: self.syncStatus),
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
    /// Models fetched from the server via "Sync Models" — populates the picker.
    @Published var availableModels: [String] = []
    /// True while a spam preview / catch-up run is in flight (drives the "Reviewing…" spinner).
    @Published var llmPreviewing = false
    /// True while a "Summarize recent" run is in flight (drives its own spinner, so it
    /// doesn't light up the spam-review spinner).
    @Published var llmSummarizing = false
    /// Any assistant model pass in flight — the mutual-exclusion guard for all of them.
    var llmBusy: Bool { llmPreviewing || llmSummarizing }
    /// Message-IDs whose errored verdict is being re-run right now — drives a per-row
    /// "retrying" spinner so the Retry button can't be mashed repeatedly.
    @Published var retryingMessageIDs: Set<String> = []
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
        loadConfig(); loadContacts(); loadFolderOrder(); loadHiddenFolders(); rebuildSpamFilter()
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
                if source == .user { self.reconcileAssistant(messageIDs: ids, spam: isSpam, reason: reason) }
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
                    self.recordUndoable(outcome: o)
                case let .workflow(name, runID):
                    self.recordUndoable(outcome: o, groupID: runID, groupLabel: "Workflow “\(name)”")
                case .automatic:
                    break
                }
            case let .spamDecision(ids, files, isSpam, _, source):
                switch source {
                case .user:
                    self.recordUndoableSpam(messageIDs: ids, files: files, isSpam: isSpam)
                case let .workflow(name, runID):
                    self.recordUndoableSpam(messageIDs: ids, files: files, isSpam: isSpam,
                                            groupID: runID, groupLabel: "Workflow “\(name)”")
                case .automatic:
                    break
                }
            default: break
            }
        }.store(in: &eventCancellables)
    }

    // MARK: - Contacts

    /// Last session's computed contact list, published instantly at launch. The
    /// live recompute below scans the whole index with `notmuch address` (~50s on
    /// a 90k-message mailbox) — without a warm start, sender autocomplete is
    /// silently dead for the first minute of every launch.
    private var contactsCacheURL: URL {
        BundledTools.supportDirectory.appendingPathComponent("contacts-cache.json")
    }

    /// How often the WHOLE-index contact scan may run. Two `notmuch address`
    /// passes over a big index cost ~50s at half a core each — running them
    /// after every 5-minute sync (the old behavior) kept the index hot
    /// permanently and made every click contend ("everything is laggy").
    /// Contacts barely change: the full pass is a daily affair, and each sync
    /// tops up incrementally from a date-scoped scan (~66ms).
    private static let contactsFullScanInterval: TimeInterval = 24 * 3600
    private static let contactsFullScanAtKey = "contactsFullScanAt"
    private static let contactsWatermarkKey = "contactsScanWatermark"

    func loadContacts() {
        Task {
            // Warm start from cache first (guarded so a refresh never clobbers
            // a fresher in-memory list with stale disk data).
            if contacts.isEmpty,
               let data = try? Data(contentsOf: contactsCacheURL),
               let cached = try? JSONDecoder().decode([Contact].self, from: data),
               !cached.isEmpty {
                contacts = cached
            }
            // The derived trust set must prime even when no scan runs — the
            // screener and spam filter wait on it. Reconstructable from the
            // cache: emailed correspondents persist as seenCount >= 100.
            await rebuildDerivedTrust()
            let lastFull = UserDefaults.standard.object(forKey: Self.contactsFullScanAtKey) as? Date
            if contacts.isEmpty || lastFull == nil
                || Date().timeIntervalSince(lastFull!) >= Self.contactsFullScanInterval {
                await fullContactScan()
            } else {
                await incrementalContactScan()
            }
        }
    }

    /// Post-sync top-up: fold in correspondents from mail newer than the last
    /// scan. Milliseconds, not the old whole-index minute.
    func refreshContactsAfterSync() {
        Task {
            let lastFull = UserDefaults.standard.object(forKey: Self.contactsFullScanAtKey) as? Date
            if lastFull == nil || Date().timeIntervalSince(lastFull!) >= Self.contactsFullScanInterval {
                await fullContactScan()
            } else {
                await incrementalContactScan()
            }
        }
    }

    /// People you've actually written to (recipients of mail from your accounts)
    /// float to the top of autocomplete, above one-off senders / newsletters.
    private var sentQuery: NotmuchQuery { .anyOf(accounts.map { .from($0.address) }) }

    private func fullContactScan() async {
        syncActivity.backgroundWork = "Updating contacts…"
        defer { syncActivity.backgroundWork = nil }
        // lane: .background — a whole-store `notmuch address` pass takes tens of
        // seconds; on the interactive lane it kept the gate busy and parked every
        // background read (the list reload's sent-dates query included), leaving
        // freshly-launched lists without summaries/badges for the whole pass.
        async let emailedRaw = (try? await notmuch.recipients(of: sentQuery, lane: .background)) ?? []
        async let allRaw = (try? await notmuch.addresses(lane: .background)) ?? []
        let emailed = Set((await emailedRaw).map { $0.address.lowercased() })
        var seen = Set<String>()
        var out: [Contact] = []
        for a in await allRaw where !a.address.isEmpty {
            let key = a.address.lowercased()
            guard seen.insert(key).inserted else { continue }
            out.append(Contact(address: a.address, name: a.name,
                               seenCount: emailed.contains(key) ? 100 : 1, lastSeen: Date()))
        }
        guard !out.isEmpty else { return }   // scan failure must not wipe the warm cache
        contacts = out
        try? JSONEncoder().encode(out).write(to: contactsCacheURL)
        UserDefaults.standard.set(Date(), forKey: Self.contactsFullScanAtKey)
        UserDefaults.standard.set(Date(), forKey: Self.contactsWatermarkKey)
        await rebuildDerivedTrust()
    }

    private func incrementalContactScan() async {
        let watermark = UserDefaults.standard.object(forKey: Self.contactsWatermarkKey) as? Date
            ?? Date(timeIntervalSinceNow: -7 * 24 * 3600)
        // Overlap an hour so clock skew / mid-sync arrivals can't slip through;
        // the merge dedups.
        let since = watermark.addingTimeInterval(-3600)
        let dateTerm = NotmuchQuery.freeText("date:@\(Int(since.timeIntervalSince1970))..")
        async let emailedRaw = (try? await notmuch.recipients(of: sentQuery.and(dateTerm), lane: .background)) ?? []
        async let foundRaw = (try? await notmuch.addresses(dateTerm, lane: .background)) ?? []
        let emailed = Set((await emailedRaw).map { $0.address.lowercased() })
        let found = await foundRaw
        UserDefaults.standard.set(Date(), forKey: Self.contactsWatermarkKey)
        guard !found.isEmpty || !emailed.isEmpty else { return }
        let merged = Self.mergedContacts(existing: contacts, found: found, emailed: emailed)
        guard merged != contacts else { return }   // resights only — nothing to publish
        contacts = merged
        try? JSONEncoder().encode(merged).write(to: contactsCacheURL)
        await rebuildDerivedTrust()
    }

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

    /// Trust everyone you've written to + everyone in your macOS address book —
    /// the people you'd never want auto-spammed. Derived (not persisted);
    /// recomputed from the contact list, so a cache warm-start primes it too.
    private func rebuildDerivedTrust() async {
        let emailed = Set(contacts.filter { $0.seenCount >= 100 }.map { $0.address.lowercased() })
        let book = await systemContacts.allEmails()
        senderRules.setDerived(emailed.union(book))
        rebuildSpamFilter()
    }

    func matchContacts(_ query: String, limit: Int = 6) -> [Contact] {
        ContactMatcher(contacts: contacts).match(query, limit: limit)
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
            async let imap = Connectivity.check(host: server.imapHost, port: UInt16(server.imapPort))
            async let smtp = Connectivity.check(host: server.smtpHost, port: UInt16(server.smtpPort))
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
            try? Self.writeCredentialFile(pw, to: MbsyncConfig.tokenURL(for: account))   // refresh mbsync's file in-hand
            passwordCache.removeAll()   // a credential changed → re-read on next use
        }
        upsertAccount(account, replacingID: replacingID)
        if replacingID == nil { refreshMail() }   // pull mail right after adding an account
        return .saved
    }

    /// Verify IMAP + SMTP login for a server/username/auth (throws on failure).
    private func verifyAuth(target: (server: MailServer, username: String), auth: SMTPClient.Auth) async throws {
        try await IMAPClient(server: target.server)
            .verify(username: target.username, auth: auth)
        try await SMTPClient(host: target.server.smtpHost, port: UInt16(target.server.smtpPort))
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

    /// Sync once on launch, then on a steady interval. Idempotent — safe to call
    /// from `.task` (runs once per launch). The interval is user-configurable
    /// (Settings ▸ Appearance → Checking for mail); see `SyncInterval`.
    private var autoSyncTimer: Timer?

    func startAutoSync() {
        guard autoSyncTimer == nil else { return }
        // Test host guard: `xcodebuild test` launches the full app to host the
        // test bundle. Don't sync the user's REAL accounts underneath the tests —
        // the integration suite redirects the maildir/support roots to temp dirs
        // (MbsyncConfig.maildirRootOverride et al.), and a live sync racing those
        // overrides would cross wires between the real store and the fixture.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil { return }
        // `--smoke` boots the real app to introspect its menus/windows, then exits in
        // ~2s (see SmokeTest). It must NOT sync the user's live accounts underneath.
        if SmokeTest.isActive { return }
        restoreDrafts()                 // bring back any drafts left from last session
        refreshMail()   // first sync as soon as the client opens
        scheduleAutoSyncTimer()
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

    /// (Re)arm the background sync timer at the currently-configured interval,
    /// replacing any existing one. Called once at startup and again whenever the
    /// user changes the interval in Settings.
    private func scheduleAutoSyncTimer() {
        autoSyncTimer?.invalidate()
        autoSyncTimer = Timer.scheduledTimer(withTimeInterval: SyncInterval.seconds(), repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshMail() }
        }
    }

    /// React to the user changing the sync interval in Settings. No-op unless the
    /// timer is already running (so tests/`--smoke`, which skip `startAutoSync`,
    /// never spin up a live sync loop). Re-arming restarts the cadence from now;
    /// it deliberately doesn't trigger an immediate sync, so nudging the stepper
    /// doesn't hammer the server.
    func rescheduleAutoSync() {
        guard autoSyncTimer != nil else { return }
        scheduleAutoSyncTimer()
    }

    // MARK: - Draft persistence (local; survives quit/crash)

    private var draftSaveTimer: Timer?
    private static let draftSaveInterval: TimeInterval = 15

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

    /// Fire-and-forget sync (UI button / timer). Serialized via `syncMail`.
    func refreshMail() { _ = syncMail() }

    /// Run a sync, serialized so two `mbsync` runs never overlap (a second call
    /// chains after the first instead of being dropped). Returns the Task so
    /// callers that need the mail reconciled before acting — e.g. a folder move
    /// waiting for the local maildir to relocate — can `await` it.
    @discardableResult
    func syncMail() -> Task<Void, Never> {
        let prior = syncChain
        let task = Task { @MainActor in
            if let prior { _ = await prior.value }
            await self.runSyncOnce()
        }
        syncChain = task
        return task
    }
    private var syncChain: Task<Void, Never>?

    private func runSyncOnce() async {
        guard !accounts.isEmpty else { return }
        syncStatus = .syncing
        syncActivity.progress = nil
        let servers = resolvedServers, accounts = accounts   // fold in built-in presets (Gmail)
        // Index + surface mail every few seconds *while* mbsync downloads, so a
        // big initial sync fills the list progressively instead of staying
        // blank until the very end (and the final index isn't one long stall).
        let indexer = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(8))
                guard !Task.isCancelled else { break }
                await self.indexNewMail()
            }
        }
        do {
            try await attemptSync(servers: servers, accounts: accounts)
            indexer.cancel()
            _ = await indexer.value      // ensure no periodic reindex is mid-flight
            await indexNewMail()         // final pass catches the tail
            refreshContactsAfterSync()   // date-scoped top-up (full rescan at most daily)
            lastSyncDate = Date()
            syncStatus = .idle
            syncActivity.progress = nil
            DebugLog.log("sync: completed OK")
            reconcileSubscriptions()     // sidebar auto-matches server subscriptions (LSUB)
            await reconcileSpamRouting()    // retry spam moves that never reached the server
            await reconcileNotSpamRouting() // …and stranded not-spam rescues, the other direction
            await reconcileRestoreRouting() // …and undone deletes still stuck in Trash
            await reconcileTrashRouting()   // …and deletes the server never heard about
        } catch {
            indexer.cancel()
            syncStatus = .failed(error.localizedDescription)
            syncActivity.progress = nil
            // Record the full mbsync stderr (not just the one-line footer) so a failed
            // sync is diagnosable from Settings ▸ Logs.
            DebugLog.error("sync: FAILED — \(error.localizedDescription)")
        }
    }

    /// The network often isn't up yet when the very first sync fires at launch
    /// (the timer kicks before Wi-Fi associates), so a connection-level failure is
    /// retried a few times with backoff before it's reported. Real failures (auth,
    /// bad config) carry different errors and surface immediately.
    private func attemptSync(servers: [MailServer], accounts: [Account]) async throws {
        let maxAttempts = 3
        for attempt in 1...maxAttempts {
            do {
                try await prepareCredentialFiles(accounts: accounts, servers: servers)
                try await sync.syncAll(servers: servers, accounts: accounts, onProgress: { done, total in
                    Task { @MainActor in self.syncActivity.progress = .init(done: done, total: total) }
                })
                return
            } catch {
                guard attempt < maxAttempts, Self.isTransientNetworkError(error) else { throw error }
                DebugLog.warn("sync: network not ready (attempt \(attempt)/\(maxAttempts)), retrying — \(error.localizedDescription)")
                try? await Task.sleep(for: .seconds(Double(attempt) * 3))   // 3s, then 6s
            }
        }
    }

    /// True for connection-level errors that a moment's wait usually clears —
    /// distinct from auth/config failures, which should fail fast.
    private static func isTransientNetworkError(_ error: Error) -> Bool {
        let m = error.localizedDescription.lowercased()
        return ["no route to host", "network is unreachable", "connection refused",
                "could not resolve host", "name resolution", "temporary failure",
                "operation timed out", "connection reset", "host is down",
                "network is down", "nodename nor servname"].contains { m.contains($0) }
    }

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
        Task { await catchUpAssistant() }
        // Human/automated screening (the tags behind `is:human`) also runs detached —
        // the first pass backfills the whole index (tens of thousands of header reads),
        // and even steady-state it must never delay new mail appearing. Runs on quiet
        // passes too (cheap no-op once the backlog is clear). Self-guarded.
        Task { await screenSenders() }
        // Nest notifications: announce new unread matches. Detached; the first
        // pass after launch primes silently.
        if changed {
            Task { await nestNotifier.check(nests: savedSearches, notmuch: notmuch) }
            // Workflows (incl. §8 notification pipelines): evaluate the lastmod
            // window, at-most-once per message per workflow (durable
            // seen-watermark), notify banners batched per workflow per tick.
            // Detached like the nest notifier; self-guards overlap.
            Task { await runWorkflows() }
        }
    }

    /// Reconcile the index when the reader hits a stale path (a message file renamed/moved
    /// out from under notmuch). Routes through the SAME `indexNewMail` the sync uses, so the
    /// rename is detected once and the whole refresh cascade runs (cache clear, new-mail
    /// splice, screening, notifications) — a private `notmuch new` in the reader would consume
    /// that one-shot detection and silently drop unrelated new mail.
    func reconcileIndex() async { await indexNewMail() }

    /// Reload key for the message list: query + sync version.
    var reloadKey: String { "\(effectiveQuery.string)#\(inboxVersion)" }

    /// Refresh OAuth access tokens to the files mbsync's PassCmd reads.
    /// Refresh the per-account credential files mbsync's PassCmd reads (`cat <file>`)
    /// so mbsync never calls `/usr/bin/security` — that's what stops the keychain
    /// prompt on every sync. OAuth accounts get a fresh access token; password
    /// accounts get the Keychain password (read by the app, which is silent — only
    /// `/usr/bin/security` was prompting). Files are written owner-only (0600).
    private func prepareCredentialFiles(accounts: [Account], servers: [MailServer]) async throws {
        let dir = BundledTools.supportDirectory.appendingPathComponent("tokens", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)   // lock an already-existing dir too
        for account in accounts {
            let url = MbsyncConfig.tokenURL(for: account)
            switch account.auth {
            case .oauth:
                guard let server = servers.first(where: { $0.name == account.server }),
                      let creds = oauthClient(for: server) else { continue }
                let token = try await oauth.accessToken(email: account.address, clientID: creds.id, clientSecret: creds.secret)
                try Self.writeCredentialFile(token, to: url)
            case .password:
                // The file persists between syncs (refreshed in saveAccount on a password
                // change), so we touch the Keychain only to CREATE a missing one. After
                // that mbsync reads the file — never the Keychain — so syncs stop prompting.
                // Read off the main actor so the one-time create can't freeze the UI.
                guard !FileManager.default.fileExists(atPath: url.path) else { continue }
                let acct = account.username, svc = account.keychainService
                let pw = await Task.detached(priority: .utility) {
                    (try? Keychain.get(account: acct, service: svc)) ?? nil
                }.value
                guard let pw, !pw.isEmpty else { continue }   // missing password → that account's sync error
                try Self.writeCredentialFile(pw, to: url)
            }
        }
    }

    /// Write a credential file atomically, then lock it to owner-only (0600).
    private static func writeCredentialFile(_ contents: String, to url: URL) throws {
        try contents.write(to: url, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    // MARK: - Derived

    /// The default sending account: the configured default, else the first.
    var sendingAccount: Account? {
        accounts.first { $0.id == defaultAccount } ?? accounts.first
    }

    /// Set (or clear) the default sending account and persist it.
    func setDefaultAccount(_ id: String?) {
        defaultAccount = id
        saveConfig()
    }

    var identity: EmailAddress {
        guard let a = sendingAccount else { return EmailAddress(name: nil, address: "") }
        return EmailAddress(name: a.displayName, address: a.address)
    }

    func mailServer(for account: Account) -> MailServer? {
        if account.server == "Gmail" { return .gmail }   // implicit, not a user-managed server
        return servers.first { $0.name == account.server }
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

    // MARK: - Sending / auth resolution

    enum AuthError: LocalizedError {
        case noServer, noCredential(String), noOAuthClient(String)
        var errorDescription: String? {
            switch self {
            case .noServer: return "No server configured for this account."
            case .noCredential(let u): return "No app password in Keychain for \(u)."
            case .noOAuthClient(let s): return "Server \(s) has no OAuth client ID/secret."
            }
        }
    }

    /// OAuth client for a server: its own override, else the app's embedded default.
    func oauthClient(for server: MailServer) -> (id: String, secret: String)? {
        if let id = server.oauthClientID, !id.isEmpty,
           let secret = server.oauthClientSecret, !secret.isEmpty {
            return (id, secret)
        }
        return OAuthClient.embedded
    }

    /// Resolve SMTP/IMAP auth for an account (password or a fresh OAuth token).
    /// In-memory password cache so the Keychain is read once per account per launch,
    /// not on every IMAP move/delete/send. Without it the system re-prompts constantly
    /// (each op re-reads the item, and in a debug build the "Always Allow" grant doesn't
    /// persist because the app's code signature changes on every rebuild). Cleared when a
    /// password is saved or an account is removed. Not cached for OAuth (tokens expire).
    private var passwordCache: [String: String] = [:]

    func smtpAuth(for account: Account, server: MailServer) async throws -> SMTPClient.Auth {
        switch account.auth {
        case .password:
            if let cached = passwordCache[account.username], !cached.isEmpty { return .login(password: cached) }
            // Prefer the per-account credential file (the same one mbsync reads) over the
            // Keychain, so a triage op (delete/move/send) never triggers a keychain prompt
            // for an item the current build didn't create. The Keychain is the fallback
            // that BOOTSTRAPS that file (first run), after which the file is authoritative.
            let url = MbsyncConfig.tokenURL(for: account)
            if let pw = (try? String(contentsOf: url, encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines), !pw.isEmpty {
                passwordCache[account.username] = pw
                return .login(password: pw)
            }
            guard let pw = try Keychain.get(account: account.username, service: account.keychainService),
                  !pw.isEmpty else { throw AuthError.noCredential(account.username) }
            try? Self.writeCredentialFile(pw, to: url)   // seed the file so future ops skip the Keychain
            passwordCache[account.username] = pw
            return .login(password: pw)
        case .oauth:
            guard let creds = oauthClient(for: server) else { throw AuthError.noOAuthClient(server.name) }
            let token = try await oauth.accessToken(email: account.address, clientID: creds.id, clientSecret: creds.secret)
            return .xoauth2(accessToken: token)
        }
    }

    func sendMessage(_ outgoing: Mailer.Outgoing, account: Account) async throws {
        guard let server = mailServer(for: account) else { throw AuthError.noServer }
        let auth = try await smtpAuth(for: account, server: server)
        let raw = try await mailer.send(outgoing, smtpHost: server.smtpHost, smtpPort: UInt16(server.smtpPort),
                                        username: account.username, auth: auth)
        // OPTIMISTIC local copy first: the reply shows in the open conversation
        // NOW, not after the next sync round-trips the server's Sent copy.
        await appendToLocalSent(raw: raw, account: account)
        // Save a copy to the Sent folder via IMAP APPEND — but NOT on Gmail, which
        // already stores sent mail server-side (a second copy would duplicate).
        // Best-effort: the mail is already sent; a save failure only logs.
        if !Self.serverAutoSavesSent(server) {
            do {
                try await IMAPClient(server: server)
                    .saveToSent(rfc822: raw, folder: account.folder(for: .sent),
                                username: account.username, auth: auth)
            } catch {
                DebugLog.log("save-to-Sent failed: \(error.localizedDescription)")
            }
        }
    }

    /// Write the just-sent RFC822 into the account's LOCAL Sent maildir and
    /// index it, so the open conversation/thread updates immediately (the
    /// reply used to appear only after a full sync pulled the server's Sent
    /// copy back down). When that copy does arrive, notmuch dedups by
    /// Message-ID — two files, one message, the same shape as Gmail All Mail
    /// duplicates. mbsync (pull channels) leaves the extra near-side file
    /// alone. Best-effort: any failure just means the old behavior.
    private func appendToLocalSent(raw: String, account: Account) async {
        let folders = FolderScanner.folders(accountMaildir: account.maildir)
        let sent = account.folder(for: .sent)
            .flatMap { override in folders.first { $0.relativePath == override } }
            ?? folders.first { $0.common == .sent }
        guard let sent else { return }   // no local Sent folder yet (fresh account)
        let dir = "\(MbsyncConfig.maildirRoot)/\(sent.notmuchPath)/cur"
        guard FileManager.default.fileExists(atPath: dir) else { return }
        // Maildir name: unique, already-read (:2,S). No ,U= — mbsync assigns
        // UIDs only to messages it syncs; a local-only file is left alone.
        let name = "\(Int(Date().timeIntervalSince1970)).vireo\(UUID().uuidString.prefix(8)).local:2,S"
        guard let data = raw.data(using: .utf8) else { return }
        do { try data.write(to: URL(fileURLWithPath: "\(dir)/\(name)")) }
        catch { DebugLog.log("local sent append failed: \(error.localizedDescription)"); return }
        // Index + hygiene retag + cache clear + list bump — the same pass new
        // mail takes, so the reader and thread pick the reply up right away.
        await indexNewMail()
    }

    /// Gmail (and Google Workspace) save sent mail automatically on SMTP submit,
    /// so Vireo must not also APPEND a copy.
    static func serverAutoSavesSent(_ server: MailServer) -> Bool {
        let h = server.imapHost.lowercased()
        return h.contains("gmail") || h.contains("googlemail") || h.contains("google.com")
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

    /// Unread-inbox counts shown as sidebar pills, recomputed after each sync/triage
    /// (driven by the view on `inboxVersion`). Groups keyed by name (real groups +
    /// "All Accounts"); individual accounts keyed by `account.id`.
    @Published var groupUnread: [String: Int] = [:]
    @Published var accountUnread: [String: Int] = [:]
    @Published var savedSearchUnread: [String: Int] = [:]   // nest name → unread

    /// Threads optimistically shown as read (the dot cleared the instant they're
    /// opened) while notmuch commits the tag in the background. The list applies this
    /// as an overlay and reconciles against notmuch on reload.
    @Published var optimisticallyRead: Set<String> = []

    private var unreadCountTask: Task<Void, Never>?

    /// Debounced: rapid `inboxVersion` bumps (e.g. clicking through mail) would
    /// otherwise fire ~N notmuch counts each time and starve the read-tag op on the
    /// serialized notmuch actor. Coalesce to one pass once activity settles.
    func refreshUnreadCounts() {
        unreadCountTask?.cancel()
        let groupsToCount = groups + [allAccountsGroup]
        let accountsToCount = accounts
        let nestsToCount = savedSearches
        unreadCountTask = Task {
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            var groupOut: [String: Int] = [:]
            for group in groupsToCount {
                if Task.isCancelled { return }
                groupOut[group.name] = await unreadInboxCount(forAccounts: group.accounts)
            }
            guard !Task.isCancelled else { return }
            if groupUnread != groupOut { groupUnread = groupOut }
            var acctOut: [String: Int] = [:]
            for account in accountsToCount {
                if Task.isCancelled { return }
                acctOut[account.id] = await unreadInboxCount(forAccounts: [account.id])
            }
            guard !Task.isCancelled else { return }
            if accountUnread != acctOut { accountUnread = acctOut }
            // Nests (saved searches) badge like any mailbox — counted against the
            // stored compiled snapshot, consistent with Mark All as Read.
            var nestOut: [String: Int] = [:]
            for nest in nestsToCount {
                if Task.isCancelled { return }
                let scope = nest.inboxOnly
                    ? " and tag:inbox"
                    : (allMailFolderExclusion(unless: nest.query).map { " and \($0)" } ?? "")
                nestOut[nest.name] = (try? await notmuch.count(.freeText("(\(nest.query))\(scope) and tag:unread"), output: .threads, lane: .background)) ?? 0
            }
            guard !Task.isCancelled else { return }
            if savedSearchUnread != nestOut { savedSearchUnread = nestOut }
            // Snoozed total (not unread — snoozed mail is usually read): shows
            // the conditional sidebar row + its badge.
            let snoozed = (try? await notmuch.count(.tag("snoozed"), output: .threads, lane: .background)) ?? 0
            guard !Task.isCancelled else { return }
            if snoozedCount != snoozed { snoozedCount = snoozed }
        }
    }

    /// Unread count across the given accounts' INBOX folders. Returns 0 when none of
    /// them have an inbox folder yet (e.g. a not-yet-synced Gmail account) — unlike the
    /// selection query, it must NOT fall back to the global `tag:inbox`, which would
    /// report every account's unread for an empty one.
    private func unreadInboxCount(forAccounts ids: [String]) async -> Int {
        let parts = ids.flatMap { id in
            folders(forAccountID: id)
                .filter { $0.common == .inbox }
                .map { NotmuchQuery.folder($0.notmuchPath) }
        }
        guard !parts.isEmpty else { return 0 }
        return (try? await notmuch.count(NotmuchQuery.anyOf(parts).and(.tag("unread")), output: .threads, lane: .background)) ?? 0
    }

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
        passwordCache.removeValue(forKey: account.username)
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

    // MARK: - Folders

    /// Account ids with a folder scan in flight — a cold cache can be probed
    /// once per body evaluation, and each miss must not spawn another walk.
    private var folderScansInFlight: Set<String> = []

    /// Scan an account's maildir for its folders (off the main thread) and cache,
    /// applying any saved custom order. Deduped per account while in flight.
    func loadFolders(for account: Account) {
        guard !folderScansInFlight.contains(account.id) else { return }
        folderScansInFlight.insert(account.id)
        Task.detached(priority: .userInitiated) {
            let folders = FolderScanner.folders(accountMaildir: account.maildir)
            await MainActor.run {
                self.accountFolders[account.id] = self.applyFolderOrder(folders, accountID: account.id)
                self.folderScansInFlight.remove(account.id)
            }
        }
    }

    /// Re-sort scanned folders by the account's saved custom order (folders not in
    /// the saved order fall back to the default common-first ordering).
    private func applyFolderOrder(_ folders: [MailFolder], accountID: String) -> [MailFolder] {
        guard let order = folderOrder[accountID], !order.isEmpty else { return folders }
        let rank = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        return folders.sorted { a, b in
            let ra = rank[a.relativePath] ?? Int.max
            let rb = rank[b.relativePath] ?? Int.max
            return ra != rb ? ra < rb : a.sortKey < b.sortKey
        }
    }

    /// Drag-reorder a folder within an account's list to `toIndex`; persists.
    func moveFolder(accountID: String, folderID: String, toIndex: Int) {
        guard var folders = accountFolders[accountID],
              let from = folders.firstIndex(where: { $0.id == folderID }) else { return }
        let moved = folders.remove(at: from)
        let dest = min(max(from < toIndex ? toIndex - 1 : toIndex, 0), folders.count)
        folders.insert(moved, at: dest)
        accountFolders[accountID] = folders
        folderOrder[accountID] = folders.map { $0.relativePath }
        persistFolderOrder()
    }

    private func persistFolderOrder() {
        if let data = try? JSONEncoder().encode(folderOrder) {
            UserDefaults.standard.set(data, forKey: "folderOrder")
        }
    }

    private func loadFolderOrder() {
        if let data = UserDefaults.standard.data(forKey: "folderOrder"),
           let decoded = try? JSONDecoder().decode([String: [String]].self, from: data) {
            folderOrder = decoded
        }
    }

    /// Set (or clear, with nil) which folder an account uses for a role.
    func setFolderRole(account id: String, role: CommonFolder, folder: String?) {
        guard let i = accounts.firstIndex(where: { $0.id == id }) else { return }
        var roles = accounts[i].folderRoles ?? [:]
        if let folder, !folder.isEmpty { roles[role.rawValue] = folder } else { roles[role.rawValue] = nil }
        accounts[i].folderRoles = roles.isEmpty ? nil : roles
        saveConfig()
    }

    /// Clear `unread` across every message in a folder.
    func markFolderRead(_ folder: MailFolder) {
        Task {
            try? await notmuch.tag(remove: ["unread"], matching: "folder:\"\(folder.notmuchPath)\"")
            await MainActor.run { self.inboxVersion += 1; self.refreshUnreadCounts() }
        }
    }

    func isFolderHidden(accountID: String, relativePath: String) -> Bool {
        hiddenFolders[accountID]?.contains(relativePath) ?? false
    }

    /// `pushToServer: false` is the reconcile path (the change CAME from the
    /// server — pushing it back would be an echo).
    func setFolder(relativePath: String, hidden: Bool, accountID: String, pushToServer: Bool = true) {
        var set = hiddenFolders[accountID] ?? []
        if hidden { set.insert(relativePath) } else { set.remove(relativePath) }
        hiddenFolders[accountID] = set.isEmpty ? nil : set
        if let data = try? JSONEncoder().encode(hiddenFolders.mapValues(Array.init)) {
            UserDefaults.standard.set(data, forKey: "hiddenFolders")
        }
        guard pushToServer else { return }
        // Hide/Show on a CUSTOM folder IS unsubscribe/subscribe now — push it so
        // Postbox and every other client see the same list. Common folders stay
        // local-only (never unsubscribe an Inbox/Sent from the server).
        guard let account = accounts.first(where: { $0.id == accountID }),
              let folder = folders(forAccountID: accountID).first(where: { $0.relativePath == relativePath }),
              folder.common == nil,
              let server = mailServer(for: account) else { return }
        Task {
            guard let auth = try? await smtpAuth(for: account, server: server) else { return }
            do {
                try await IMAPClient(server: server)
                    .setSubscribed(relativePath, !hidden, username: account.username, auth: auth)
            } catch {
                DebugLog.log("subscription push failed (\(relativePath)): \(error.localizedDescription)")
            }
        }
    }

    private func loadHiddenFolders() {
        if let data = UserDefaults.standard.data(forKey: "hiddenFolders"),
           let decoded = try? JSONDecoder().decode([String: [String]].self, from: data) {
            hiddenFolders = decoded.mapValues(Set.init)
        }
    }

    /// After every sync, fold the server's IMAP subscription list (LSUB) into
    /// folder visibility: a CUSTOM folder the account isn't subscribed to hides,
    /// a re-subscribed one reappears — the sidebar auto-matches Postbox and any
    /// other client, continuously. Hide/Show pushes the inverse direction (see
    /// `setFolder`), so the two sides converge instead of fighting. Common
    /// folders are never touched. Best-effort: LSUB failing or returning
    /// nothing leaves the current state alone.
    func reconcileSubscriptions() {
        for account in accounts {
            guard let server = mailServer(for: account) else { continue }
            Task {
                guard let auth = try? await smtpAuth(for: account, server: server),
                      let subscribed = try? await IMAPClient(server: server)
                          .subscribedMailboxes(username: account.username, auth: auth),
                      !subscribed.isEmpty else { return }
                let subSet = Set(subscribed.map { $0.lowercased() })
                let scanned = folders(forAccountID: account.id)
                guard !scanned.isEmpty else { return }   // folder cache cold → retry on a later sync
                for folder in scanned where folder.common == nil {
                    let shouldHide = !subSet.contains(folder.relativePath.lowercased())
                    if shouldHide != isFolderHidden(accountID: account.id, relativePath: folder.relativePath) {
                        setFolder(relativePath: folder.relativePath, hidden: shouldHide,
                                  accountID: account.id, pushToServer: false)
                    }
                }
            }
        }
    }

    /// Refresh folders for every account we've already loaded (e.g. after a sync
    /// brings a new folder, or one we created is mirrored back).
    func refreshLoadedFolders() {
        for id in accountFolders.keys {
            if let account = accounts.first(where: { $0.id == id }) { loadFolders(for: account) }
        }
    }

    /// Create a folder under an account's maildir. It shows immediately (local
    /// maildir) and is created + SUBSCRIBED server-side right away, so the
    /// post-sync `reconcileSubscriptions` — which hides any custom folder missing
    /// from the server's LSUB — doesn't flicker it hidden until a later sync.
    /// (mbsync's `Create Both` would mirror the maildir up eventually, but without
    /// subscribing it, which is exactly what left a fresh folder hidden.)
    func createFolder(in account: Account, named name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !trimmed.contains("/") else { return }
        let base = "\(MbsyncConfig.maildirRoot)/\(account.maildir)/\(trimmed)"
        let fm = FileManager.default
        for sub in ["cur", "new", "tmp"] {
            try? fm.createDirectory(atPath: "\(base)/\(sub)", withIntermediateDirectories: true)
        }
        loadFolders(for: account)
        guard let server = mailServer(for: account) else { return }
        Task {   // async + best-effort; the local folder already shows
            guard let auth = try? await smtpAuth(for: account, server: server) else { return }
            do {
                try await IMAPClient(server: server)
                    .createMailbox(trimmed, username: account.username, auth: auth)
            } catch {
                DebugLog.log("createFolder: server-side create/subscribe failed (\(trimmed)): \(error.localizedDescription)")
            }
        }
    }

    /// Non-trashed message count for a folder — for destructive-action confirms.
    func folderMessageCount(_ folder: MailFolder) async -> Int {
        (try? await notmuch.count(.folder(folder.notmuchPath), lane: .background)) ?? 0
    }

    /// Resolve a folder's account + auth for a server-side folder operation.
    private func folderTarget(_ folder: MailFolder) async -> (Account, MailServer, SMTPClient.Auth)? {
        guard let account = accounts.first(where: { $0.maildir == folder.accountMaildir }),
              let server = mailServer(for: account),
              let auth = try? await smtpAuth(for: account, server: server) else { return nil }
        return (account, server, auth)
    }

    /// Rename a (custom) folder server-side AND on disk in lockstep — a one-sided
    /// rename would be undone by mbsync's `Create Both`. The new leaf keeps the
    /// folder's parent path. Reindexes so `folder:` queries pick up the new path.
    func renameFolder(_ folder: MailFolder, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !trimmed.contains("/"), folder.common == nil else { return }
        let parent: String
        if let slash = folder.relativePath.lastIndex(of: "/") {
            parent = String(folder.relativePath[..<slash]) + "/"
        } else {
            parent = ""
        }
        let newRel = parent + trimmed
        guard newRel != folder.relativePath else { return }
        Task {
            guard let (account, server, auth) = await folderTarget(folder) else { return }
            do {
                try await IMAPClient(server: server)
                    .renameMailbox(folder.relativePath, to: newRel, username: account.username, auth: auth)
                let root = "\(MbsyncConfig.maildirRoot)/\(folder.accountMaildir)"
                do {
                    try FileManager.default.moveItem(atPath: "\(root)/\(folder.relativePath)",
                                                     toPath: "\(root)/\(newRel)")
                } catch {
                    DebugLog.log("rename folder: local move failed (mbsync may recreate the old name): \(error)")
                }
                try? await sync.reindex()
                let renamed = MailFolder.classify(accountMaildir: folder.accountMaildir, relativePath: newRel)
                if sidebarSelection == folder.id { sidebarSelection = renamed.id }
                loadFolders(for: account)
                inboxVersion += 1
            } catch {
                DebugLog.log("rename folder failed (\(folder.notmuchPath)): \(error.localizedDescription)")
            }
        }
    }

    /// Empty a folder: expunge every message server-side, then sync so mbsync's
    /// `Gone` propagation removes the local copies (same model as trashing mail).
    func emptyFolder(_ folder: MailFolder) {
        Task {
            guard let (account, server, auth) = await folderTarget(folder) else { return }
            do {
                try await IMAPClient(server: server)
                    .emptyMailbox(folder.relativePath, username: account.username, auth: auth)
                refreshMail()   // pull the expunges into the local index
            } catch {
                DebugLog.log("empty folder failed (\(folder.notmuchPath)): \(error.localizedDescription)")
            }
        }
    }

    /// Delete a (custom) folder server-side AND on disk in lockstep — removing
    /// only the server copy would let mbsync's `Create Both` resurrect an empty
    /// folder. Jumps the selection away if the deleted folder was selected.
    func deleteFolder(_ folder: MailFolder) {
        guard folder.common == nil else { return }   // never delete system folders
        Task {
            guard let (account, server, auth) = await folderTarget(folder) else { return }
            do {
                try await IMAPClient(server: server)
                    .deleteMailbox(folder.relativePath, username: account.username, auth: auth)
                let path = "\(MbsyncConfig.maildirRoot)/\(folder.accountMaildir)/\(folder.relativePath)"
                do {
                    try FileManager.default.removeItem(atPath: path)
                } catch {
                    DebugLog.log("delete folder: local remove failed (mbsync may recreate it): \(error)")
                }
                try? await sync.reindex()
                if sidebarSelection == folder.id { sidebarSelection = "inbox" }
                loadFolders(for: account)
                inboxVersion += 1
            } catch {
                DebugLog.log("delete folder failed (\(folder.notmuchPath)): \(error.localizedDescription)")
            }
        }
    }

    /// The common folders present across a group's member accounts, in order.
    func commonFolders(inGroup group: MailGroup) -> [CommonFolder] {
        var present: Set<CommonFolder> = []
        for address in group.accounts {
            for folder in folders(forAccountID: address) {
                if let common = folder.common { present.insert(common) }
            }
        }
        return CommonFolder.allCases.filter { present.contains($0) }
    }

    /// Query a group's common folder by unioning each member's matching folder.
    private func query(forGroup group: MailGroup, common: CommonFolder) -> NotmuchQuery {
        let parts = group.accounts.flatMap { address in
            folders(forAccountID: address)
                .filter { $0.common == common }
                .map { NotmuchQuery.folder($0.notmuchPath) }
        }
        return parts.isEmpty ? .inbox : .anyOf(parts)
    }

    /// Folders for an account, for building a "Move to Folder" menu (cached, else
    /// a synchronous scan). Pure read — safe to call from a menu body.
    func menuFolders(accountID: String) -> [MailFolder] { folders(forAccountID: accountID) }

    /// Cached folders for an account id. NEVER scans synchronously: the old
    /// cold-cache fallback walked the maildir on the main thread from inside
    /// SwiftUI body evaluation — during the launch window where mbsync is
    /// writing that same tree, and NSDirectoryEnumerator crashes on concurrent
    /// mutation (field crash 2026-07-08, Kess's M2 Air, 0.0.33: SIGSEGV in
    /// FolderScanner.scan ~2s after launch). A miss returns [] and warms the
    /// cache async; @Published accountFolders re-renders whoever asked.
    func folders(forAccountID id: String) -> [MailFolder] {
        if let cached = accountFolders[id] { return cached }
        if let account = accounts.first(where: { $0.id == id }) { loadFolders(for: account) }
        return []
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
    func query(forSidebarID id: String?) -> NotmuchQuery {
        // A specific account folder: "folder:<maildir>/<relpath>".
        if let sel = id, sel.hasPrefix("folder:") {
            return .folder(String(sel.dropFirst("folder:".count)))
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
    private func publishOutcome(_ kind: MailEvent.Outcome.Kind, matching selector: String,
                                source: MailEventSource = .user) {
        Task {
            let files = (try? await notmuch.files(matching: selector)) ?? []
            mailEvents.send(.outcome(.init(kind: kind,
                                           messageIDs: files.compactMap { Self.messageID(fromFile: $0) },
                                           files: files, source: source)))
        }
    }

    private func trashWithMove(selector: String, source: MailEventSource = .user) {
        Task {
            // Capture file locations BEFORE tagging (notmuch still resolves them).
            let files = await capturedFiles(matching: selector)
            // Which of these the user hadn't read yet — undo restores exactly that
            // state (a read message must NOT come back as unread).
            let unreadIDs = (try? await notmuch.messageIDs(matching: "(\(selector)) and tag:unread")) ?? []
            do { try await notmuch.tag(add: ["deleted"], remove: ["inbox", "unread", "restore-pending"], matching: selector) }
            catch { DebugLog.log("trash tag failed (\(selector)): \(error)") }
            inboxVersion += 1
            // Publish NOW (the undo log must record before the user can press ⌘Z) —
            // the server move rides the op queue behind us. The Trash folder isn't
            // known yet, so the record carries a resolve-at-execution sentinel; the
            // restore executor re-resolves the account's real Trash the same way
            // the trash executor will.
            mailEvents.send(.outcome(.init(kind: .trashed(destinations: [:]),
                                           messageIDs: files.compactMap { Self.messageID(fromFile: $0) },
                                           files: files, source: source,
                                           unreadMessageIDs: unreadIDs)))
            await mailOps.enqueue(Self.intents(from: files, kind: .trash))
        }
    }

    /// Resolve a selector's maildir files, riding out the mid-sync window where a
    /// message briefly has NO local file (its old copy expunged, its moved/restored
    /// copy not yet pulled down — e.g. delete → undo → delete again within one drain
    /// cycle). An empty capture during a sync isn't "nothing to do": wait for the
    /// chain to settle and look again, so the op (and its undo record) can't be
    /// silently lost. (Field bug 2026-07-07: the second delete no-op'd entirely.)
    private func capturedFiles(matching selector: String) async -> [String] {
        let files = (try? await notmuch.files(matching: selector)) ?? []
        if !files.isEmpty { return files }
        guard let chain = syncChain else { return files }
        DebugLog.log("ops: no files for \(selector) — waiting for the sync chain, then retrying capture")
        _ = await chain.value
        return (try? await notmuch.files(matching: selector)) ?? []
    }

    // MARK: - The op queue (ARCHITECTURE.md layer L2)
    //
    // Every USER-initiated server side effect goes through here as data — never a
    // direct IMAP call or a per-action sync. Reconciles (the post-sync self-heal
    // lane) keep their own direct path: they run serialized after sync completion
    // and own the orphan-purge policy.

    /// The single funnel for user-op server work: serial worker, inverse ops
    /// coalesce away, one sync per drain. Lazy so the closures can capture self.
    private(set) lazy var mailOps = MailOpQueue(
        executor: { [weak self] batch in await self?.executeMailIntents(batch) },
        onDrain: { [weak self] in await self?.mailOpsDrained() })

    /// Undo records for trash carry this instead of a folder: the account's real
    /// Trash is resolved when the restore executes (it may be "[Gmail]/Trash" —
    /// only the server knows), exactly as the trash executor resolves it.
    static let resolveTrashAtExecution = "\u{1}resolve-trash"

    /// Build queue intents from pre-move maildir paths (account + folder + id).
    private static func intents(from files: [String], kind: MailIntent.Kind) -> [MailIntent] {
        files.compactMap { path in
            guard let (acct, folder) = folderLocation(path),
                  let mid = messageID(fromFile: path) else { return nil }
            return MailIntent(accountMaildir: acct, messageID: mid, sourceFolder: folder, kind: kind)
        }
    }

    /// Message-ids whose `inbox` tag drops AFTER the drain sync — a folder move
    /// keeps the message visible in the Inbox until its file has physically
    /// relocated (the pre-queue `moveToFolder` ordering, preserved).
    private var postSyncInboxUntagIDs: [String] = []

    /// The queue's executor: ONE batch (same account × kind × destination) per
    /// call — the only place a user op touches IMAP. Failures log and fall
    /// through: tags already tell the truth locally, and the post-sync
    /// reconciles re-route anything the server didn't hear about.
    private func executeMailIntents(_ batch: [MailIntent]) async {
        guard let first = batch.first else { return }
        guard let account = accounts.first(where: { $0.maildir == first.accountMaildir }),
              let server = mailServer(for: account),
              let auth = try? await smtpAuth(for: account, server: server) else {
            DebugLog.log("ops: batch skipped (\(first.batchKey)) — no account/server/auth")
            return
        }
        let client = IMAPClient(server: server)
        let locations = batch.map { (folder: $0.sourceFolder, messageID: $0.messageID) }
        do {
            switch first.kind {
            case .trash:
                _ = try await client.moveToTrash(locations: locations,
                                                 trashFolder: account.folder(for: .trash),
                                                 username: account.username, auth: auth)
            case .restoreFromTrash(let to):
                // The mail sits in the account's Trash now — resolve it the same
                // way the trash executor did, then move back to the source folder.
                let trash = try await client.trashFolderName(trashFolder: account.folder(for: .trash),
                                                             username: account.username, auth: auth)
                let unresolved = try await client.move(
                    locations: batch.map { (folder: trash, messageID: $0.messageID) },
                    toMailbox: to, username: account.username, auth: auth)
                // Gmail can lag its own trash move — SEARCH finds nothing seconds
                // later and the restore no-ops. Not silent anymore: the
                // restore-pending reconcile finishes the job after the next sync.
                if !unresolved.isEmpty {
                    DebugLog.log("ops: restore found \(unresolved.count) message(s) not yet visible in \(trash) — reconcile will retry")
                }
            case .routeSpam:
                let dest = spamFolderName(for: account) ?? "Spam"
                try await client.move(locations: locations, toMailbox: dest,
                                      username: account.username, auth: auth)
            case .rescueSpam:
                try await client.move(locations: locations, toMailbox: "INBOX",
                                      username: account.username, auth: auth)
            case .moveTo(let folder):
                try await client.move(locations: locations, toMailbox: folder,
                                      username: account.username, auth: auth)
                postSyncInboxUntagIDs += batch.map(\.messageID)
            case .moveBack(let from, let to):
                try await client.move(locations: batch.map { (folder: from, messageID: $0.messageID) },
                                      toMailbox: to, username: account.username, auth: auth)
            }
        } catch {
            DebugLog.log("ops: batch failed (\(first.batchKey)): \(error.localizedDescription)")
            // trash/spam self-heal (the post-sync reconciles re-route them), but a
            // folder move does not — the mail stays in the Inbox while a rule or
            // workflow already reported it moved. Never let that pass silently.
            switch first.kind {
            case .moveTo(let folder):
                await NestNotifier.postMoveFailed(count: batch.count, folder: folder,
                                                  account: account.address)
                // Roll back moveToFolder's optimistic Inbox removal — the move
                // didn't happen, so put the mail back where the user still sees it.
                try? await notmuch.tag(add: ["inbox"], matching: Self.idSelector(batch.map(\.messageID)))
                inboxVersion += 1
            case .moveBack(_, let folder):
                await NestNotifier.postMoveFailed(count: batch.count, folder: folder,
                                                  account: account.address)
            case .trash, .restoreFromTrash, .routeSpam, .rescueSpam:
                break
            }
        }
    }

    /// After a drain that did real work: ONE sync pulls every move down, then
    /// folder-moved mail drops its `inbox` tag (file now physically elsewhere).
    private func mailOpsDrained() async {
        await syncMail().value
        guard !postSyncInboxUntagIDs.isEmpty else { return }
        let ids = postSyncInboxUntagIDs
        postSyncInboxUntagIDs = []
        for start in stride(from: 0, to: ids.count, by: 200) {
            let sel = Self.idSelector(Array(ids[start..<min(start + 200, ids.count)]))
            try? await notmuch.tag(remove: ["inbox"], matching: sel)
        }
        inboxVersion += 1
    }

    /// The account's Archive folder, if it has a real one (a literal "Archive" folder or
    /// an explicit override) — NOT a Gmail-style "All Mail", where archiving is just
    /// dropping the inbox label. nil → archive stays tag-only for that account.
    private func archiveMailFolder(for account: Account) -> MailFolder? {
        let scanned = folders(forAccountID: account.id)
        if let override = account.folder(for: .archive), !override.isEmpty,
           let f = scanned.first(where: { $0.relativePath.caseInsensitiveCompare(override) == .orderedSame }) {
            return f
        }
        return scanned.first(where: { $0.relativePath.caseInsensitiveCompare("Archive") == .orderedSame })
    }

    /// Archive = move to the account's Archive folder when it has one (server move +
    /// undo via `moveToFolder`); otherwise just drop the `inbox` tag (the Gmail-style
    /// archive, which is also the right behavior for servers with no Archive folder).
    /// A multi-account selection is handled per account.
    private func archiveWithMove(selector: String, source: MailEventSource = .user) {
        Task {
            let files = await capturedFiles(matching: selector)
            let maildirs = Set(files.compactMap { Self.folderLocation($0)?.accountMaildir })
            var taggedOnly: [String] = []   // account maildirs with no Archive folder
            for maildir in maildirs {
                guard let account = accounts.first(where: { $0.maildir == maildir }) else { continue }
                if let archive = archiveMailFolder(for: account) {
                    moveToFolder(selector: selector, to: archive, source: source)   // scopes to this account internally
                } else {
                    taggedOnly.append(maildir)
                }
            }
            // No files resolved (already gone) → tag-only on the raw selector.
            if maildirs.isEmpty { taggedOnly = [""] }
            for maildir in taggedOnly {
                let sel = maildir.isEmpty ? selector : "(\(selector)) and path:\(maildir)/**"
                publishOutcome(.archived, matching: sel, source: source)
                try? await notmuch.tag(remove: ["inbox"], matching: sel)
            }
            if !taggedOnly.isEmpty { inboxVersion += 1 }
        }
    }

    /// Move the message(s) matching `selector` into `folder`, scoped to that
    /// folder's account (a thread can span accounts; only that account's mail
    /// moves). UI-first (like trash): the `inbox` tag drops NOW so the mail leaves
    /// the Inbox instantly — a background/workflow move has no keypress veil to
    /// hide the row, so without this it lingers until the drain sync. The move is
    /// server-authoritative and rides the op queue; on success the post-sync
    /// `postSyncInboxUntagIDs` re-strips `inbox` once the file physically lands
    /// (notmuch `new` can re-tag the relocated copy), and on FAILURE the executor
    /// rolls the tag back (executeMailIntents) so a rejected move can't strand the
    /// mail out of every view.
    private func moveToFolder(selector: String, to folder: MailFolder,
                              source: MailEventSource = .user) {
        Task {
            let scoped = "(\(selector)) and path:\(folder.accountMaildir)/**"
            guard accounts.contains(where: { $0.maildir == folder.accountMaildir }) else { return }
            // ONE file query feeds both the IMAP move and the undo capture, so a
            // concurrent reindex can't make them disagree about which messages moved.
            let srcFiles = (try? await notmuch.files(matching: scoped)) ?? []
            let locations: [(folder: String, messageID: String)] = srcFiles.compactMap { path in
                guard let (acct, f) = Self.folderLocation(path), acct == folder.accountMaildir,
                      let mid = Self.messageID(fromFile: path),
                      f.caseInsensitiveCompare(folder.relativePath) != .orderedSame else { return nil }
                return (f, mid)
            }
            guard !locations.isEmpty else { return }
            // Publish BEFORE the move so the source paths still resolve — the assistant
            // strikes the verdict and the undo log captures the source folders. Scoped to
            // the moving copies only (a thread can span accounts).
            mailEvents.send(.outcome(.init(kind: .moved(destination: folder.relativePath),
                                           messageIDs: locations.map { $0.messageID },
                                           files: srcFiles, source: source)))
            // UI-first: leave the Inbox NOW. The op queue relocates the file behind
            // us; postSyncInboxUntagIDs re-strips `inbox` after the drain sync, and
            // a failed move re-adds it (see executeMailIntents).
            try? await notmuch.tag(remove: ["inbox"], matching: scoped)
            inboxVersion += 1
            await mailOps.enqueue(locations.map {
                MailIntent(accountMaildir: folder.accountMaildir, messageID: $0.messageID,
                           sourceFolder: $0.folder, kind: .moveTo(folder: folder.relativePath))
            })
        }
    }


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
            if let v = value, let lt = v.firstIndex(of: "<"),
               let gt = v[lt...].firstIndex(of: ">"), v.index(after: lt) <= gt {
                // notmuch normalizes message-ids by stripping internal whitespace — some
                // malformed senders emit e.g. `<a."LOCAL SERVICE"@b>`, and notmuch indexes it as
                // `a."LOCALSERVICE"@b`. Match that, or our id ≠ notmuch's id and every id:-keyed
                // lookup (tag writes, the assistant log key, the inline badge) silently misses.
                return String(v[v.index(after: lt)..<gt]).filter { !$0.isWhitespace }
            }
        }
        // No usable Message-ID header (absent or malformed — common in spam and
        // misconfigured senders). notmuch synthesizes a stable id for these as
        // "notmuch-sha1-<sha1 of the whole file>", so we reproduce that EXACT scheme:
        // our id then equals the DB's id, and tag writes, the assistant verdict store,
        // and the inline badge all resolve instead of silently dropping the message.
        let digest = Insecure.SHA1.hash(data: data)
        return "notmuch-sha1-" + digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Apply a tag edit to a selector, then refresh the list.
    private func applyTags(add: [String] = [], remove: [String] = [], to selector: String) {
        Task {
            do { try await notmuch.tag(add: add, remove: remove, matching: selector) }
            catch { DebugLog.log("tag failed (\(selector)): \(error)") }
            inboxVersion += 1
        }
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
        let inbox = inboxFolderClause()
        let base = selector(threads: threads)
        applySpamLabel(selector: inbox.isEmpty ? "\(base) and tag:spam" : "\(base) and ((\(inbox)) or tag:spam)", spam: false)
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
    @Published var snoozedCount = 0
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
    func snooze(_ threads: [ThreadSummary], until date: Date) {
        for t in threads {
            let sel = "thread:\(t.threadID)"
            let reminder = MailReminder(kind: .snooze, messageID: t.topMessageID,
                                        subject: t.subject, sender: t.authors,
                                        fireDate: date, selector: sel)
            reminders.add(reminder)
            scheduleWake(for: reminder)
            Task {
                try? await notmuch.tag(add: ["snoozed"], remove: ["inbox"], matching: sel)
                await notmuch.clearThreadCache()
                inboxVersion += 1
                refreshUnreadCounts()
            }
        }
    }

    /// Reader variant — snooze the conversation containing `id`.
    func snoozeThread(messageID id: String, until date: Date, subject: String, sender: String) {
        let sel = "thread:{\(NotmuchClient.idTerm(id))}"
        let reminder = MailReminder(kind: .snooze, messageID: id, subject: subject,
                                    sender: sender, fireDate: date, selector: sel)
        reminders.add(reminder)
        scheduleWake(for: reminder)
        Task {
            try? await notmuch.tag(add: ["snoozed"], remove: ["inbox"], matching: sel)
            await notmuch.clearThreadCache()
            inboxVersion += 1
            refreshUnreadCounts()
        }
    }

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

    /// Remind Me: no tags move — just a scheduled banner that reveals the
    /// conversation when clicked.
    func remind(_ threads: [ThreadSummary], at date: Date) {
        for t in threads {
            reminders.add(MailReminder(kind: .reminder, messageID: t.topMessageID,
                                       subject: t.subject, sender: t.authors, fireDate: date))
        }
        maybeOfferAlertStyleTip()
    }

    func remindThread(messageID id: String, at date: Date, subject: String, sender: String) {
        reminders.add(MailReminder(kind: .reminder, messageID: id, subject: subject,
                                   sender: sender, fireDate: date))
        maybeOfferAlertStyleTip()
    }

    /// One-time, right after the user's FIRST reminder (the moment they care):
    /// macOS Banners-style notifications auto-dismiss in seconds and apps can't
    /// change that — offer the System Settings pane where Alerts-style (stays
    /// until dismissed) lives. Never repeats, never shows if already Alerts.
    @Published var showAlertStyleTip = false
    private func maybeOfferAlertStyleTip() {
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

    /// Wake everything due: snoozes restore their tags (back to the inbox,
    /// unread so they surface); reminders just clear (their banner was the
    /// payload — the system fired it even if Vireo was closed). Runs at launch,
    /// on a 60s timer, and when a notification is clicked — the SAFETY NET.
    /// The primary path while the app runs is `scheduleWake(for:)`, which
    /// restores each snooze a few seconds BEFORE its banner.
    func processDueReminders() {
        for reminder in reminders.due() { wake(reminder, cancelBanner: true) }
    }

    /// Per-reminder precise wakes, keyed by reminder id. Armed on add and at
    /// launch; cancelled on wake/cancel.
    private var reminderWakeTasks: [UUID: Task<Void, Never>] = [:]

    /// Arm the precise wake. Snoozes: the tag restore runs a few seconds BEFORE
    /// the scheduled banner, so the conversation is already sitting in the inbox
    /// when the banner sends the user looking (the 60s sweep alone let the
    /// banner lead the mail by up to a minute). Plain reminders: no tags to
    /// restore, but the store entry must clear AT fire time — the bell/strip/
    /// Reminders nest otherwise showed a fired reminder as pending for up to a
    /// sweep (or, before a sweep ran, until relaunch — field report 2026-07-08).
    private func scheduleWake(for reminder: MailReminder) {
        guard reminderWakeTasks[reminder.id] == nil else { return }
        // Snooze lead 15s: the tag writes queue behind the notmuch single-writer
        // lock (a sync can hold it for seconds) — measured 5s lead left the
        // restore landing AT the banner, not before it. Reminders trail by 2s
        // instead so the wake can't race the banner's delivery.
        let lead: TimeInterval = reminder.kind == .snooze ? 15 : -2
        let delay = reminder.fireDate.timeIntervalSinceNow - lead
        reminderWakeTasks[reminder.id] = Task { [weak self] in
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled else { return }
            self?.wake(reminder, cancelBanner: false)   // banner still fires on schedule
        }
    }

    /// The single wake implementation. `cancelBanner: false` = the pre-fire
    /// path (mail restores now, macOS announces it seconds later); `true` = the
    /// sweep path (overdue — the banner already fired or should be dropped).
    /// This is also the `reminderFired` workflow trigger's wake source
    /// (WorkflowReminderTrigger.swift): both branches below kick off the
    /// evaluation AFTER their own tag writes land, so a condition like
    /// `is:unread` sees the post-wake state, not the pre-wake one.
    private func wake(_ reminder: MailReminder, cancelBanner: Bool) {
        guard reminders.items.contains(where: { $0.id == reminder.id }) else { return }   // already woken
        // Both kinds: remember the wake so the list bumps the thread to the top
        // while it's still unread-since-wake (sort overlay — see prepared()).
        reminders.recordWake(messageID: reminder.messageID)
        if reminder.kind == .reminder {
            // The banner is gone in seconds (macOS controls banner duration) —
            // the FIRED reminder must leave a mark in the app itself. Same move
            // as a snooze wake: the reminded message comes back unread, so the
            // row re-bolds and the badge ticks until the user looks at it.
            Task {
                try? await notmuch.tag(add: ["unread"],
                                       matching: NotmuchClient.idTerm(reminder.messageID))
                await notmuch.clearThreadCache()
                inboxVersion += 1
                refreshUnreadCounts()
                await runReminderFiredWorkflows(for: reminder)
            }
        }
        if reminder.kind == .snooze {
            let sel = reminder.selector.isEmpty
                ? "thread:{\(NotmuchClient.idTerm(reminder.messageID))}"
                : reminder.selector
            let wakeSelector = "(\(sel) or thread:{\(NotmuchClient.idTerm(reminder.messageID))}) and tag:snoozed"
            Task {
                // The whole conversation returns to the inbox, but only the
                // MESSAGE THE USER SNOOZED comes back unread (the row still
                // bolds, the badge ticks +1) — waking a 19-message thread
                // all-unread read as an explosion of new mail.
                try? await notmuch.tag(add: ["inbox"], remove: ["snoozed"], matching: wakeSelector)
                try? await notmuch.tag(add: ["unread"],
                                       matching: NotmuchClient.idTerm(reminder.messageID))
                await notmuch.clearThreadCache()
                inboxVersion += 1
                refreshUnreadCounts()
                await runReminderFiredWorkflows(for: reminder)
            }
        }
        reminders.remove(reminder.id, cancelNotification: cancelBanner)
        reminderWakeTasks[reminder.id]?.cancel()
        reminderWakeTasks[reminder.id] = nil
    }

    /// Cancel a pending snooze/reminder and (for snoozes) restore the thread now.
    func cancelReminder(_ reminder: MailReminder) {
        reminderWakeTasks[reminder.id]?.cancel()
        reminderWakeTasks[reminder.id] = nil
        if reminder.kind == .snooze {
            let sel = reminder.selector.isEmpty
                ? "thread:{\(NotmuchClient.idTerm(reminder.messageID))}" : reminder.selector
            Task {
                try? await notmuch.tag(add: ["inbox"], remove: ["snoozed"], matching: "(\(sel)) and tag:snoozed")
                await notmuch.clearThreadCache()
                inboxVersion += 1
                refreshUnreadCounts()
            }
        }
        reminders.remove(reminder.id)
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

    /// Rebuild the spam pipeline: always bogofilter, plus the LLM classifier when
    /// the assistant is enabled with spam detection on. Called at launch and
    /// whenever the LLM config changes.
    private func rebuildSpamFilter() {
        // The auto-filter pipeline is DETERMINISTIC and fast: Layer 0 rules (no
        // training) → Layer 1 bogofilter (learns from your corrections). First
        // confident SPAM wins. The LLM is deliberately NOT here — it's the assistant
        // layer, run exactly once per message by catchUpAssistant()/previewLLM()
        // (keyed on the `llm-reviewed` watermark). Running it in both places was what
        // double-logged a message and re-reviewed the same mail every sync.
        let own = Set(accounts.map { $0.address.lowercased() })
        // Allowlist runs first: a trusted sender short-circuits to a definitive ham
        // before the learned filters get a vote, so they can never be re-flagged.
        let classifiers: [SpamClassifier] = [
            AllowlistClassifier(trusted: senderRules.all),
            BlocklistClassifier(spamRuled: senderRules.allSpam),
            RulesClassifier(ownAddresses: own),
            BogofilterClassifier(),
        ]
        spamFilter = SpamFilter(classifiers: classifiers)
    }

    /// If `file`'s sender carries a user ruling, bypass the model — the gate the
    /// 0.0.39 spam learning added. A HAM ruling (or derived trust) takes the
    /// trusted path: `trusted` activity entry, metadata-only model call when
    /// summaries are on, `llm-reviewed` tag. A SPAM ruling replays the user's
    /// prior decision: activity entry, spam tags, and the message FILES to Spam
    /// even in confirm-first — it's the user's own decision, not the model's
    /// (same logic that makes `llm-user` inviolable). Preview mode never acts.
    /// Returns true when the caller should skip classification.
    private func skipIfRuled(_ file: String, _ classifier: LLMClassifier,
                             threadContext: String? = nil) async -> Bool {
        guard let addr = MailSender.address(file: file) else { return false }
        if let rule = senderRules.rule(for: addr), rule.isSpam {
            await classifier.reviewRuledSpam(file: file, reason: rule.reason)
            if let mid = Self.messageID(fromFile: file) {
                await applyLLMTags(messageID: mid, spam: true)
                // Source .automatic: replaying a rule must not re-train
                // classifiers or write another rule (feedback loop).
                if classifier.mode != .previewOnly {
                    markSpam(messageID: mid, reason: rule.reason, source: .automatic)
                }
            }
            return true
        }
        guard senderRules.contains(addr) else { return false }
        await classifier.reviewTrusted(file: file, threadContext: threadContext)
        if let mid = Self.messageID(fromFile: file) { await applyLLMTags(messageID: mid, spam: false) }
        return true
    }

    /// Earlier-thread context for the LLM prompts: the newest couple of OTHER
    /// messages in the file's thread, compactly rendered. nil when the message
    /// stands alone (the overwhelmingly common case — one notmuch lookup).
    private func threadContext(forFile file: String) async -> String? {
        guard let mid = Self.messageID(fromFile: file) else { return nil }
        let others = "thread:{\(NotmuchClient.idTerm(mid))} and not \(NotmuchClient.idTerm(mid))"
        guard let files = try? await notmuch.files(matching: others, limit: 3, lane: .background), !files.isEmpty else { return nil }
        return LLMClassifier.threadContext(files: files)
    }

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

    /// A separate client for summaries when a distinct summary model is configured;
    /// nil means summaries ride along in the spam call on the main model (the free path).
    private var summaryClient: LLMClient? {
        guard llm.summaries, llm.summariesUseSeparateModel else { return nil }
        return LLMClient(baseURL: llm.baseURL, model: llm.effectiveSummaryModel)
    }

    /// Persist an LLM decision to the DB as notmuch tags — the permanent record.
    /// `llm-reviewed` marks that the assistant has seen it; `llm-spam`/`llm-ham`
    /// is its verdict. These never auto-clear (only the explicit reset removes them).
    /// `userDecided: false` (every automatic verdict) is guarded by `not tag:llm-user`
    /// so it can NEVER overwrite a user decision; `userDecided: true` writes
    /// unconditionally and stamps `llm-user` — the user's word is ground truth.
    func applyLLMTags(messageID mid: String, spam: Bool, userDecided: Bool = false) async {
        var add = ["llm-reviewed", spam ? "llm-spam" : "llm-ham"]
        if userDecided { add.append("llm-user") }
        try? await notmuch.tag(add: add, remove: [spam ? "llm-ham" : "llm-spam"],
                               matching: Self.llmTagSelector(messageID: mid, userDecided: userDecided),
                               lane: .background)
    }

    /// Self-heal after a tag wipe: any id whose verdict survives in the persisted
    /// store (llm-verdicts.json) was already reviewed — re-apply its `llm-*` tags
    /// from the store, batched, with NO model calls, and drop it from the pass.
    /// Returns the ids that genuinely need a model review. Reviewed state lives
    /// as notmuch tags and a maildir re-download erases them (the 2026-07-10
    /// event re-classified weeks of already-corrected mail); the store is the
    /// durable watermark the tags failed to be.
    private func healPersistedVerdicts(_ ids: [String]) async -> [String] {
        struct Bucket: Hashable { let spam: Bool; let user: Bool }
        var virgin: [String] = []
        var buckets: [Bucket: [String]] = [:]
        for mid in ids {
            let entry = llmActivity.byMessage[mid]
            guard let spam = Self.persistedVerdict(entry) else { virgin.append(mid); continue }
            buckets[Bucket(spam: spam, user: entry?.userDecided == true), default: []].append(mid)
        }
        var healed = 0
        for (bucket, mids) in buckets {
            var add = ["llm-reviewed", bucket.spam ? "llm-spam" : "llm-ham"]
            if bucket.user { add.append("llm-user") }
            for start in stride(from: 0, to: mids.count, by: 200) {
                var sel = Self.idSelector(Array(mids[start..<min(start + 200, mids.count)]))
                if !bucket.user { sel += " and not tag:llm-user" }   // never clobber a live user tag
                try? await notmuch.tag(add: add, remove: [bucket.spam ? "llm-ham" : "llm-spam"],
                                       matching: sel, lane: .background)
            }
            healed += mids.count
        }
        if healed > 0 {
            DebugLog.log("assistant: healed \(healed) already-reviewed message(s) from the verdict store — no model calls")
        }
        return virgin
    }

    /// Explicit, deliberate reset: forget every assistant decision — remove the
    /// `llm-*` tags from the DB AND wipe the reason store. Nothing else clears them.
    func resetAssistantDecisions() {
        Task {
            try? await notmuch.tag(remove: ["llm-reviewed", "llm-spam", "llm-ham", "llm-user"], matching: "tag:llm-reviewed")
            try? await notmuch.tag(remove: ["llm-error"], matching: "tag:llm-error")   // let errored mail re-process
            llmActivity.reset()
            inboxVersion += 1
        }
    }

    /// Record a correction from the Assistant view: teach the model its verdict
    /// was wrong, optionally with the user's own reason. Fed into the system
    /// prompt (prompt-based learning), applied on the next classification.
    func correctAssistant(_ entry: LLMActivity, note: String? = nil) {
        // The verdict was wrong → record the opposite as the user's ruling.
        let userSaysSpam = entry.verdict != "spam"
        let sender = MailSender.extractAddress(entry.from) ?? entry.from.lowercased()
        guard !sender.isEmpty else { return }
        let subject = entry.subject.isEmpty ? "(no subject)" : entry.subject
        let why = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        let correction = AssistantCorrection(sender: sender,
                                             domain: MailSender.domain(of: sender) ?? "",
                                             isSpam: userSaysSpam, subject: subject,
                                             reason: (why?.isEmpty ?? true) ? nil : why,
                                             date: Date())
        var updated = llm
        // One correction per (sender, subject): a re-correction replaces the old
        // ruling instead of piling contradictions into the prompt.
        updated.structuredCorrections.removeAll { $0.sender == sender && $0.subject == subject }
        updated.structuredCorrections.append(correction)
        if updated.structuredCorrections.count > 200 {
            updated.structuredCorrections.removeFirst(updated.structuredCorrections.count - 200)
        }
        llm = updated   // didSet persists + rebuilds the pipeline with the new guidance
    }

    func clearAssistantCorrections() {
        guard !llm.corrections.isEmpty || !llm.structuredCorrections.isEmpty else { return }
        var updated = llm; updated.corrections = []; updated.structuredCorrections = []; llm = updated
    }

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

    /// Dry-run the assistant over the most recent inbox messages so the user can
    /// see what it WOULD do (logged to the Assistant view) without changing any
    /// mail. Always observe-only, regardless of the live setting.
    func previewLLM(count: Int = 20) async {
        let inboxClause = inboxFolderClause()
        guard !inboxClause.isEmpty, llm.isConfigured, !llmBusy else { return }
        llmPreviewing = true
        defer { llmPreviewing = false }
        // Already-reviewed state lives in the DB (`tag:llm-reviewed`), so repeated
        // previews ADVANCE to the next unreviewed batch — and survive a log clear.
        // Canonical ids, one file per message (never per-copy re-classification),
        // and anything with a persisted verdict is healed, not re-reviewed.
        let ids = (try? await notmuch.messageIDs(
            matching: "tag:inbox and (\(inboxClause)) and not tag:llm-reviewed\(assistantExclusion())",
            limit: count)) ?? []
        let pending = await healPersistedVerdicts(ids)
        guard !pending.isEmpty else { inboxVersion += 1; return }
        let pairs = Self.orderedPairs(ids: pending,
                                      pairs: (try? await notmuch.firstFiles(forMessageIDs: pending)) ?? [])
        let classifier = LLMClassifier(client: LLMClient(baseURL: llm.baseURL, model: llm.model),
                                       log: llmActivity, mode: .previewOnly, corrections: llm.corrections, structuredCorrections: llm.structuredCorrections,
                                       summaries: llm.summaries, summaryClient: summaryClient,
                                       onVerdict: { [weak self] mid, spam in
                                           await self?.applyLLMTags(messageID: mid, spam: spam)
                                       })
        for (_, file) in pairs {
            if assistantExcludedFiles([file]) { continue }          // drafts/authored mail: belt-and-braces
            if await skipIfRuled(file, classifier) { continue }   // trusted senders bypass the model
            _ = await classifier.classify(file: file)
        }
        inboxVersion += 1   // surface the new llm-* tags in the list
    }

    /// On-demand "Summarize recent" — fills summaries onto the newest `count` inbox
    /// messages, INCLUDING ones the auto-passes already reviewed (which they otherwise
    /// skip via the `llm-reviewed` watermark). Already-reviewed mail just gets a cheap
    /// summary-only call attached to its entry; never-reviewed mail is reviewed in
    /// PREVIEW mode (verdict + summary logged, but nothing is auto-moved to Spam) so a
    /// summarize request can't surprise-file mail. Bounded and user-initiated.
    /// `scope` = summarize whatever the user is looking at (the list's
    /// effective query — a nest, Snoozed, a folder, a search) instead of the
    /// default inbox. Same standard exclusions as the list, so "this view"
    /// means exactly the rows on screen.
    func summarizeRecent(count: Int = 20, scope: NotmuchQuery? = nil) async {
        guard llm.isConfigured, llm.summaries, !llmBusy else { return }
        // Busy flag BEFORE the first await — the old post-await set left a window
        // where a second pass could slip past the guard and double-dispatch.
        llmSummarizing = true
        defer { llmSummarizing = false }
        let selector: String
        if let scope {
            selector = NotmuchClient.excluding(scope, includeSnoozed: isExplicitSearch)
        } else {
            let inboxClause = inboxFolderClause()
            guard !inboxClause.isEmpty else { return }
            selector = "tag:inbox and (\(inboxClause))"
        }
        guard (try? await LLMClient(baseURL: llm.baseURL, model: llm.effectiveSummaryModel).test()) != nil else {
            DebugLog.log("assistant: summarize-recent skipped — model unreachable")
            return
        }
        // Canonical ids + one file per message: Gmail's duplicate copies (INBOX +
        // All Mail) otherwise cost two calls each — and flipped verdicts.
        let ids = (try? await notmuch.messageIDs(matching: selector + assistantExclusion(), limit: count)) ?? []
        let pairs = Self.orderedPairs(ids: ids,
                                      pairs: (try? await notmuch.firstFiles(forMessageIDs: ids)) ?? [])
        let classifier = LLMClassifier(client: LLMClient(baseURL: llm.baseURL, model: llm.model),
                                       log: llmActivity, mode: .previewOnly, corrections: llm.corrections, structuredCorrections: llm.structuredCorrections,
                                       summaries: true, summaryClient: summaryClient,
                                       onVerdict: { [weak self] mid, spam in
                                           await self?.applyLLMTags(messageID: mid, spam: spam)
                                       })
        // Explicit, bounded action → always (re)generate, so it also refreshes existing
        // summaries (e.g. after a prompt/model change). The auto-pass still skips
        // already-reviewed mail, so this is the only path that re-summarizes.
        for (mid, file) in pairs {
            if assistantExcludedFiles([file]) { continue }   // drafts/authored mail: belt-and-braces
            if llmActivity.byMessage[mid] != nil {
                // Reviewed already (or user-decided) → refresh just the summary on
                // the existing entry. Per-message → no thread context (attribution bleed).
                if let summary = await classifier.summary(file: file, threadContext: nil) {
                    llmActivity.setSummary(messageID: mid, summary: summary)
                }
            } else {
                let context = await threadContext(forFile: file)
                if !(await skipIfRuled(file, classifier, threadContext: context)) {
                    // Never reviewed (and not trusted) → preview-review for verdict + summary.
                    _ = await classifier.classify(file: file, threadContext: context)
                }
            }
        }
        inboxVersion += 1
    }

    /// Automatically review recent inbox mail the assistant hasn't seen yet — mail
    /// that landed while the Mac was asleep, or that a failed/skipped LLM pass left
    /// behind. The durable `llm-reviewed` tag is the watermark, so this resumes
    /// exactly where it left off and never re-reviews a message. Runs in the user's
    /// configured mode (Full auto files spam for real; Confirm-first queues it). It's
    /// bounded to recent mail and a small per-pass cap so it can't stampede the model
    /// on a huge backlog — successive syncs work through it. (Older history is left
    /// for the on-demand "Scan" button.) Called after each sync's classification pass.
    func catchUpAssistant() async {
        guard llm.isConfigured, llm.spamDetection, !llmBusy else { return }
        // Busy flag BEFORE the first await — the old post-await set left a window
        // where a second entrant (previewLLM, another catch-up) could slip past
        // the guard and interleave with this pass.
        llmPreviewing = true
        defer { llmPreviewing = false }
        let inboxClause = inboxFolderClause()
        guard !inboxClause.isEmpty else { return }
        let since = Int(Date().addingTimeInterval(-30 * 24 * 3600).timeIntervalSince1970)   // last 30 days
        let window = "tag:inbox and (\(inboxClause)) and not tag:llm-reviewed and not tag:llm-error and date:@\(since)..\(assistantExclusion())"
        // Canonical message-ids, NOT files: Gmail keeps 2+ files per message
        // (INBOX + All Mail), and iterating files classified the same message once
        // per copy — a nondeterministic model then flipped its own verdict on the
        // second call, silently overwriting the first (and looking like it
        // "forgot" a correction). One id = one review.
        let unreviewed = (try? await notmuch.messageIDs(matching: window, lane: .background)) ?? []   // newest-first
        guard !unreviewed.isEmpty else { return }
        // Self-heal from the persisted verdict store first (no model calls): mail
        // that was already reviewed but lost its tags (a maildir re-download wipes
        // every notmuch tag) is re-tagged from llm-verdicts.json, not re-classified.
        var pending = await healPersistedVerdicts(unreviewed)
        guard !pending.isEmpty else { return }
        // Draw a HARD line on the backlog. Newest-first, so when the un-reviewed pile is
        // bigger than the cap (first enable, a reset, or a long sleep), only the most
        // recent `assistantBacklogCap` are ever sent to the model — everything older is
        // silently watermarked `llm-reviewed` (no model call, no verdict, no badge). This
        // is what stops the assistant from sweeping the whole history generating runaway
        // summaries/verdicts; ongoing new mail still flows through normally afterward.
        if pending.count > Self.assistantBacklogCap {
            let excessIDs = Array(pending.dropFirst(Self.assistantBacklogCap))
            for start in stride(from: 0, to: excessIDs.count, by: 200) {
                let sel = Self.idSelector(Array(excessIDs[start..<min(start + 200, excessIDs.count)]))
                try? await notmuch.tag(add: ["llm-reviewed"], matching: sel, lane: .background)   // skip, don't scan
            }
            DebugLog.log("assistant: backlog capped — watermarked \(excessIDs.count) older message(s) without scanning")
            pending = Array(pending.prefix(Self.assistantBacklogCap))
        }
        let scanIDs = Array(pending.prefix(Self.assistantPassLimit))   // process the newest up-to-25 this pass
        // If the model is unreachable, skip the whole pass — don't hammer it (or
        // spam the log with errors) every sync. We retry cleanly on the next sync.
        guard (try? await LLMClient(baseURL: llm.baseURL, model: llm.model).test()) != nil else {
            DebugLog.log("assistant: catch-up skipped — model unreachable")
            return
        }
        let pairs = Self.orderedPairs(ids: scanIDs,
                                      pairs: (try? await notmuch.firstFiles(forMessageIDs: scanIDs, lane: .background)) ?? [])
        let classifier = LLMClassifier(client: LLMClient(baseURL: llm.baseURL, model: llm.model),
                                       log: llmActivity, mode: llm.mode, corrections: llm.corrections, structuredCorrections: llm.structuredCorrections,
                                       summaries: llm.summaries, summaryClient: summaryClient,
                                       onVerdict: { [weak self] mid, spam in
                                           await self?.applyLLMTags(messageID: mid, spam: spam)
                                       })
        for (mid, file) in pairs {
            if assistantExcludedFiles([file]) { continue }   // drafts/authored mail: belt-and-braces
            // A reply summarizes to nothing without its thread ("Re: dinner" —
            // what dinner?), so every call gets earlier-thread context when there is any.
            let context = await threadContext(forFile: file)
            if await skipIfRuled(file, classifier, threadContext: context) { continue }   // trusted = metadata only
            let verdict = await classifier.classify(file: file, threadContext: context)
            // Full auto: a spam verdict is filed for real. Source .automatic so the
            // event listeners don't train on the model's own decision (feedback loop).
            if llm.mode == .fullAuto, let v = verdict, v.isSpam { markSpam(messageID: mid, source: .automatic) }
            // A clean verdict tags `llm-reviewed` via onVerdict.
            let v = llmActivity.byMessage[mid]?.verdict
            if v == "spam" || v == "ham" { continue }
            // No verdict. Distinguish a TRANSIENT outage (the Ollama box dropped mid-pass —
            // exactly what once left a call hanging ~49 min) from a real per-message failure
            // the model can't parse. If the model just went unreachable, stop and leave these
            // un-reviewed so the next sync retries them; don't poison them with `llm-error`
            // (which the catch-up query excludes forever). Only a genuine parse failure on a
            // reachable model earns `llm-error`.
            if (try? await LLMClient(baseURL: llm.baseURL, model: llm.model).test()) == nil {
                DebugLog.log("assistant: catch-up halted — model unreachable mid-pass; leaving \(mid) for retry")
                break
            }
            try? await notmuch.tag(add: ["llm-error"], matching: NotmuchClient.idTerm(mid), lane: .background)
        }
        // No trailing inboxVersion bump: a filed spam already bumps via applySpamLabel
        // (per decision), and ham/error verdicts are badge-only — they reach the list
        // through the activity log's revision → rebuildVerdicts (visible rows only).
        // The old unconditional bump made every ham-only pass — the steady-state
        // common case — re-query the whole list for tag changes it can't even show.
    }

    /// The reader's Summarize / Re-summarize: one summary call for the shown
    /// conversation's top message, with thread context, upserted into the
    /// activity log (creates a summary-only entry for pre-assistant mail).
    /// `messageIDsBeingSummarized` drives the button's spinner state.
    // Spinner state lives on llmActivity (observed only where shown) — as an
    // AppState @Published it cost two whole-window invalidations per message.
    var messageIDsBeingSummarized: Set<String> { llmActivity.summarizing }
    func resummarize(messageID id: String, from: String, subject: String) {
        guard llm.isConfigured, llm.summaries,
              !messageIDsBeingSummarized.contains(id) else { return }
        Task { await summarizeOne(messageID: id, from: from, subject: subject, withThreadContext: true) }
    }

    /// The shared single-summary core (reader button + expand backfill): one
    /// summary call with thread context, spinner state, activity-log upsert.
    /// Skips silently if this message's summary is already in flight.
    /// `withThreadContext`: true ONLY for the reader's conversation-level
    /// summary — a per-message row summary must describe one message, and
    /// thread context bleeds attribution on a small model.
    private func summarizeOne(messageID id: String, from: String, subject: String,
                              withThreadContext: Bool) async {
        guard !messageIDsBeingSummarized.contains(id) else { return }
        llmActivity.beginSummarizing(id)
        defer { llmActivity.endSummarizing(id) }
        let allFiles = (try? await notmuch.files(matching: NotmuchClient.idTerm(id))) ?? []
        guard let file = allFiles.first else { return }
        // Drafts and the user's AUTHORED mail never reach the model (ruled) —
        // this is the path that once summarized a half-written draft reply.
        // ALL files are checked: the authored evidence (a Sent/Drafts-folder
        // copy) may not be the first file. Inbound mail from the user's own
        // addresses (his infra) is NOT excluded — it carries no such evidence.
        guard !assistantExcludedFiles(allFiles) else { return }
        let classifier = LLMClassifier(client: LLMClient(baseURL: llm.baseURL, model: llm.model),
                                       log: llmActivity, summaries: true, summaryClient: summaryClient)
        let context = withThreadContext ? await threadContext(forFile: file) : nil
        guard let summary = await classifier.summary(file: file, threadContext: context) else { return }
        llmActivity.setSummary(messageID: id, summary: summary,
                               from: from, subject: subject, model: llm.effectiveSummaryModel)
    }

    /// Summarize-on-expand: opening a thread's inline preview backfills
    /// summaries for sub-messages that have none — capped to the NEWEST few
    /// and run sequentially, so expanding a 19-message thread is a handful of
    /// paced calls, not a burst at the model box. Summary-only (no verdicts,
    /// nothing filed).
    func summarizeExpandedThread(_ messages: [ParsedMessage], cap: Int = 5) {
        guard llm.isConfigured, llm.summaries else { return }
        // Drafts and the user's AUTHORED messages in the thread are skipped
        // (ruled) — the backfill once summarized a draft reply mid-composition.
        // Authored = draft/sent tag, D flag, or a Drafts/Sent-folder copy;
        // a RECEIVED message from an own address (his infra) is summarizable.
        let draftsPaths = draftsFolderPaths()
        let sentPaths = sentFolderPaths()
        let want = messages
            .sorted { $0.date > $1.date }
            .filter { !Self.isAuthoredMail(tags: $0.tags, files: $0.filenames,
                                           draftsPaths: draftsPaths, sentPaths: sentPaths) }
            .filter { llmActivity.byMessage[$0.id]?.summary == nil }
            .prefix(cap)
        guard !want.isEmpty else { return }
        Task {
            // One reachability probe for the whole batch (the per-message path
            // would otherwise retry a down box N times).
            guard (try? await LLMClient(baseURL: llm.baseURL,
                                        model: llm.effectiveSummaryModel).test()) != nil else { return }
            for m in want where llmActivity.byMessage[m.id]?.summary == nil {
                await summarizeOne(messageID: m.id, from: m.from.display, subject: m.subject,
                                   withThreadContext: false)
            }
        }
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

    /// Re-run the assistant on a single errored message (e.g. after a transient outage
    /// left it `llm-error`). Clears the error state, re-classifies, and re-tags
    /// `llm-error` only if it fails again.
    func retryAssistant(_ entry: LLMActivity) {
        guard let mid = entry.messageID, llm.isConfigured else { return }
        guard !retryingMessageIDs.contains(mid) else { return }   // already retrying — ignore re-clicks
        retryingMessageIDs.insert(mid)
        Task {
            defer { retryingMessageIDs.remove(mid) }
            try? await notmuch.tag(remove: ["llm-error"], matching: NotmuchClient.idTerm(mid))
            guard let file = (try? await notmuch.files(matching: NotmuchClient.idTerm(mid), limit: 1))?.first else { return }
            let classifier = LLMClassifier(client: LLMClient(baseURL: llm.baseURL, model: llm.model),
                                           log: llmActivity, mode: llm.mode, corrections: llm.corrections, structuredCorrections: llm.structuredCorrections,
                                           summaries: llm.summaries, summaryClient: summaryClient,
                                           onVerdict: { [weak self] mid, spam in await self?.applyLLMTags(messageID: mid, spam: spam) })
            // Same trusted-sender bypass as every pass — Retry must not be the one
            // door through which an allowlisted sender can reach the model again.
            if await skipIfRuled(file, classifier) { inboxVersion += 1; return }
            let verdict = await classifier.classify(file: file)
            if llm.mode == .fullAuto, let v = verdict, v.isSpam { markSpam(messageID: mid, source: .automatic) }
            let v = llmActivity.byMessage[mid]?.verdict
            if v != "spam" && v != "ham" {
                try? await notmuch.tag(add: ["llm-error"], matching: NotmuchClient.idTerm(mid))
            }
            inboxVersion += 1
        }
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

    /// Connection + model check for the Assistant settings screen.
    func testLLM() async -> String {
        do {
            let count = try await LLMClient(baseURL: llm.baseURL, model: llm.model).test()
            return "Connected — “\(llm.model)” is available (\(count) models installed)."
        } catch {
            return "Failed: \(error.localizedDescription)"
        }
    }

    /// Fetch the server's model list into `availableModels` for the picker.
    func syncLLMModels() async -> String {
        do {
            let models = try await LLMClient(baseURL: llm.baseURL, model: llm.model).availableModels()
            availableModels = models
            return models.isEmpty ? "No models found on the server." : "Found \(models.count) models."
        } catch {
            return "Failed: \(error.localizedDescription)"
        }
    }

    /// Excludes drafts AND the user's AUTHORED mail from every LLM pass (ruled):
    /// summarizing/classifying a message the user WROTE is nonsense at best —
    /// and the model, handed a question, will happily answer it with invented
    /// facts instead of summarizing (field case: a kayak-tour inquiry
    /// "summarized" as a $50 price quote that appears nowhere; a half-written
    /// draft apology got a summary). "Authored" is evidenced by state/location
    /// (draft/sent tags + Drafts/Sent-role folders) — NEVER by From-address:
    /// the user's infra (NAS, HA, cron) sends inbound mail from his own
    /// addresses, and a From test silently un-scanned all of it (the Synology
    /// bug). See assistantExclusionClause.
    private func assistantExclusion() -> String {
        Self.assistantExclusionClause(draftsPaths: draftsFolderPaths(),
                                      sentPaths: sentFolderPaths())
    }

    /// Per-FILE form of the assistant exclusion, for paths that start from
    /// maildir files. Pass EVERY file of the message when available — a sent
    /// Gmail message's first file can be the All Mail copy; the Sent-folder
    /// copy is the authored evidence.
    private func assistantExcludedFiles(_ files: [String]) -> Bool {
        Self.isAuthoredMail(tags: [], files: files,
                            draftsPaths: draftsFolderPaths(), sentPaths: sentFolderPaths())
    }

    /// notmuch paths of every account's drafts-role folders (Drafts, [Gmail]/Drafts, …).
    private func draftsFolderPaths() -> [String] {
        accounts.flatMap { account in
            folders(forAccountID: account.id)
                .filter { $0.common == .drafts }
                .map(\.notmuchPath)
        }
    }

    /// notmuch `folder:` clauses for every account's INBOX, OR-joined.
    private func inboxFolderClause() -> String {
        accounts.map { "folder:\"\($0.maildir)/INBOX\"" }.joined(separator: " or ")
    }

    /// notmuch paths of every account's sent-role folders ("Sent",
    /// "[Gmail]/Sent Mail", …).
    private func sentFolderPaths() -> [String] {
        accounts.flatMap { account in
            folders(forAccountID: account.id)
                .filter { $0.common == .sent }
                .map(\.notmuchPath)
        }
    }

    /// notmuch clause matching every account's sent-role folder ("Sent",
    /// "[Gmail]/Sent Mail", …). Empty when no account has synced one yet.
    func sentFolderClause() -> String {
        let paths = accounts.flatMap { account in
            folders(forAccountID: account.id)
                .filter { $0.common == .sent }
                .map(\.notmuchPath)
        }
        return paths.map { "folder:\"\($0)\"" }.joined(separator: " or ")
    }

    /// notmuch paths of every account's trash-role folders (Trash, [Gmail]/Trash, …).
    private func trashFolderPaths() -> [String] {
        accounts.flatMap { account in
            folders(forAccountID: account.id)
                .filter { $0.common == .trash }
                .map(\.notmuchPath)
        }
    }

    /// notmuch paths of every account's spam/junk-role folders (Spam, Junk, …).
    private func junkFolderPaths() -> [String] {
        accounts.flatMap { account in
            folders(forAccountID: account.id)
                .filter { $0.common == .junk }
                .map(\.notmuchPath)
        }
    }

    /// The correctness + classification pass after each reindex. Re-entrancy-guarded
    /// so overlapping index passes (the periodic one mid-sync + the final one) don't
    /// double-run it.
    private func retagAfterIndex() async {
        guard !isRetagging else { return }
        isRetagging = true
        defer { isRetagging = false }

        let inboxClause = inboxFolderClause()
        guard !inboxClause.isEmpty else { return }
        // Safety: only run the hygiene strip if the INBOX maildirs actually exist on
        // disk. A bogus clause matching nothing would make `tag:inbox and not (…)`
        // match EVERYTHING and nuke every inbox tag. (A filesystem check, not a
        // notmuch count, so spam/deleted exclusions can't skew it.)
        let fm = FileManager.default
        let inboxDirsExist = accounts.contains {
            fm.fileExists(atPath: "\(MbsyncConfig.maildirRoot)/\($0.maildir)/INBOX/cur")
        }
        guard inboxDirsExist else { DebugLog.log("spam: no INBOX maildir on disk — skipping retag"); return }
        // 1. Inbox hygiene: `inbox` only for mail physically in an INBOX folder.
        try? await notmuch.tag(remove: ["inbox"], matching: "tag:inbox and not (\(inboxClause))", lane: .background)
        // 2. Mirror the server's spam decision — once per message (the `spam-checked`
        //    marker also stops a just-rescued "Not Spam" message being re-flagged
        //    before its file relocates out of the Spam folder).
        let junk = junkFolderPaths()
        if !junk.isEmpty {
            let q = junk.map { "folder:\"\($0)\"" }.joined(separator: " or ")
            try? await notmuch.tag(add: ["spam", "spam-checked"], remove: ["inbox"],
                                   matching: "(\(q)) and not tag:spam-checked", lane: .background)
        }
        // 2.4 A completed restore self-cleans: `restore-pending` only means anything
        //     while the file still sits in a trash folder. Everywhere else it's done.
        let trashPaths = trashFolderPaths()
        if !trashPaths.isEmpty {
            let tq = trashPaths.map { "folder:\"\($0)\"" }.joined(separator: " or ")
            try? await notmuch.tag(remove: ["restore-pending"],
                                   matching: "tag:restore-pending and not (\(tq))", lane: .background)
        }
        // 2.5 Tag mail that carries attachments so the list paperclip + the Attachments
        //     filter work. `multipart/mixed` is the standard attachment container; notmuch's
        //     mimetype index makes this one fast DB op (no per-message parsing / backfill).
        try? await notmuch.tag(add: ["attachment"], matching: "mimetype:multipart/mixed and not tag:attachment", lane: .background)
        // 3. Learned classifier on new inbox arrivals.
        guard spamFilteringEnabled else { return }
        if !spamBootstrapped { await bootstrapSpamFilter(inboxClause: inboxClause) }
        guard spamBootstrapped else { return }   // don't classify on an untrained filter
        await classifyNewInbox(inboxClause: inboxClause)
        // NOTE: the LLM assistant catch-up is deliberately NOT awaited here. It's the slow
        // step (model calls), and blocking on it made newly-synced mail take ages to
        // appear. indexNewMail() kicks it off in the background AFTER it surfaces the mail
        // (bumps inboxVersion); verdict badges then fill in when the model responds.
    }

    /// One-time cold-start: train bogofilter from the user's own mail — spam from
    /// everything tagged `spam` (mirrored from the server's Spam folder just above),
    /// ham from a sample of the inbox — then mark the existing inbox "checked" so
    /// only genuinely new mail is classified afterwards.
    ///
    /// Spam is queried by `tag:spam` (NOT a folder: clause) on purpose: notmuch's
    /// `search.exclude_tags` includes `spam`, so a folder query would silently
    /// return nothing once the mirror has tagged it — explicitly naming the tag
    /// overrides the exclusion. Skips marking-bootstrapped if no spam was found yet,
    /// so a too-early run (Spam folder not synced) retries next pass.
    private func bootstrapSpamFilter(inboxClause: String) async {
        let spamFiles = (try? await notmuch.files(matching: "tag:spam", lane: .background)) ?? []
        let hamFiles = (try? await notmuch.files(matching: "(\(inboxClause)) and not tag:spam", lane: .background)) ?? []
        guard !hamFiles.isEmpty else { return }   // nothing indexed yet — wait
        await spamFilter.train(files: Array(spamFiles.prefix(5000)), asSpam: true)
        await spamFilter.train(files: Array(hamFiles.prefix(3000)), asSpam: false)
        try? await notmuch.tag(add: ["spam-checked"], matching: "tag:inbox", lane: .background)   // don't reclassify history
        spamBootstrapped = true
        DebugLog.log("spam: bootstrapped (\(min(spamFiles.count, 5000)) spam, \(min(hamFiles.count, 3000)) ham)")
    }

    /// Run bogofilter over inbox messages not yet checked; tag spam + drop inbox.
    /// Bounded per pass — new arrivals are few once bootstrapped.
    private func classifyNewInbox(inboxClause: String) async {
        let selector = "tag:inbox and not tag:spam-checked and (\(inboxClause))"
        let files = (try? await notmuch.files(matching: selector, lane: .background)) ?? []
        var spamIDs: [String] = []
        var hamIDs: [String] = []
        for path in files.prefix(500) {
            guard let mid = Self.messageID(fromFile: path) else { continue }
            if let verdict = await spamFilter.classify(file: path), verdict.isSpam {
                spamIDs.append(mid)
                DebugLog.log("spam: flagged \(mid) (\(verdict.source) \(verdict.score))")
            } else {
                hamIDs.append(mid)
            }
        }
        // Batched: one `notmuch tag` per ~200 ids instead of one per message (≈500
        // subprocesses → ≤3). Chunked to stay under the command-line length limit.
        for start in stride(from: 0, to: spamIDs.count, by: 200) {
            let sel = Self.idSelector(Array(spamIDs[start..<min(start + 200, spamIDs.count)]))
            try? await notmuch.tag(add: ["spam", "spam-checked"], remove: ["inbox"], matching: sel, lane: .background)
        }
        for start in stride(from: 0, to: hamIDs.count, by: 200) {
            let sel = Self.idSelector(Array(hamIDs[start..<min(start + 200, hamIDs.count)]))
            try? await notmuch.tag(add: ["spam-checked"], matching: sel, lane: .background)
        }
    }

    /// The header-heuristic screen behind `is:human` (see `SenderScreener`).
    /// Three verdict buckets per message: `automated` (bulk machinery headers),
    /// `known` (human-shaped AND the sender is a real correspondent — emailed /
    /// Contacts / trusted), or neither (a stranger: cold mail + uncaught junk).
    /// Incremental via the `screened` watermark, newest-first chunked backfill,
    /// header reads off the main actor, tag writes batched.
    ///
    /// Two reset triggers: a rules-version bump re-screens EVERYTHING; a change
    /// in the correspondent set re-screens only the strangers (new correspondents
    /// get promoted to `known`; automated verdicts can't change with the set).
    private func screenSenders() async {
        guard !isScreening else { return }
        // The known-check needs the correspondent set; against an unprimed store
        // it would tag the whole mailbox "stranger". Contacts load right after
        // launch — just wait for the next pass.
        guard senderRules.derivedPrimed else { return }
        isScreening = true
        defer { isScreening = false }
        let knownSenders = senderRules.all
        let overrides = senderOverrides.snapshot
        // Rule changes re-screen everything: drop the watermark (one query-based
        // tag op) and stamp the new version BEFORE the pass, so a crash mid-pass
        // just resumes instead of resetting again.
        let versionKey = "screenerRulesVersion"
        if UserDefaults.standard.integer(forKey: versionKey) != SenderScreener.rulesVersion {
            DebugLog.log("screen: rules v\(SenderScreener.rulesVersion) — rescreening index")
            try? await notmuch.tag(remove: ["screened", "automated", "known"], matching: "tag:screened", lane: .background)
            UserDefaults.standard.set(SenderScreener.rulesVersion, forKey: versionKey)
        }
        // New correspondents promote their old mail: when the set changes,
        // un-watermark just the strangers so they re-screen against it.
        // RATE-LIMITED: this re-screens EVERY stranger (~10k messages, tens of
        // seconds of notmuch traffic), and the set changes every time you email
        // someone new — two of these back-to-back is what made search feel
        // broken while testing sends. Deferred, not dropped: the stored hash
        // only advances when the un-watermark actually runs, so a gated change
        // retries after the window. New mail from a new correspondent still
        // screens correctly right away — only the retroactive promotion of
        // their OLD stranger mail waits.
        let knownHashKey = "screenerKnownSetHash"
        let rescreenAtKey = "screenerStrangerRescreenAt"
        let knownHash = Self.stableHash(of: knownSenders)
        if UserDefaults.standard.string(forKey: knownHashKey) != knownHash,
           Self.shouldRescreenStrangers(last: UserDefaults.standard.object(forKey: rescreenAtKey) as? Date) {
            try? await notmuch.tag(remove: ["screened"],
                                   matching: "tag:screened and not tag:automated and not tag:known",
                                   lane: .background)
            UserDefaults.standard.set(knownHash, forKey: knownHashKey)
            UserDefaults.standard.set(Date(), forKey: rescreenAtKey)
        }
        let chunk = 1000
        var total = 0
        defer { syncActivity.backgroundWork = nil }
        while true {
            if total >= chunk, syncActivity.backgroundWork == nil {
                syncActivity.backgroundWork = "Screening senders…"
            }
            // Identity comes from notmuch itself, NOT the raw Message-ID header:
            // for malformed headers notmuch keys the message under its own
            // synthetic id, so tagging a header-parsed id silently no-ops and the
            // message re-screens forever (~420 msgs on Matt's index did exactly
            // that). Canonical ids always round-trip through `tag`, so every
            // message screened here gains the watermark and the loop converges.
            let ids = (try? await notmuch.messageIDs(matching: "not tag:screened", limit: chunk, lane: .background)) ?? []
            guard !ids.isEmpty else { break }
            let pairs = (try? await notmuch.firstFiles(forMessageIDs: ids, lane: .background)) ?? []
            // A full chunk yielding no (id, file) pairs (show failure) would loop
            // forever on the same selector — bail and retry next sync.
            guard !pairs.isEmpty else { break }
            // Header reads happen OFF the main actor — the first-run backfill walks
            // the whole maildir and would otherwise stutter the UI for minutes.
            let (automatedIDs, knownIDs, strangerIDs) = await Task.detached(priority: .utility) {
                var automated: [String] = []
                var known: [String] = []
                var stranger: [String] = []
                for (mid, path) in pairs {
                    let verdict = SenderScreener.screen(file: path)
                    // The user's per-sender verdict beats the heuristics: forced
                    // automated whatever the headers, or forced person (which also
                    // counts as known — the point is that is:human surfaces them).
                    switch verdict.sender.flatMap({ overrides[$0] }) {
                    case .automated: automated.append(mid); continue
                    case .person:    known.append(mid); continue
                    case nil:        break
                    }
                    if verdict.automatedReason != nil {
                        automated.append(mid)
                    } else if let sender = verdict.sender, knownSenders.contains(sender) {
                        known.append(mid)
                    } else {
                        stranger.append(mid)
                    }
                }
                return (automated, known, stranger)
            }.value
            for (tags, ids) in [(["automated", "screened"], automatedIDs),
                                (["known", "screened"], knownIDs),
                                (["screened"], strangerIDs)] {
                for start in stride(from: 0, to: ids.count, by: 200) {
                    let sel = Self.idSelector(Array(ids[start..<min(start + 200, ids.count)]))
                    try? await notmuch.tag(add: tags, matching: sel, lane: .background)
                }
            }
            total += automatedIDs.count + knownIDs.count + strangerIDs.count
            if ids.count < chunk { break }
        }
        if total > 0 { DebugLog.log("screen: pass done (\(total) messages)") }
    }

    /// Record the user's screening verdict for a sender ("Treat sender as
    /// automated / as a person"; nil = back to heuristics), un-watermark that
    /// sender's mail, and re-screen so the tags catch up. The list bumps when
    /// the pass lands so an open `is:human` view updates in place.
    func setSenderOverride(_ verdict: SenderOverrideStore.Verdict?, for address: String) {
        guard senderOverrides.set(verdict, for: address) else { return }
        Task {
            // Drop the watermark for just this sender; re-verdicting mail whose
            // bucket doesn't change is idempotent, so `from:` over-matching
            // (it's a tokenized term, not an exact match) costs nothing.
            try? await notmuch.tag(remove: ["screened", "automated", "known"],
                                   matching: "from:\"\(address.lowercased())\"")
            await screenSenders()
            inboxVersion += 1
            refreshUnreadCounts()
        }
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
    /// Thread-level not-spam: rescue any spam-tagged copies AND clear an assistant flag
    /// on the inbox copy (so "Mark as not spam" works whether it's in Spam or just Flag?).
    func markNotSpam(_ t: ThreadSummary) {
        let inbox = inboxFolderClause()
        let sel = inbox.isEmpty ? "thread:\(t.threadID) and tag:spam"
                                : "thread:\(t.threadID) and ((\(inbox)) or tag:spam)"
        applySpamLabel(selector: sel, spam: false)
    }

    /// The mail-state half of a spam decision: capture the files, tag, and relocate.
    /// It does NOT call the reactions directly — it PUBLISHES a `.spamDecision`, and the
    /// listeners (training, assistant sync, future plugins) each do their own thing.
    private func applySpamLabel(selector: String, spam: Bool, reason: String? = nil, source: MailEventSource = .user) {
        Task {
            let files = await capturedFiles(matching: selector)
            // Tag immediately for instant feedback (mirrors trash/move).
            if spam {
                try? await notmuch.tag(add: ["spam", "spam-checked"], remove: ["inbox"], matching: selector)
            } else {
                try? await notmuch.tag(add: ["inbox", "spam-checked"], remove: ["spam"], matching: selector)
            }
            // A USER decision is ground truth — set the `llm-reviewed` watermark (+ verdict
            // tags) NOW, synchronously, BEFORE routeSpamFiles triggers a sync → catch-up.
            // Otherwise the catch-up can re-classify a just-rescued message before the
            // async reconcile gets around to tagging it, and re-flag your vet as spam.
            // `llm-user` marks the decision as the USER's: every automatic tag write is
            // guarded by `not tag:llm-user`, so the model can never overturn it.
            if source == .user {
                try? await notmuch.tag(add: ["llm-reviewed", "llm-user", spam ? "llm-spam" : "llm-ham"],
                                       remove: [spam ? "llm-ham" : "llm-spam"], matching: selector)
            }
            inboxVersion += 1
            let ids = files.compactMap { Self.messageID(fromFile: $0) }
            mailEvents.send(.spamDecision(messageIDs: ids, files: files, isSpam: spam, reason: reason, source: source))
            // The physical move (spam → the account's Spam folder; ham → INBOX)
            // rides the op queue: spam→not-spam on the same message nets to zero
            // network, and a triage burst costs one sync, not one per decision.
            await mailOps.enqueue(Self.intents(from: files, kind: spam ? .routeSpam : .rescueSpam))
        }
    }

    /// Reconcile the assistant's record with a user spam/not-spam decision — the user is
    /// ground truth: flip the recorded verdict, teach the model when it had disagreed,
    /// and persist the llm-* tags so list badge, activity log, and DB all agree. Invoked
    /// by the mail-event subscriber, never directly (so it runs no matter the trigger).
    private func reconcileAssistant(messageIDs ids: [String], spam: Bool, reason: String?) {
        for mid in ids {
            if let entry = llmActivity.byMessage[mid],
               (entry.verdict == "spam") != spam,        // the model had it backwards
               entry.verdict == "spam" || entry.verdict == "ham" {
                correctAssistant(entry, note: reason)    // teach it (reads the ORIGINAL verdict)
            }
            llmActivity.setUserDecision(messageID: mid, spam: spam)
            // Deciding on a message the assistant never reviewed upserts a
            // placeholder entry with no from/subject — a blank row in the
            // activity list. Backfill the headers from the message file.
            if llmActivity.byMessage[mid]?.from.isEmpty ?? false {
                Task { await backfillActivityHeaders(messageID: mid) }
            }
            Task { await applyLLMTags(messageID: mid, spam: spam, userDecided: true) }
        }
    }

    /// Fill an activity entry's empty from/subject from the message file (the
    /// `setUserDecision` placeholder path — the 0.0.39 blank-row fix).
    private func backfillActivityHeaders(messageID mid: String) async {
        guard let file = (try? await notmuch.files(matching: NotmuchClient.idTerm(mid),
                                                   limit: 1, lane: .background))?.first,
              let msg = LLMClassifier.extract(file) else { return }
        llmActivity.fillHeaders(messageID: mid, from: msg.from, subject: msg.subject)
    }

    /// Move each file to its account's Spam folder (spam) or INBOX (ham), per
    /// account, via the same Message-ID-resolved IMAP MOVE as move-to-folder.
    /// Every skip/failure is LOGGED — a silent bail here strands mail with a
    /// spam tag the server never hears about (the 2026-07-06 stuck-spam bug);
    /// `reconcileSpamRouting()` retries stranded moves after each sync.
    private func routeSpamFiles(_ files: [String], toSpam: Bool, purgeOrphans: Bool = false) async {
        var byAccount: [String: [(path: String, folder: String, messageID: String)]] = [:]
        for path in files {
            guard let (acct, folder) = Self.folderLocation(path),
                  let mid = Self.messageID(fromFile: path) else { continue }
            byAccount[acct, default: []].append((path, folder, mid))
        }
        var movedAny = false
        var orphans: [String] = []
        for (maildir, locs) in byAccount {
            guard let account = accounts.first(where: { $0.maildir == maildir }),
                  let server = mailServer(for: account) else {
                DebugLog.log("spam route skipped (\(maildir)): no matching account/server in config")
                continue
            }
            let dest = toSpam ? spamFolderName(for: account) : "INBOX"
            guard let dest, !dest.isEmpty else {
                DebugLog.log("spam route skipped (\(maildir)): no spam folder resolved")
                continue
            }
            let pending = locs.filter { $0.folder.caseInsensitiveCompare(dest) != .orderedSame }
            guard !pending.isEmpty else { continue }
            do {
                let auth = try await smtpAuth(for: account, server: server)
                let unresolved = try await IMAPClient(server: server)
                    .move(locations: pending.map { ($0.folder, $0.messageID) },
                          toMailbox: dest, username: account.username, auth: auth)
                if unresolved.count < pending.count { movedAny = true }
                // The server answered and definitively lacks these in their source
                // folder — the local files are stale ghosts (another client moved or
                // expunged the message). Only the RECONCILE lane purges: a user move
                // right after filing could still be racing the server's own move.
                if purgeOrphans {
                    orphans += Self.orphanPaths(pending: pending, unresolved: unresolved)
                }
            } catch {
                DebugLog.log("spam route failed (\(maildir)→\(dest)): \(error.localizedDescription)")
            }
        }
        if !orphans.isEmpty { await purgeOrphanFiles(orphans) }
        // Pull the server's new state only if something moved — an unconditional
        // refresh here would loop when the server is down (sync → reconcile →
        // failed move → refresh → sync → …).
        if movedAny { refreshMail() }
    }

    /// Map the mover's unresolved (folder, Message-ID) pairs back to the local
    /// file paths that produced them. Pure so tests can pin the matching.
    static func orphanPaths(pending: [(path: String, folder: String, messageID: String)],
                            unresolved: [(folder: String, messageID: String)]) -> [String] {
        let missing = Set(unresolved.map { "\($0.folder)\u{0}\($0.messageID)" })
        return pending.filter { missing.contains("\($0.folder)\u{0}\($0.messageID)") }.map(\.path)
    }

    /// Delete stale local maildir files whose server copy is confirmed gone, then
    /// reindex so the ghost leaves the list (mirrors `purgeLocalDraftFiles`).
    /// Local-only by construction: mbsync's Push Gone for a message the server
    /// already lacks is a no-op, and if the server somehow still had a copy in
    /// another folder, that folder's channel is untouched.
    private func purgeOrphanFiles(_ paths: [String]) async {
        var removed = false
        for p in paths where p.hasPrefix("\(MbsyncConfig.maildirRoot)/") {
            if (try? FileManager.default.removeItem(atPath: p)) != nil {
                removed = true
                DebugLog.log("spam reconcile: purged local orphan (no server copy in its folder): \(p)")
            }
        }
        guard removed else { return }
        try? await sync.reindex()
        await notmuch.clearThreadCache()
        inboxVersion += 1
    }

    /// Trash-direction sibling of `routeSpamFiles`: move deleted-tagged files that
    /// are still in an inbox folder to the account's Trash, and — when the server
    /// confirms it no longer holds them in their source folder — purge the stale
    /// local file so the reconcile CONVERGES instead of re-queuing every sync.
    ///
    /// This is the fix for the loop the plain queue `.trash` path can't break: that
    /// path calls `moveToTrash`, which returns only the folder name, so an already-
    /// server-trashed message (a local ghost) is invisible to it and lingers in the
    /// inbox tagged `deleted` forever. Here we resolve the trash folder, move with
    /// `move()` (which reports unresolved locations), and treat the unresolved ones —
    /// the messages the server definitively lacks in their source folder — as orphans
    /// to purge. Only the RECONCILE lane purges; a live user delete uses the queue.
    private func routeTrashFiles(_ files: [String], purgeOrphans: Bool = false) async {
        var byAccount: [String: [(path: String, folder: String, messageID: String)]] = [:]
        for path in files {
            guard let (acct, folder) = Self.folderLocation(path),
                  let mid = Self.messageID(fromFile: path) else { continue }
            byAccount[acct, default: []].append((path, folder, mid))
        }
        var movedAny = false
        var orphans: [String] = []
        for (maildir, locs) in byAccount {
            guard let account = accounts.first(where: { $0.maildir == maildir }),
                  let server = mailServer(for: account) else {
                DebugLog.log("trash route skipped (\(maildir)): no matching account/server in config")
                continue
            }
            do {
                let auth = try await smtpAuth(for: account, server: server)
                let client = IMAPClient(server: server)
                let trash = try await client.trashFolderName(trashFolder: account.folder(for: .trash),
                                                             username: account.username, auth: auth)
                // A copy already physically in Trash is where it belongs — only move
                // files that aren't in the destination folder.
                let pending = locs.filter { $0.folder.caseInsensitiveCompare(trash) != .orderedSame }
                guard !pending.isEmpty else { continue }
                let unresolved = try await client.move(locations: pending.map { ($0.folder, $0.messageID) },
                                                       toMailbox: trash, username: account.username, auth: auth)
                if unresolved.count < pending.count { movedAny = true }
                if purgeOrphans {
                    orphans += Self.orphanPaths(pending: pending, unresolved: unresolved)
                }
            } catch {
                DebugLog.log("trash route failed (\(maildir)): \(error.localizedDescription)")
            }
        }
        if !orphans.isEmpty { await purgeOrphanFiles(orphans) }
        // Pull the server's new state only if something moved — an unconditional
        // refresh would loop when the server is down (same guard as routeSpamFiles).
        if movedAny { refreshMail() }
    }

    /// Heal spam moves that never reached the server (network flap, crash, or the
    /// pre-0.0.26 silent connect hang): any message whose tags say spam but whose
    /// file still sits in an INBOX folder gets re-routed after each sync. No-ops
    /// when everything is where its tag says.
    ///
    /// Attempts are CAPPED per file per app run: a stale local file whose server
    /// copy is already gone makes the move a permanent no-op (nothing to resolve
    /// by Message-ID), and without the cap it would retry every sync forever.
    /// Transient failures still get several retries, and the counter resets on
    /// relaunch so nothing is ever permanently abandoned.
    private var spamReconcileAttempts: [String: Int] = [:]
    private static let spamReconcileMaxAttempts = 3

    func reconcileSpamRouting() async {
        let inbox = inboxFolderClause()
        guard !inbox.isEmpty else { return }
        let stuck = (try? await notmuch.files(matching: "tag:spam and (\(inbox))", lane: .background)) ?? []
        let eligible = stuck.filter { spamReconcileAttempts[$0, default: 0] < Self.spamReconcileMaxAttempts }
        guard !eligible.isEmpty else { return }
        for f in eligible { spamReconcileAttempts[f, default: 0] += 1 }
        DebugLog.log("spam reconcile: \(eligible.count) file(s) tagged spam still in INBOX — re-routing")
        await routeSpamFiles(eligible, toSpam: true, purgeOrphans: true)
    }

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

    /// Selector for user deletes the server never heard about: tagged `deleted`
    /// but the file still sits in an INBOX folder (the trash move failed or the
    /// pre-queue app died first). Naming `tag:deleted` lifts notmuch's default
    /// exclusion, same rule as the spam direction.
    static func strandedTrashSelector(inboxClause: String) -> String? {
        guard !inboxClause.isEmpty else { return nil }
        return "tag:deleted and (\(inboxClause))"
    }

    /// The fourth self-heal direction (spam, not-spam, restore, TRASH): complete
    /// deletes whose server move never landed — otherwise the mail is invisible
    /// here but sits unread on every other device forever. Runs after each OK
    /// sync via `routeTrashFiles` (NOT the queue): the queue's `.trash` executor
    /// discards `moveToTrash`'s result and so can never purge a message the server
    /// already trashed, which left such ghosts looping every sync (they re-spun the
    /// per-file attempt cap on each relaunch and never actually cleared). Routing
    /// through `routeTrashFiles` mirrors the other three reconcilers: it purges the
    /// server-confirmed orphans, so the loop CONVERGES. The attempt cap still bounds
    /// transient-failure retries within a run.
    func reconcileTrashRouting() async {
        guard let selector = Self.strandedTrashSelector(inboxClause: inboxFolderClause()) else { return }
        let stuck = (try? await notmuch.files(matching: selector, lane: .background)) ?? []
        let eligible = stuck.filter { spamReconcileAttempts[$0, default: 0] < Self.spamReconcileMaxAttempts }
        guard !eligible.isEmpty else { return }
        for f in eligible { spamReconcileAttempts[f, default: 0] += 1 }
        DebugLog.log("trash reconcile: \(eligible.count) deleted-tagged file(s) still in INBOX — completing the move")
        await routeTrashFiles(eligible, purgeOrphans: true)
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

    /// Heal undone deletes whose move out of Trash never landed (the restore can
    /// race Gmail's move visibility: SEARCH in Trash finds nothing seconds after
    /// the trash move, and the restore silently no-ops). Runs after each OK sync;
    /// shares the attempt cap; routes to INBOX (hygiene re-pins from the file's
    /// real location afterwards).
    func reconcileRestoreRouting() async {
        let trash = trashFolderPaths()
        guard let selector = Self.strandedRestoreSelector(trashPaths: trash) else { return }
        let stuck = (try? await notmuch.files(matching: selector, lane: .background)) ?? []
        let stranded = Self.junkFolderFiles(stuck, junkPaths: trash)   // generic folder-membership filter
        let eligible = stranded.filter { spamReconcileAttempts[$0, default: 0] < Self.spamReconcileMaxAttempts }
        guard !eligible.isEmpty else { return }
        for f in eligible { spamReconcileAttempts[f, default: 0] += 1 }
        DebugLog.log("restore reconcile: \(eligible.count) undone delete(s) still in Trash — re-routing to INBOX")
        await routeSpamFiles(eligible, toSpam: false, purgeOrphans: true)   // toSpam:false = dest INBOX
    }

    /// Heal not-spam rescues that never reached the server — the mirror of
    /// `reconcileSpamRouting()`, closing the gap where "Not Spam" during a
    /// network flap left the file stranded in the server's Spam folder forever
    /// (it vanished from the inbox everywhere, with no retry). Runs after each
    /// OK sync; shares the per-file attempt cap so a local orphan can't loop.
    func reconcileNotSpamRouting() async {
        let junk = junkFolderPaths()
        guard let selector = Self.strandedRescueSelector(junkPaths: junk) else { return }
        let stuck = (try? await notmuch.files(matching: selector, lane: .background)) ?? []
        let stranded = Self.junkFolderFiles(stuck, junkPaths: junk)
        let eligible = stranded.filter { spamReconcileAttempts[$0, default: 0] < Self.spamReconcileMaxAttempts }
        guard !eligible.isEmpty else { return }
        for f in eligible { spamReconcileAttempts[f, default: 0] += 1 }
        DebugLog.log("spam reconcile: \(eligible.count) rescued file(s) still in a junk folder — re-routing to INBOX")
        await routeSpamFiles(eligible, toSpam: false, purgeOrphans: true)
    }

    /// Re-run the one-time cold-start training from the user's current mail (e.g.
    /// after the Spam folder has accumulated more examples). The next index pass
    /// re-bootstraps and re-checks the inbox.
    func retrainSpamFilter() {
        spamBootstrapped = false
        Task {
            // Clear the "checked" markers FIRST, then sync (which re-bootstraps), so
            // the order is deterministic rather than racing the two notmuch writes.
            try? await notmuch.tag(remove: ["spam-checked"], matching: "tag:spam-checked")
            refreshMail()
        }
    }

    /// The account's Spam folder name (the one the server learns from). Prefers a
    /// folder named exactly "Spam", else any junk-role folder, else "Spam".
    private func spamFolderName(for account: Account) -> String? {
        let scanned = folders(forAccountID: account.id)
        if let exact = scanned.first(where: { $0.relativePath.caseInsensitiveCompare("Spam") == .orderedSame }) {
            return exact.relativePath
        }
        return scanned.first(where: { $0.common == .junk })?.relativePath ?? "Spam"
    }

    // MARK: - Undo
    //
    // The undo log records every USER-initiated reversible op (trash / archive / move /
    // mark spam / mark not-spam) as it's published on `mailEvents`, capturing the inverse:
    // the source folders (from the pre-move maildir paths) and where the op sent the mail.
    // `undo()` replays that inverse — a local notmuch re-tag plus a server move-back
    // (IMAPClient.move, resolving the live UID by Message-ID) — directly through the
    // primitives, so the undo itself never publishes a recordable event (no "redo" cruft).

    private func account(forMaildir maildir: String) -> Account? {
        accounts.first { $0.maildir == maildir }
    }

    /// Source locations from the maildir paths captured before a move.
    private static func locations(from files: [String]) -> [UndoableOperation.Location] {
        files.compactMap { path in
            guard let (acct, folder) = folderLocation(path), let mid = messageID(fromFile: path) else { return nil }
            return UndoableOperation.Location(accountMaildir: acct, sourceFolder: folder, messageID: mid)
        }
    }

    /// Resolve each account's move-back destination once, on the main actor, into a
    /// `maildir → folder` map. Keeps the `UndoableOperation.moveBacks` grouping pure (it
    /// just does dictionary lookups, no actor-isolated calls).
    private func destinationMap(for locations: [UndoableOperation.Location],
                                _ resolve: (Account) -> String?) -> [String: String] {
        var out: [String: String] = [:]
        for maildir in Set(locations.map(\.accountMaildir)) {
            if let acct = account(forMaildir: maildir), let folder = resolve(acct) { out[maildir] = folder }
        }
        return out
    }

    /// Record a trash / archive / move for undo (mail-event subscriber).
    /// A workflow firing passes its group (runID + label) so the whole batch
    /// coalesces into ONE stack entry — "Undo Workflow …" reverses it all.
    private func recordUndoable(outcome o: MailEvent.Outcome,
                                groupID: UUID? = nil, groupLabel: String? = nil) {
        let locations = Self.locations(from: o.files)
        let kind: UndoableOperation.Kind
        let moves: [UndoableOperation.MoveBack]
        var destinationName: String?
        switch o.kind {
        case .archived:
            kind = .archive; moves = []                          // tag-only — nothing to move back
        case .trashed:
            kind = .trash
            // Destination = the account's Trash, resolved when the RESTORE executes
            // (the trash move itself is queued and hasn't run yet either).
            moves = UndoableOperation.moveBacks(locations: locations) { _ in Self.resolveTrashAtExecution }
        case let .moved(destination):
            kind = .move
            destinationName = destination.split(separator: "/").last.map(String.init) ?? destination
            moves = UndoableOperation.moveBacks(locations: locations) { _ in destination }
        }
        pushUndo(UndoableOperation(id: UUID(), kind: kind, messageIDs: o.messageIDs,
                                   moves: moves, unreadMessageIDs: o.unreadMessageIDs,
                                   destinationName: destinationName,
                                   groupID: groupID, groupLabel: groupLabel))
    }

    /// Record a mark-spam / mark-not-spam for undo. The op moved the mail to Spam (spam)
    /// or INBOX (not-spam); undo moves it back to where it came from and flips the tags.
    private func recordUndoableSpam(messageIDs ids: [String], files: [String], isSpam: Bool,
                                    groupID: UUID? = nil, groupLabel: String? = nil) {
        let locations = Self.locations(from: files)
        let dest = isSpam
            ? destinationMap(for: locations) { self.spamFolderName(for: $0) }
            : Dictionary(uniqueKeysWithValues: Set(locations.map(\.accountMaildir)).map { ($0, "INBOX") })
        let moves = UndoableOperation.moveBacks(locations: locations) { dest[$0] }
        // The senders this decision RULED (the mail-event subscriber writes the
        // sender rule from the same event) — captured so ⌘Z retracts the rule
        // along with the move; a mis-click must not leave a permanent
        // auto-filing rule behind.
        let ruled = Array(Set(files.compactMap { MailSender.address(file: $0) }))
        pushUndo(UndoableOperation(id: UUID(), kind: isSpam ? .markSpam : .markNotSpam,
                                   messageIDs: ids, moves: moves, unreadMessageIDs: [], destinationName: nil,
                                   groupID: groupID, groupLabel: groupLabel, ruledSenders: ruled))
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
        Task { for o in ops { await applyInverse(o) } }
    }

    /// Apply an op's inverse: restore the local tags (instant) and replay the server
    /// move-back, then un-strike the assistant log. Reuses the verified IMAP move path
    /// via `serverMoveBack`; never republishes a `mailEvent`, so it isn't re-recorded.
    private func applyInverse(_ op: UndoableOperation) async {
        guard !op.messageIDs.isEmpty else { return }
        let sel = Self.idSelector(op.messageIDs)
        switch op.kind {
        case .trash:
            // `restore-pending` = the server still owes this move OUT of Trash. The
            // post-sync reconcile re-routes any file still in a trash folder with
            // this tag (the restore can race Gmail's own move visibility and
            // silently no-op — field case 2026-07-07); hygiene clears the tag the
            // moment the file lands outside Trash.
            try? await notmuch.tag(add: ["inbox", "restore-pending"], remove: ["deleted"], matching: sel)
            // Restore unread ONLY where it was unread — a read message comes back read.
            if !op.unreadMessageIDs.isEmpty {
                try? await notmuch.tag(add: ["unread"], matching: Self.idSelector(op.unreadMessageIDs))
            }
            inboxVersion += 1
            // Restore rides the queue: if the trash move is still PENDING there,
            // the pair cancels and the network never hears about either.
            await mailOps.enqueue(op.moves.flatMap { m in
                m.messageIDs.map { MailIntent(accountMaildir: m.accountMaildir, messageID: $0,
                                              sourceFolder: m.from, kind: .restoreFromTrash(to: m.to)) }
            })
        case .archive:
            try? await notmuch.tag(add: ["inbox"], matching: sel)
            inboxVersion += 1
        case .move:
            // The drain sync after the move-back relocates the file; inbox hygiene
            // (retagAfterIndex) then re-pins `inbox` from its new physical location,
            // so a folder→folder move undoes correctly too.
            await mailOps.enqueue(op.moves.flatMap { m in
                m.messageIDs.map { MailIntent(accountMaildir: m.accountMaildir, messageID: $0,
                                              sourceFolder: m.from, kind: .moveBack(from: m.from, to: m.to)) }
            })
        case .markSpam:                                          // undo mark-spam → not spam
            try? await notmuch.tag(add: ["inbox", "spam-checked"], remove: ["spam"], matching: sel)
            inboxVersion += 1
            // rescueSpam is routeSpam's inverse — cancels a still-pending filing.
            await mailOps.enqueue(op.moves.flatMap { m in
                m.messageIDs.map { MailIntent(accountMaildir: m.accountMaildir, messageID: $0,
                                              sourceFolder: m.from, kind: .rescueSpam) }
            })
            retractRules(op, isSpam: true)
        case .markNotSpam:                                       // undo mark-not-spam → spam
            try? await notmuch.tag(add: ["spam", "spam-checked"], remove: ["inbox"], matching: sel)
            inboxVersion += 1
            await mailOps.enqueue(op.moves.flatMap { m in
                m.messageIDs.map { MailIntent(accountMaildir: m.accountMaildir, messageID: $0,
                                              sourceFolder: m.from, kind: .routeSpam) }
            })
            retractRules(op, isSpam: false)
        }
        llmActivity.clearOutcome(op.messageIDs)
        mailEvents.send(.undone(messageIDs: op.messageIDs))
    }

    /// Undo's rule retraction: remove the sender rules this decision wrote —
    /// only while they still say what the decision said (an explicit later
    /// re-ruling in Settings survives the undo of the older gesture).
    private func retractRules(_ op: UndoableOperation, isSpam: Bool) {
        let toRetract = op.ruledSenders.filter { senderRules.rule(for: $0)?.isSpam == isSpam }
        guard !toRetract.isEmpty else { return }
        toRetract.forEach { senderRules.removeRule($0) }
        rebuildSpamFilter()
    }

    func setFlag(_ on: Bool, messageID id: String)   { applyTags(add: on ? ["flagged"] : [], remove: on ? [] : ["flagged"], to: selector(message: id)) }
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
        guard syncStatus != .syncing else { return }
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

    func newDraft() {
        stashCurrent()
        let account = sendingAccount
        composeDraft = ComposeDraft(body: DraftBody.newMessage(signature: signatureBody(for: account)),
                                    fromAddress: account?.address)
    }

    /// Start a new message addressed to one person (contact-card action).
    func composeNew(to recipient: EmailAddress) {
        stashCurrent()
        let account = sendingAccount
        composeDraft = ComposeDraft(to: [recipient],
                                    body: DraftBody.newMessage(signature: signatureBody(for: account)),
                                    fromAddress: account?.address)
    }

    /// System `mailto:` open (Vireo as the default email client) → a pre-filled
    /// compose. Ignored with no account (composing without a sender is undefined)
    /// or mid-onboarding — a first-run user clicking a mail link elsewhere
    /// shouldn't have a compose slab shoved over the wizard.
    func openMailto(_ url: URL) {
        guard let mailto = MailtoURL(url), !accounts.isEmpty, !showOnboarding else { return }
        stashCurrent()
        let account = sendingAccount
        // DraftBody applies the editor's own body attributes to the prefill (a
        // bare NSAttributedString renders default-BLACK ink, unreadable in dark
        // mode) and appends the account's signature below it.
        let body = DraftBody.newMessage(signature: signatureBody(for: account), prefill: mailto.body)
        composeDraft = ComposeDraft(
            to: mailto.to.map { EmailAddress(name: nil, address: $0) },
            cc: mailto.cc.map { EmailAddress(name: nil, address: $0) },
            bcc: mailto.bcc.map { EmailAddress(name: nil, address: $0) },
            subject: mailto.subject,
            body: body,
            fromAddress: account?.address)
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
    func noteSubscription(_ m: ParsedMessage) {
        guard let info = m.unsubscribe else { return }
        let key = m.from.address.lowercased()
        guard !key.isEmpty else { return }
        subscriptions.record(Subscription(id: key, senderName: m.from.name ?? m.from.address,
                                          senderEmail: m.from.address, info: info,
                                          lastSubject: m.subject, lastSeen: m.date))
    }

    /// Unsubscribe from a list: prefer RFC 8058 one-click (a silent POST), else open
    /// the https page in the browser, else open a pre-filled unsubscribe email the
    /// user sends. Marks the subscription handled either way.
    func unsubscribe(_ info: UnsubscribeInfo, from sender: EmailAddress) {
        if info.oneClick, let s = info.httpURL, let url = URL(string: s) {
            Task {
                var req = URLRequest(url: url)
                req.httpMethod = "POST"
                req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
                req.httpBody = Data("List-Unsubscribe=One-Click".utf8)
                _ = try? await URLSession.shared.data(for: req)
            }
        } else if let s = info.httpURL, let url = URL(string: s) {
            NSWorkspace.shared.open(url)   // open the page; the user confirms there
        } else if let mailto = info.mailto {
            stashCurrent()
            composeDraft = ComposeDraft(to: [EmailAddress(name: nil, address: mailto)],
                                        subject: info.mailtoSubject ?? "unsubscribe",
                                        fromAddress: sendingAccount?.address)
        }
        subscriptions.markUnsubscribed(sender.address.lowercased())
    }

    // MARK: - Contact cards

    /// macOS Contacts enrichment for contact cards. Lazy: only touched (and only
    /// prompts for access) when a card is actually opened.
    let systemContacts = SystemContacts()

    /// Merge our harvested baseline (always present) with macOS Contacts details
    /// (when the person is in the address book and access is granted).
    func contactDetails(for address: EmailAddress) async -> ContactDetails {
        let addr = address.address
        let harvested = contacts.first { $0.address.lowercased() == addr.lowercased() }
        var details = ContactDetails(
            address: addr,
            displayName: address.name ?? harvested?.name ?? addr,
            organization: nil,
            phones: [],
            emails: [addr],
            imageData: nil,
            messageCount: harvested?.seenCount,
            lastSeen: harvested?.lastSeen,
            systemIdentifier: nil)

        if let sys = await systemContacts.contact(for: addr) {
            if let n = sys.fullName { details.displayName = n }
            details.organization = sys.organization
            details.phones = sys.phones.filter { !$0.number.isEmpty }
            details.imageData = sys.imageData
            details.systemIdentifier = sys.identifier
            // Primary address first, then any others from the card, de-duped.
            var seen = Set([addr.lowercased()])
            for e in sys.emails where seen.insert(e.lowercased()).inserted { details.emails.append(e) }
        }
        return details
    }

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

        composeDraft = ComposeDraft(
            to: to,
            cc: cc,
            subject: subject,
            body: DraftBody.replyOrForward(signature: signatureBody(for: fromAccount),
                                           quote: quotedHeader(for: m)),
            fromAddress: fromAccount?.address,
            inReplyTo: m.id,
            references: m.references.isEmpty ? [m.id] : m.references + [m.id])
    }

    func forward(_ m: ParsedMessage) {
        stashCurrent()
        let account = sendingAccount
        let subject = m.subject.lowercased().hasPrefix("fwd:") ? m.subject : "Fwd: \(m.subject)"
        let draft = ComposeDraft(subject: subject,
                                 body: DraftBody.replyOrForward(signature: signatureBody(for: account),
                                                                quote: quotedHeader(for: m)),
                                 fromAddress: account?.address)
        composeDraft = draft
        // A forward carries the original's file attachments (inline images the
        // quoted body renders are already excluded from `attachments`). Bytes
        // load async via notmuch; the draft is a reference type, so the chips
        // appear as they land — same staging as a manual attach.
        guard !m.attachments.isEmpty else { return }
        Task {
            let attachments = await Self.forwardedAttachments(of: m) { id, part in
                try await notmuch.attachmentData(messageID: id, partID: part)
            }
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
        composeDraft = DraftOpener.compose(
            from: m,
            headers: headers,
            accounts: accounts,
            accountMaildir: file.flatMap(Self.folderLocation)?.accountMaildir,
            defaultAccount: sendingAccount)
        return nil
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
    @Published var windowedDrafts: [UUID: ComposeDraft] = [:]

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
        draftStore.delete(draft.id)     // sent or discarded → drop the saved copy
        serverDeleteDraft(draft)        // …and the server copy, if it was synced there
        purgeLocalDraftFiles(messageID: Self.draftMessageID(for: draft))   // …and any already-synced maildir copies, NOW
        supersedeOrigin(of: draft)      // …and the foreign original it was opened from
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

    private func draftAccount(for draft: ComposeDraft) -> Account? {
        accounts.first { $0.id == draft.fromAddress } ?? sendingAccount
    }
    /// A stable Message-ID per draft, so re-saving replaces the server copy (no dupes).
    static func draftMessageID(for draft: ComposeDraft) -> String {
        "draft-\(draft.id.uuidString)@vireo.local"
    }

    /// Push (or replace) the draft on the account's server Drafts folder. Best-effort and
    /// off the send path — drafts already autosave locally; this adds cross-client sync.
    private func serverSaveDraft(_ draft: ComposeDraft) {
        guard !draft.isEmpty, let account = draftAccount(for: draft),
              let server = mailServer(for: account) else { return }
        let mid = Self.draftMessageID(for: draft)
        let (html, inline) = RichTextSerializer.htmlWithInline(from: draft.body)
        let outgoing = Mailer.Outgoing(
            from: EmailAddress(name: account.outgoingName, address: account.address),
            to: draft.to, cc: draft.cc, subject: draft.subject,
            html: html, plain: RichTextSerializer.plain(from: draft.body),
            inReplyTo: draft.inReplyTo, references: draft.references,
            attachments: draft.attachments.map { .init(filename: $0.filename, mimeType: $0.mimeType, data: $0.data) },
            inlineImages: inline.map { .init(cid: $0.cid, mimeType: $0.mimeType, data: $0.data) },
            messageID: mid)
        Task {
            guard let auth = try? await smtpAuth(for: account, server: server) else { return }
            let raw = await mailer.rfc822(outgoing)
            do {
                try await IMAPClient(server: server)
                    .saveToDrafts(rfc822: raw, messageID: mid, folder: account.folder(for: .drafts),
                                  username: account.username, auth: auth)
                // Our copy is on the server — retire the foreign original this
                // session was opened from, or the Drafts folder shows both.
                supersedeOrigin(of: draft)
            } catch { DebugLog.log("save-to-Drafts failed: \(error.localizedDescription)") }
        }
    }

    /// Remove the foreign draft original a compose session was opened from
    /// (see `ComposeDraft.Origin`) — server copy and already-synced maildir
    /// files. Runs after the first successful re-save under our own id, and
    /// again from `discard` (send/discard) in case that save never happened
    /// (offline minimize, send straight from the composer). Clearing `origin`
    /// first makes it idempotent.
    private func supersedeOrigin(of draft: ComposeDraft) {
        guard let origin = draft.origin else { return }
        draft.origin = nil
        let account = accounts.first { $0.id == origin.accountAddress } ?? draftAccount(for: draft)
        if let account, let server = mailServer(for: account) {
            Task {
                guard let auth = try? await smtpAuth(for: account, server: server) else { return }
                try? await IMAPClient(server: server)
                    .deleteDraft(messageID: origin.messageID, folder: account.folder(for: .drafts),
                                 username: account.username, auth: auth)
            }
        }
        purgeLocalDraftFiles(messageID: origin.messageID)
    }

    /// Remove the draft's server copy (it was sent or discarded). No-op if never synced.
    private func serverDeleteDraft(_ draft: ComposeDraft) {
        guard let account = draftAccount(for: draft), let server = mailServer(for: account) else { return }
        let mid = Self.draftMessageID(for: draft)
        Task {
            guard let auth = try? await smtpAuth(for: account, server: server) else { return }
            try? await IMAPClient(server: server)
                .deleteDraft(messageID: mid, folder: account.folder(for: .drafts),
                             username: account.username, auth: auth)
        }
    }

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
            existing.info = sub.info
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

    func markUnsubscribed(_ key: String) {
        guard var s = items[key.lowercased()] else { return }
        s.unsubscribed = true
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
