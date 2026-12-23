import SwiftUI
import Combine
import AppKit
import CryptoKit
import UniformTypeIdentifiers

/// The View panel's "Show Only" quick filters. Most compile to a notmuch
/// query term; `threads` — conversations with MORE THAN ONE message — is
/// filtered client-side. It never groups or ungroups the list (the list is
/// always one row per conversation); it only hides single-message ones.
///
/// `rawValue` is the stable identity (panel row id, accessibility id
/// `list.viewMenu.<rawValue lowercased>`); on-screen words come from `title`
/// and `chipName`, so a rename never moves an id a UI test pins.
enum ListFilter: String, CaseIterable, Hashable, Identifiable {
    case unread = "Unread"
    case flagged = "Flagged"
    case attachments = "Attachments"
    case threads = "Threads"

    var id: String { rawValue }

    /// The panel row / tooltip / empty-state name. `threads` says what it
    /// filters on ("Threads" alone read as a grouping switch).
    var title: String {
        switch self {
        case .threads: return "Multiple-message threads"
        default:       return rawValue
        }
    }

    /// The View chip's short form ("Unread · Multi-message") — the chip sits
    /// beside the search field and can't carry the full title.
    var chipName: String {
        switch self {
        case .threads: return "Multi-message"
        default:       return title
        }
    }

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
    /// A PERMANENT delete (BACKUPS.md §2.3) — mail is gone forever, not just
    /// moved to Trash (`.outcome(.trashed)` is reversible and must NOT tombstone,
    /// or Fallen would be blind to a message still sitting safely in Trash).
    /// Fired at the point of IRREVERSIBLE intent (Empty Folder, Delete Folder,
    /// Delete Account), `messageIDs` captured BEFORE the server call/file
    /// removal that makes them ungettable, so the tombstone writer can record
    /// "the user deleted this on purpose" before the Fallen reconcile ever
    /// has to guess.
    case purged(messageIDs: [String], reason: String, source: MailEventSource)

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
            /// A label was APPLIED (0.0.74) — additive: the message did not
            /// leave anywhere. `label` is the folder's relativePath.
            case labeled(label: String)
            /// A label was REMOVED — one copy expunged, the rest untouched.
            ///
            /// `movedTo` is set when that label held the message's ONLY copy:
            /// expunging it would have destroyed the mail, so the op became a
            /// MOVE to the account's archive instead. The label still comes
            /// off (the file leaves that folder); the message survives.
            case unlabeled(label: String, movedTo: String?)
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
            case .archived:  return "Archived"
            case .trashed:   return "Deleted"
            case .moved:     return "Moved"
            case .labeled:   return "Added to folder"
            case .unlabeled: return "Removed from folder"
            }
        }

        /// Does this outcome mean "the user dealt with this message"?
        ///
        /// Archive, trash, move and labelling do — the assistant log strikes
        /// its verdict through. REMOVING a label does not: the message is
        /// still sitting wherever it was, now with one fewer label, and
        /// striking it would claim a disposition the user never made.
        /// Consumers ask this instead of branching on the kind themselves.
        var strikesActivityLog: Bool {
            if case .unlabeled = kind { return false }
            return true
        }

        /// Did the message LEAVE the view it was acted on from?
        ///
        /// `ListEventVeil` hides a row on every outcome by its original design
        /// ("a message left the inbox another way"). Applying a label is
        /// additive, so a labelled row must stay put — without this the message
        /// would vanish from the inbox the moment it was labelled.
        /// Removing a label only empties the view when the view IS that label.
        func removesRow(fromFolderPath path: String?) -> Bool {
            switch kind {
            case .archived, .trashed, .moved: return true
            case .labeled:                    return false
            case .unlabeled(let label, _):
                guard let path else { return false }
                return path.hasSuffix("/\(label)") || path == label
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
    /// Discarded drafts whose server copy may still exist (see DraftTombstones).
    /// Written here on discard; OutboxEngine guards saves against it and its
    /// post-sync reconcile retires each entry once the server has heard the delete.
    let draftTombstones = DraftTombstones()
    let signatureStore = SignatureStore()
    let templateStore = TemplateStore()
    /// The mailing-list library (0.0.69) — named recipient groups. Its own
    /// engine per doctrine; views observe it via `.environmentObject`.
    private(set) lazy var mailingLists = MailingListStore()
    let sync = MbsyncRunner()
    let mailer = Mailer()
    let oauth = OAuthService()
    /// The Vault's sidecar index (BACKUPS.md §2.1) — inode/id+sha → vault-path
    /// maps, in Application Support, never inside `~/Mail`.
    let vaultStore = VaultStore()

    // Configuration (source of truth = config.json; secrets in Keychain).
    @Published var servers: [MailServer] = []
    @Published var accounts: [Account] = []
    /// Address of the account new messages send from (nil → first account).
    @Published var defaultAccount: String?
    @Published var groups: [MailGroup] = []
    @Published var savedSearches: [SavedSearch] = []
    /// Sidebar Nest groups (visual grouping only; membership = each nest's
    /// `group` field). Justified on the root: it's a config-store array like
    /// `groups`/`templateFolderOrder` — the config store IS AppState's domain,
    /// and extensions can't add stored properties. Intents live in
    /// AppState+NestGroups.swift.
    @Published var nestGroups: [NestGroup] = []
    /// The NESTS section's unified top-level display order — mixed
    /// "saved:<uuid>" / "nestgroup:<name>" ids, so groups interleave among
    /// loose nests. Justified on the root exactly like `nestGroups` /
    /// `templateFolderOrder`: a config-store display-order array (extensions
    /// can't add stored properties). Always read through
    /// `nestSidebarDisplayOrder`, which reconciles it against the live
    /// nests/groups. Intents live in AppState+NestGroups.swift.
    @Published var nestSidebarOrder: [String] = []
    /// The signature library (Settings ▸ Signatures). Metadata {id, name}
    /// persists in config.json; rich bodies are keyed-archive files
    /// (`SignatureStore`), hydrated here on load. Accounts reference by id.
    @Published var signatures: [Signature] = []
    /// Compose templates (Settings ▸ Templates, 0.0.55) — the Signature split:
    /// {id, name} metadata in config.json, rich bodies via `TemplateStore`,
    /// inserted in the composer through the slash menu.
    @Published var templates: [Template] = []
    /// Template-folder display order (config-persisted; unlisted folders
    /// append alphabetically — see `templateFolders`).
    @Published var templateFolderOrder: [String] = []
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
    // The type is spelled out because `afterSync` below refers back to
    // `syncEngine`: inferring it would be a circular reference.
    private(set) lazy var syncEngine: SyncEngine = SyncEngine(runner: sync, hooks: .init(
        configuration: { [weak self] in
            guard let self else { return ([], []) }
            return (self.resolvedServers, self.accounts)
        },
        prepareCredentials: { [weak self] servers, accounts in
            try await self?.prepareCredentialFiles(accounts: accounts, servers: servers)
        },
        vaultPass: { [weak self] accounts in
            guard let self else { return }
            await self.vaultKeeper.vault(accounts: accounts)
            // The folder cache is COLD on a launch's first pass — role paths
            // came back empty, the snapshot below wiped itself, and the first
            // sync of the day (the one carrying Gmail's overnight 30-day
            // purges) turned routine Trash purges into Fallen (2026-08-10,
            // the 22). Warm it here: this is the background sync pass, not
            // launch, so the 2026-07-08 never-block-launch rule doesn't
            // apply — and the snapshot's correctness depends on these paths.
            for account in accounts {
                await self.folderStore.warmFolderCacheIfCold(for: account)
            }
            // Same pre-mbsync window, same reason: capture what's condemned
            // (sitting in Trash/Spam) BEFORE this pass's expunges make the
            // folder unknowable. See FallenEngine.snapshotCondemned.
            await self.fallenEngine.snapshotCondemned(trashPaths: self.folderStore.trashFolderPaths(),
                                                      junkPaths: self.folderStore.junkFolderPaths())
            // One-shot backfill: clear Fallen entries the pre-2026-07-27 rule
            // logged for routine Trash/Spam purges. Self-guards after the first
            // call, so this is a no-op on every later pass.
            await self.fallenEngine.retireCondemnedFallen(trashPaths: self.folderStore.trashFolderPaths(),
                                                          junkPaths: self.folderStore.junkFolderPaths())
        },
        indexNewMail: { [weak self] in await self?.indexNewMail() },
        afterSync: { [weak self] scopedPass, syncedOK in
            guard let self else { return }
            // Each finished step tells the stall watchdog the cascade is
            // alive (SyncEngine.noteCascadeProgress): it measures the gap
            // since the last one, so a cascade that is long because it has a
            // lot to do is never reported as stuck. A NEW awaited step here
            // must be followed by `step()` too.
            let step = { self.syncEngine.noteCascadeProgress() }
            // Second Vault pass ("catch files that arrived in the same tick",
            // BACKUPS.md §2.1) — runs on EVERY pass (not gated by scopedPass,
            // same cadence as the routing reconciles below), right after the
            // final indexNewMail() call inside runOnce has already run.
            await self.vaultKeeper.vault(accounts: self.accounts)
            step()
            // Periodic maintenance rides only the FULL pass (the timer's
            // cadence): the contacts top-up is date-gated anyway, and the
            // subscription reconcile opens an LSUB connection per account —
            // per-doorbell that's pure network waste. The routing reconciles
            // run after EVERY pass: they finish owed server work the
            // just-completed mbsync run may have exposed.
            if !scopedPass {
                let maintenance = Signposts.begin("after-sync maintenance")   // #13 attribution
                defer { Signposts.end(maintenance) }
                self.refreshContactsAfterSync()   // date-scoped top-up (full rescan at most daily)
                self.reconcileSubscriptions()     // sidebar auto-matches server subscriptions (LSUB)
                // Arm arrival notifications at the first full sync's settle point
                // (see arrivalFireFloorRevision): captured HERE, after this pass's
                // final indexNewMail, so every backfilled message is at or below
                // the floor and can never banner — only mail arriving after it does.
                if self.arrivalFireFloorRevision == nil,
                   let rev = (try? await self.notmuch.databaseRevision()) ?? nil {
                    self.arrivalFireFloorRevision = rev.revision
                    DebugLog.log("arrival notifications armed at revision \(rev.revision)")
                    // The workflow engine's settle rides the same moment but is
                    // PERSISTED (WorkflowStateStore): a first-ever download or an
                    // open account-add backfill window settles here — marks
                    // fast-forwarded, then stamped — after which arrival windows
                    // come from each workflow's persisted mark alone, across
                    // relaunches (the 0.0.64 offline-gap fix). On a routine
                    // relaunch this is a no-op and the catch-up tick fires on
                    // mail that arrived while Vireo was closed.
                    if !self.workflowState.hasSettled(dbUUID: rev.uuid)
                        || self.workflowState.isBackfillSettling {
                        self.workflowState.recordSettle(dbUUID: rev.uuid, revision: rev.revision)
                        DebugLog.log("workflow arrivals settled at revision \(rev.revision)")
                    }
                }
            }
            let reconciles = Signposts.begin("after-sync reconciles")   // #13 attribution
            defer { Signposts.end(reconciles) }
            await self.reconcileSpamRouting()    // retry spam moves that never reached the server
            step()
            await self.reconcileNotSpamRouting() // …and stranded not-spam rescues, the other direction
            step()
            await self.reconcileRestoreRouting() // …and undone deletes still stuck in Trash
            step()
            await self.reconcileTrashRouting()   // …and deletes the server never heard about
            step()
            await self.retryStrandedMoves(syncedOK: syncedOK) // …and parked folder moves, once their account answers again
            step()
            // Age out any label overlay entry that outlived its op, so a
            // crashed or abandoned change can't leave a chip on screen forever.
            self.membershipOverlay.settleAfterSync()
            await self.outbox.reconcileDiscardedDrafts() // …and discarded drafts the server kept
            step()
            // Runs LAST (BACKUPS.md §2.2): a message mid-transit between
            // Trash/Spam/Inbox this same sync must resolve via the four
            // reconciles above FIRST, so it isn't falsely flagged vault-only.
            await self.fallenEngine.reconcile()
            step()
            // Retention sweep (BACKUPS.md §2.5): AFTER the Fallen reconcile —
            // this tick's vault-only arrivals must be settled (tagged or
            // condemned-skipped) before the sweep looks at anything. Full
            // passes only; self-gates to at-most-daily (the ContactStore
            // date-gate precedent) and to "no restore running".
            if !scopedPass {
                await self.vaultRetentionSweeper.sweepIfDue()
            }
        }))
    var syncActivity: SyncActivity { syncEngine.activity }

    // IMAP IDLE (instant new mail) — the "doorbell" engine. Owns its own
    // connections and state (DESIGN.md "AppState stays spare"; nothing here is
    // observed). Both sync hooks forward to SyncEngine entry points on the
    // SAME serialized chain as the auto-sync timer — ARCHITECTURE.md ("Rules
    // for new features" #3) rules that syncs belong to the timer, the ↻
    // button, the queue's drain: IDLE joins that list as a peer of the timer,
    // never as a private sync path. The normal doorbell payload is a SCOPED
    // pass (`mbsync <channel>:INBOX` for the one ringing account — the push
    // names exactly that account's INBOX, so walking every channel × folder
    // was pure overhead); a multi-account ring burst promotes to one full
    // refresh (see IdleEngine.fullSyncPromotionThreshold).
    private(set) lazy var idleEngine = IdleEngine(hooks: .init(
        configuration: { [weak self] in
            guard let self else { return ([], []) }
            return (self.resolvedServers, self.accounts)
        },
        auth: { [weak self] account, server in
            guard let self else { throw OutboxEngine.AuthError.noServer }
            return try await self.smtpAuth(for: account, server: server)
        },
        requestScopedSync: { [weak self] account in self?.syncEngine.syncScoped(account: account) },
        requestFullSync: { [weak self] in self?.syncEngine.refresh() }))

    /// The list signals — `inboxVersion` (bump → message list reloads, triage
    /// OR new mail) and `mailArrived` (bump ONLY when sync indexes new mail, so
    /// the list tells "new mail" from "you triaged") — live on their own
    /// object (#13): a per-sync bump re-renders the three views that read
    /// them, not every AppState observer. These are plain forwarders, NOT
    /// published here; views observe `mailTicker`.
    let mailTicker = MailTicker()
    var inboxVersion: Int {
        get { mailTicker.inboxVersion }
        set { mailTicker.inboxVersion = newValue }
    }
    var mailArrived: Int {
        get { mailTicker.mailArrived }
        set { mailTicker.mailArrived = newValue }
    }

    // Selection / navigation. sidebarSelection is a typed route (SidebarRoute:
    // a built-in, an account, a folder, a nest …) → mapped to a query. Persisted
    // as the route's wire string (same key, same strings as the String? era), so
    // the selected account/folder/nest survives a relaunch (a stale id — a
    // deleted folder or nest — falls back to inbox via query(for:)).
    // Selecting a saved search loads its definition into the search bar
    // (Datadog "current view" model); leaving one clears the bar.
    @Published var sidebarSelection: SidebarRoute? =
        SidebarRoute.restored(from: AppDefaults.store.string(forKey: "sidebarSelection")) {
        didSet {
            AppDefaults.store.set(sidebarSelection?.rawString, forKey: "sidebarSelection")
            guard oldValue != sidebarSelection else { return }
            if let sel = sidebarSelection,
               let saved = savedSearches.first(where: { $0.route == sel }) {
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

    /// Message-selection state (selected rows, sub-message focus, reveal/advance
    /// ticks) lives on its own ObservableObject — SelectionModel — because it
    /// churns on every click and arrow-key step (see the model's doc). Views
    /// that REACT to selection observe the model; the non-published forwarders
    /// below keep pull readers (verbs, oracle inputs, export/reply) unchanged.
    let selection = SelectionModel()

    /// ⌘F find-in-message state (bar visibility, query, match counts) — its
    /// own ObservableObject on the SelectionModel pattern: the query churns
    /// per keystroke and must invalidate only the find bar's observers, never
    /// every AppState observer in the window. Held here (not @Published) so
    /// the Edit ▸ Find menu commands and the reader's dismissal hooks can
    /// reach it; the bar observes it via its own environmentObject.
    let readerFind = ReaderFindModel()

    /// Forwarder — multi-selection of thread rows (⌘-click, ⇧-click, ⌘A).
    /// Drives the list highlight and bulk triage. NOT @Published here on
    /// purpose: selection churn must invalidate only the model's observers,
    /// never every AppState observer in the window.
    var selectedMessageIDs: Set<Message.ID> {
        get { selection.selectedMessageIDs }
        set { selection.selectedMessageIDs = newValue }
    }

    /// The single open message — the reader opens one only when exactly one row
    /// is selected. Setting it replaces the whole selection (keeps existing
    /// single-selection call sites working).
    var selectedMessageID: Message.ID? {
        get { selection.selectedMessageID }
        set { selection.selectedMessageID = newValue }
    }

    /// Forwarder — a specific message *within* the open thread to view on its
    /// own (see SelectionModel.focusedMessageID).
    var focusedMessageID: Message.ID? {
        get { selection.focusedMessageID }
        set { selection.focusedMessageID = newValue }
    }

    /// Make `messageID` the active message of its thread `top` — the reader
    /// jumps to it in the whole conversation — keeping the parent thread row
    /// selected (the list draws it as the conversation, the child as active).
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
        let stable = QueryBuilder.stableQueryText(text)
        guard stable != debouncedSearchText else { searchDebounce?.cancel(); return }
        searchDebounce?.cancel()
        searchDebounce = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.searchDebounceInterval * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.debouncedSearchText = stable
        }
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
    @Published var sortNewestFirst = (AppDefaults.store.object(forKey: "sortNewestFirst") as? Bool ?? true) {
        didSet { AppDefaults.store.set(sortNewestFirst, forKey: "sortNewestFirst") }
    }

    /// Drives the "Add Account" sheet (from the sidebar menu or the empty state).
    @Published var presentAddAccount = false

    // First-run onboarding wizard (full-window overlay in RootView). Set in init()
    // from the completed flag + accounts; Help ▸ Setup Wizard… re-opens it.
    private static let onboardingCompletedKey = "onboardingCompleted"
    @Published var showOnboarding = false

    /// Wizard finished or was skipped ("Set up later") — never auto-show again.
    func completeOnboarding() {
        AppDefaults.store.set(true, forKey: Self.onboardingCompletedKey)
        showOnboarding = false
    }

    /// Launch splash (LaunchOverlay): covers the window from launch until the first
    /// message-list load commits — see `dismissLaunchOverlayWhenReady()`.
    @Published var showLaunchOverlay = true
    private let launchedAt = Date()
    /// Launch work the first paint doesn't need waits here until the first
    /// list page is on screen (#24) — see `FirstPaintGate`. Not published:
    /// nothing renders from it.
    let firstPaintGate: FirstPaintGate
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
        openFirstPaintGate()
        let minShow: TimeInterval = 2.4   // full draw (1.6s) + a hold beat; tune here
        let shownAt = launchOverlayShownAt ?? launchedAt
        let remaining = max(0, minShow - Date().timeIntervalSince(shownAt))
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
            showLaunchOverlay = false
        }
    }

    /// The first list page is committed — or the splash stopped waiting (no
    /// accounts, the hard timeout): open the first-paint gate once that frame
    /// is on screen, and log when, so a launch reads in one line.
    private func openFirstPaintGate() {
        guard !firstPaintGate.isOpen else { return }
        firstPaintGate.onOpen = { held in
            DebugLog.info(LaunchLog.firstPaint(atMs: LaunchLog.millisecondsSinceProcessStart(),
                                               heldTasks: held))
        }
        firstPaintGate.openAfterNextFrame()
    }

    /// Compose/draft state (open panel draft, minimized pills, windowed
    /// drafts) lives on its own ObservableObject — ComposeModel — because
    /// reopening a minimized draft measured 500–620ms of main-thread block:
    /// it was `@Published` here and every AppState observer in the window
    /// (message list, search bar overflow menu, reader menus) re-evaluated
    /// for a change none of them show (see the model's doc). Views that
    /// REACT to compose state observe the model directly; the non-published
    /// forwarders below keep pull readers (menu checks, MCPTools,
    /// OutboxEngine, UnsubscribeEngine) unchanged.
    let compose = ComposeModel()

    /// Forwarder — the compose draft currently shown in the panel (nil =
    /// panel closed). NOT @Published here on purpose (see `compose` above).
    var composeDraft: ComposeDraft? {
        get { compose.composeDraft }
        set { compose.composeDraft = newValue }
    }
    /// Forwarder — drafts the user minimized (see ComposeModel.minimizedDrafts).
    var minimizedDrafts: [ComposeDraft] {
        get { compose.minimizedDrafts }
        set { compose.minimizedDrafts = newValue }
    }
    /// Sends held for the undo window, oldest first (see `queueSend`). Each shows
    /// as a "Sending — Undo" toast at the bottom of the window.
    @Published var pendingSends: [PendingSend] = []

    /// The Send Later booking ceremony (STYLEGUIDE ▸ Toasts): shown for ~2.5s
    /// after `scheduleSend`. Root-level `@Published` justified (DESIGN.md
    /// "AppState stays spare"): the composer closes at booking, so the
    /// ceremony must outlive the view that caused it — the same cross-window
    /// overlay shape as `pendingSends`, with no engine to own it.
    struct ScheduledToast: Identifiable, Equatable {
        let id: UUID
        let fireDate: Date
    }
    @Published var scheduledToast: ScheduledToast?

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
            // FolderStore speaks folder ids (the route wire form) — decode at the boundary.
            remapSelection: { [weak self] from, to in
                guard let self, self.sidebarSelection?.rawString == from else { return }
                self.sidebarSelection = to.flatMap(SidebarRoute.init(rawString:)) ?? .inbox
            },
            publishPurge: { [weak self] ids, reason in
                self?.mailEvents.send(.purged(messageIDs: ids, reason: reason, source: .user))
            },
            rekeyExternalPaths: { [weak self] accountID, accountMaildir, old, new in
                guard let self else { return }
                // Role overrides ("which folder is Sent") pointing inside the
                // renamed subtree.
                if let i = self.accounts.firstIndex(where: { $0.id == accountID }),
                   let roles = self.accounts[i].folderRoles, !roles.isEmpty {
                    let rekeyed = roles.mapValues { MailIntent.rekeyedPath($0, from: old, to: new) ?? $0 }
                    if rekeyed != roles {
                        self.accounts[i].folderRoles = rekeyed
                        self.saveConfig()
                    }
                }
                // Parked retries — otherwise one re-creates the old folder.
                self.moveRetries.rekey(accountMaildir: accountMaildir, from: old, to: new)
            }))
    @Published var showHiddenFolders = false

    /// The app's internal event stream (see `MailEvent`). Operations publish here;
    /// layers/plugins subscribe in `subscribeToMailEvents()`. Public so a future plugin
    /// host could expose it.
    let mailEvents = PassthroughSubject<MailEvent, Never>()
    private var eventCancellables = Set<AnyCancellable>()

    /// Undo bookkeeping (stack + toast) lives on its own ObservableObject —
    /// UndoModel — because it churns on every reversible op (see the model's
    /// doc). Views that react observe the model (Edit ▸ Undo, the list toast);
    /// these non-published forwarders keep pull readers unchanged. The undo()
    /// INTENT stays here: it consults pendingSends and applies inverses.
    let undoModel = UndoModel()
    /// Forwarder — the stack of reversible ops (most recent last).
    var undoStack: [UndoableOperation] { undoModel.stack }
    /// Forwarder — the list's "· Undo" toast.
    var undoToast: UndoableOperation? {
        get { undoModel.toast }
        set { undoModel.toast = newValue }
    }
    var canUndo: Bool { undoModel.canUndo || canUndoSend }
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
            refreshMail: { [weak self] in self?.refreshMail() },
            enqueueIntents: { [weak self] in await self?.mailOps.enqueue($0) }))
    var spamFilter: SpamFilter { spamPipeline.spamFilter }
    let senderOverrides = SenderOverrideStore()
    /// Per-sender FLOCK rulings — "mail from this address is always kind X" (the kind
    /// analog of senderRules). Set by the "Change Flock ▸ … · Always file here" correction.
    let senderKinds = SenderKindStore()
    /// Reader view-state memory: per-thread within the session, per-sender as
    /// an explicit standing rule (see ReaderViewMemoryStore).
    let readerViewMemory = ReaderViewMemoryStore()
    @Published var spamFilteringEnabled = (AppDefaults.store.object(forKey: "spamFilteringEnabled") as? Bool ?? true) {
        didSet { AppDefaults.store.set(spamFilteringEnabled, forKey: "spamFilteringEnabled") }
    }

    /// The Vault on/off toggle (BACKUPS.md §2.1, "Default ON") — mirrors
    /// `spamFilteringEnabled` exactly: a `UserDefaults`-backed `@Published` a
    /// background engine (`VaultKeeper`) reads via a `Hooks` closure, not by
    /// reaching into AppState directly.
    @Published var vaultEnabled = (AppDefaults.store.object(forKey: VaultKeeper.enabledKey) as? Bool ?? true) {
        didSet { AppDefaults.store.set(vaultEnabled, forKey: VaultKeeper.enabledKey) }
    }

    /// Vault retention horizon in YEARS, 0 = keep forever (BACKUPS.md §2.5,
    /// default) — clones `vaultEnabled`'s shape exactly: a `UserDefaults`-
    /// backed `@Published` the Settings ▸ Backups picker binds and a
    /// background engine (`VaultRetentionSweeper`) reads via a Hooks closure,
    /// never by reaching into AppState. Justified on the root for the same
    /// reason as `vaultEnabled`: it is user configuration a Settings pane
    /// must observe and bind, not derived state. (`integer(forKey:)` returns
    /// 0 when unset — Keep Forever out of the box.)
    @Published var vaultRetentionYears = AppDefaults.store.integer(forKey: VaultRetentionSweeper.retentionYearsKey) {
        didSet { AppDefaults.store.set(vaultRetentionYears, forKey: VaultRetentionSweeper.retentionYearsKey) }
    }

    /// The Vault link pass (Phase A / Stage 1): pre-mbsync + post-index
    /// hardlink passes wired via `syncEngine`'s Hooks below. Not observable —
    /// its output is files on disk + sidecar rows, nothing views render (yet —
    /// Stage 3 adds Settings-pane stats).
    private(set) lazy var vaultKeeper = VaultKeeper(
        store: vaultStore,
        hooks: .init(vaultEnabled: { [weak self] in self?.vaultEnabled ?? true }))

    /// Reconcile → Fallen (BACKUPS.md §2.2/§2.3/§2.4, Phase A / Stage 2+3):
    /// the candidate-sweep pass that tags vault-only mail `vireo::fallen`
    /// (or honors a tombstone), run at the end of `afterSync` below, plus the
    /// Stage-3 Restore to Inbox / Delete Forever verbs the sidebar nest and
    /// message-action surfaces call.
    /// Inbox adoption: a new FILE joining an already-indexed message gets no
    /// `new.tags` from notmuch, so a known message arriving in an INBOX (the
    /// send-to-yourself-across-accounts case) never surfaced. This pass adopts
    /// fresh INBOX copies after each reindex — see InboxAdoptionEngine's doc
    /// for the three guards that keep archived mail archived.
    private(set) lazy var inboxAdoption = InboxAdoptionEngine(
        notmuch: notmuch,
        hooks: .init(inboxFolderClause: { [weak self] in self?.folderStore.inboxFolderClause() ?? "" }))

    private(set) lazy var writingStyle = WritingStyleEngine(
        notmuch: notmuch, config: { [weak self] in self?.llm ?? .default })

    private(set) lazy var fallenEngine = FallenEngine(
        notmuch: notmuch, vaultStore: vaultStore,
        hooks: .init(accounts: { [weak self] in self?.accounts ?? [] },
                     bumpInboxVersion: { [weak self] in self?.inboxVersion += 1 },
                     reconcileIndex: { [weak self] in await self?.reconcileIndex() },
                     reindexOnly: { [weak self] in await self?.reindexOnly() },
                     notifyOpFailed: { [weak self] in self?.undoModel.showNotice($0) },
                     restoreProgress: { [weak self] p in
                         self?.syncActivity.restore = p.map { .init(done: $0.done, total: $0.total) }
                     },
                     promptRestoreDestination: { [weak self] count in
                         self?.fallenDestinationPrompt = .init(count: count)
                     }))

    /// Vault retention pruning (BACKUPS.md §2.5, Phase B): the at-most-daily
    /// sweep that ages out INVISIBLE vault-only copies (condemned aged-out +
    /// retired pre-rule mail — never Fallen-tagged, never restore-queued)
    /// once `vaultRetentionYears` is finite, plus the always-on zero-file
    /// sidecar-row GC. Wired at the end of `afterSync`'s full pass below.
    private(set) lazy var vaultRetentionSweeper = VaultRetentionSweeper(
        notmuch: notmuch, vaultStore: vaultStore,
        hooks: .init(isRestoreRunning: { [weak self] in self?.fallenEngine.isRestoreRunning ?? false },
                     reindexOnly: { [weak self] in await self?.reindexOnly() },
                     reconcileIndex: { [weak self] in await self?.reconcileIndex() },
                     retentionYears: { [weak self] in self?.vaultRetentionYears ?? 0 }))

    /// The orphaned-restore destination picker's payload (BACKUPS.md §2.4,
    /// ruled 2026-07-24): N fallen messages belong to accounts no longer
    /// configured and the user must choose which account adopts them. UI
    /// presentation state in the `presentAddAccount`/`showOnboarding` mold —
    /// justified as @Published because a confirmationDialog somewhere in the
    /// window must observe it; the durable truth (WHICH ids) stays in the
    /// vault sidecar's restore_queue, so this is display-only.
    struct FallenDestinationPrompt: Identifiable, Equatable {
        let id = UUID()
        let count: Int
    }
    @Published var fallenDestinationPrompt: FallenDestinationPrompt?

    /// The picker's answer/cancel (see FallenEngine.retryOrphanedRestores /
    /// cancelOrphanedRestores for semantics).
    func retryOrphanedRestores(into account: Account) {
        fallenDestinationPrompt = nil
        Task { await self.fallenEngine.retryOrphanedRestores(destMaildir: account.maildir) }
    }
    func cancelOrphanedRestores() {
        fallenDestinationPrompt = nil
        Task { await self.fallenEngine.cancelOrphanedRestores() }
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
    /// Seeded in `init` from the one launch read of config.json (#24).
    @Published var llm: LLMConfig {
        didSet { saveConfig(); rebuildSpamFilter() }
    }
    let llmActivity = LLMActivityLog()
    // The MCP server (agents connect to Vireo) — opt-in, loopback-only. The
    // config drives the listener directly: toggling in Settings (or the JSON
    // editor) starts/stops it live.
    /// Seeded in `init` from the one launch read of config.json (#24).
    @Published var mcpConfig: MCPConfig {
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
    /// Seeded in `init` from the one launch read of config.json (#24).
    @Published var diagnostics: DiagnosticsConfig {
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
                "view": self.sidebarSelection?.rawString ?? "none",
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
    /// Audit log of abuse reports sent (0.0.57) — read by the report sheet
    /// ("you've reported this sender before") and Settings ▸ Subscriptions.
    let abuseReports = AbuseReportStore()
    /// The user's RSVP per calendar invite (keyed by invite UID) — its own
    /// ObservableObject so only the reader's invite bar observes the churn,
    /// never the root store. See `rsvp(_:to:in:)`.
    let calendarRSVPs = CalendarRSVPStore()
    /// The assistant's LLM orchestration (decomposition cut #2): busy flags,
    /// retry spinners, model list, and every model-driving pass live on the
    /// engine. Views observe it directly (`.environmentObject(state.assistant)`).
    private(set) lazy var assistant = AssistantEngine(
        notmuch: notmuch, llmActivity: llmActivity, senderRules: senderRules,
        senderKinds: senderKinds, folders: folderStore,
        hooks: .init(
            llm: { [weak self] in self?.llm ?? .default },
            setLLM: { [weak self] in self?.llm = $0 },   // didSet persists + rebuilds the pipeline
            isExplicitSearch: { [weak self] in self?.isExplicitSearch ?? false },
            markSpam: { [weak self] mid, reason, source in
                self?.markSpam(messageID: mid, reason: reason, source: source)
            },
            bumpInboxVersion: { [weak self] in self?.inboxVersion += 1 }))
    /// Whether the Assistant panel is open (persisted across launches).
    @Published var showAssistantDrawer = AppDefaults.store.bool(forKey: "showAssistantDrawer") {
        didSet { AppDefaults.store.set(showAssistantDrawer, forKey: "showAssistantDrawer") }
    }
    /// Deep-link into Settings: set before opening the settings window to land on a
    /// specific pane (SettingsView consumes and clears it).
    @Published var requestedSettingsTab: SettingsView.Tab? = nil
    /// Deep-link one level further: the workflow Settings ▸ Workflows should
    /// select on arrival (the "Create Workflow from Search/Nest" paths).
    @Published var requestedWorkflowID: UUID? = nil
    /// Deep-link into the assistant panel: land on a specific pane next time it
    /// shows (AssistantPanel consumes and clears it) — e.g. Settings ▸
    /// Workflows' "View all activity" jumping to the Workflow activity tab, or
    /// the reader banner's pop-out landing on that message's review detail.
    @Published var requestedAssistantPane: AssistantPaneRequest? = nil

    /// `firstPaintGate`: injectable so the perf tier can build an owner-shaped
    /// AppState (launch work held) inside the test host, where the default
    /// gate is open.
    init(firstPaintGate: FirstPaintGate? = nil) {
        self.firstPaintGate = firstPaintGate ?? .forCurrentLaunch()
        // ONE read of config.json for the whole launch (#24). The three
        // published settings below used to self-initialize with their own
        // `ConfigFile.load()` each, and `loadConfig` read it a fourth time —
        // four whole-file reads + decodes on main before the first frame.
        let launchConfig = ConfigFile.load()
        _llm = Published(initialValue: launchConfig.llm ?? .default)
        _mcpConfig = Published(initialValue: launchConfig.mcp ?? .default)
        _diagnostics = Published(initialValue: launchConfig.diagnostics ?? .default)
        // Debounce live typing into the query layer. Synchronous didSet hook:
        // programmatic setters rely on schedule-then-commitSearchTextNow ordering.
        searchField.onChange = { [weak self] text in self?.scheduleSearchDebounce(for: text) }
        // ComposeModel's own didSet hook — replaces the autosave observe call
        // that used to live directly in composeDraft's/windowedDrafts' didSet
        // before that state moved off AppState (see ComposeModel).
        compose.onDraftSet = { [weak self] d in self?.observeDraftForAutosave(d) }
        // A clean install has no notmuch config, so the very first list query (and every
        // command after) would fail until a sync wrote one. Ensure it up front.
        BundledTools.ensureNotmuchConfig()
        loadConfig(launchConfig); rebuildSpamFilter()   // folder order/hidden load in FolderStore.init
        // The contacts warm start (cache decode, a ~20k-row merge and its
        // publish, the address book) feeds autocomplete and screening, not
        // the first page — it waits for the first paint (#24).
        self.firstPaintGate.whenOpen { [weak self] in self?.loadContacts() }
        subscribeToMailEvents()

        // Launch lands on the unified view, not the persisted selection (Matt's
        // ruling, 2026-07-29): restoring a nest or account row the user can't
        // immediately spot reads as "I'm seeing everything" when they're not.
        // Mid-session persistence stays — the didSet still writes, so in-app
        // navigation state survives everything short of a relaunch.
        sidebarSelection = accounts.count > 1
            ? .groupFolder(.inbox, group: Self.allAccountsName)
            : .inbox

        // First-run wizard: fresh installs (no accounts, never completed) get the
        // guided setup. Existing users are backfilled so the wizard never appears
        // for them — not even if they later delete all accounts.
        let onboardingCompleted = AppDefaults.store.bool(forKey: Self.onboardingCompletedKey)
        showOnboarding = OnboardingFlow.shouldShow(accountsEmpty: accounts.isEmpty,
                                                   completed: onboardingCompleted)
        if !accounts.isEmpty && !onboardingCompleted {
            AppDefaults.store.set(true, forKey: Self.onboardingCompletedKey)
        }

        // Build the label index once at launch. The steady-state trigger is a
        // CHANGED reindex, and a quiet startup reports none — without this the
        // list would show no label pills until the next message arrived.
        // Background lane — and held until the first page is on screen (#24):
        // its main-actor fold and publish re-render every row's pills.
        if !accounts.isEmpty {
            self.firstPaintGate.whenOpen { [weak self] in self?.membershipIndex.refresh() }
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
            case let .spamDecision(ids, files, isSpam, reason, source):
                if source == .user {
                    self.assistant.reconcileAssistant(messageIDs: ids, spam: isSpam, reason: reason)
                    // Not Spam: re-review the rescued mail on the trusted path so it earns
                    // a Flock (kind). Uses the event's captured (pre-move) files — the id
                    // lookup raced the rescue move and came back empty.
                    if !isSpam { Task { await self.assistant.reviewMessages(ids: ids, files: files) } }
                }
            case let .outcome(o):
                // Ask the outcome, don't branch on the kind: REMOVING a label
                // isn't a disposition — the message is still where it was, just
                // with one fewer label — so it must not strike the verdict.
                guard o.strikesActivityLog else { break }
                self.llmActivity.note(messageIDs: Set(o.messageIDs), outcome: o.label)
            case .undone:
                break   // applyInverse un-strikes the activity log itself (clearOutcome)
            case .purged:
                break   // a permanent delete has no activity-log strike to make
            }
        }.store(in: &eventCancellables)

        // Tombstones (BACKUPS.md §2.3): a PERMANENT delete writes an intent
        // record so the Fallen reconcile can tell "the user deleted this"
        // from "the server lost this" — just another sink, never called
        // directly from the operation that publishes.
        mailEvents.sink { [weak self] event in
            guard case let .purged(ids, reason, _) = event, !ids.isEmpty, let self else { return }
            Task { try? await self.vaultStore.writeTombstones(ids, reason: reason) }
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
                if !Contact.isRealName(out[i].name, for: key), Contact.isRealName(a.name, for: key) {
                    out[i].name = a.name; changed = true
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

    /// `preloaded`: the launch's single config read (init passes it); nil
    /// reads config.json now.
    // main-actor I/O: launch config read — first paint needs accounts; ordered behind pending saves.
    func loadConfig(_ preloaded: MailConfig? = nil) {
        let configURL = ConfigFile.url
        let existed = StoreWriter.shared.readSynchronously { FileManager.default.fileExists(atPath: configURL.path) }
        let cfg = preloaded ?? ConfigFile.load()
        let hadBuiltinServer = cfg.servers.contains { MailServer.isBuiltinName($0.name) }
        servers = cfg.servers.filter { !MailServer.isBuiltinName($0.name) }   // iCloud/Yahoo/AOL are implicit built-ins
        accounts = cfg.accounts
        // Gmail stopped being an implicit built-in once Vireo stopped shipping a
        // Google OAuth client: the client a user registers themselves has to
        // persist somewhere editable. Accounts written before that cite "Gmail"
        // with nothing stored, so materialize the prefill for them — sync keeps
        // resolving and the server shows up in Settings ▸ Servers ready to take
        // their credentials. Never overwrites an already-stored Gmail (that one
        // carries the credentials).
        let gmailMigrated = Self.materializedGmailServer(into: &servers, accounts: accounts)
        groups = cfg.groups
        savedSearches = cfg.savedSearches
        // Adopt orphan memberships (a hand-edited nest naming a group with no
        // entry) so every grouped nest actually renders — the templateFolders
        // adopt-and-append idiom.
        nestGroups = Self.adoptedNestGroups(cfg.nestGroups, members: cfg.savedSearches)
        // Reconcile the unified NESTS order against what actually exists — a
        // config without the key (or with stale ids) renders exactly as the
        // old two-strip layout did: loose nests first, then groups.
        nestSidebarOrder = Self.mergedNestSidebarOrder(cfg.nestSidebarOrder,
                                                       nests: savedSearches, groups: nestGroups)
        signatures = hydratedSignatures(cfg.signatures)
        templates = hydratedTemplates(cfg.templates)
        templateFolderOrder = cfg.templateFolderOrder
        // §8: fold any stored NotificationPipelines into workflows (once). The
        // save below drops `pipelines` from config.json, so this is idempotent;
        // migrated enabled pipelines stay enabled and prime silently on the
        // first engine tick (no retroactive storm).
        let pipelineMigration = PipelineWorkflowMigration.migrate(pipelines: cfg.pipelines,
                                                                  into: cfg.workflows)
        // New-mail notifications are OFF by default: FirstRunSeed is now a
        // deliberate no-op (a first-time account add otherwise bannered years
        // of backfilled mail — field report 2026-08-06). The user opts in via
        // onboarding (toggle defaults off) or the Settings starter. The `!existed`
        // save below still writes config.json as the once-ever first-run gate.
        // See FirstRunSeed.
        workflows = FirstRunSeed.seed(workflows: pipelineMigration.workflows,
                                      configExisted: existed).workflows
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
        // Pre-uuid configs mint nest identities at decode — persist them now,
        // or the sidebar ids (and any persisted selection) change every launch.
        let mintedNestUUIDs = savedSearches.contains(where: \.uuidWasMinted)
        if !existed || hadBuiltinServer || gmailMigrated || migration.changed || pipelineMigration.changed || mintedNestUUIDs { saveConfig() }   // materialize seed / drop stored built-ins / materialize Gmail / drop legacy signatures / fold pipelines into workflows / persist minted nest uuids
        // A restored nest selection must re-activate: the property initializer
        // (UserDefaults) doesn't fire didSet, and the nests weren't loaded yet
        // anyway. A selection stored by a pre-uuid Vireo is name-keyed
        // (`.saved(<Name>)`) — remap it onto the nest's uuid route (the
        // purgatory→fallen shape). A nest that no longer exists falls back to
        // the inbox.
        if let sel = sidebarSelection, case .saved = sel {
            if let saved = sel.resolvedNest(in: savedSearches) {
                if sidebarSelection != saved.route {
                    sidebarSelection = saved.route   // didSet re-persists + loads the nest
                } else {
                    loadSavedSearch(saved)   // equal value: didSet won't fire — activate directly
                }
            } else {
                sidebarSelection = .inbox
            }
        }
        // mcpConfig self-initialized from disk (like `llm`); the listener still
        // needs a kick — property init can't touch self. Only the store's owner
        // binds it: the XCTest host loaded the developer's REAL config and would
        // otherwise grab their MCP port beside the running app (LaunchPlan).
        // Bound once the first page is on screen (#24): the bind (and, with
        // auth on, a Keychain read for the token) is not first-paint work.
        if LaunchPlan.current.startsMCPListener {
            firstPaintGate.whenOpen { [weak self] in self?.bindMCPListenerAtLaunch() }
        }
        installInvasiveContextProvider()
    }

    /// The launch-time listener kick, run when the first-paint gate opens.
    /// A Settings change while the gate was closed may already have bound
    /// it — then the current config IS the previous one, and nothing rebinds.
    private func bindMCPListenerAtLaunch() {
        applyMCPServerState(previous: mcpServer.isRunning ? mcpConfig : nil)
    }

    private var currentConfig: MailConfig {
        MailConfig(servers: servers, accounts: accounts, groups: groups,
                   savedSearches: savedSearches, nestGroups: nestGroups,
                   // Serialize the RECONCILED order — config.json always
                   // carries the full explicit sequence, never stale ids.
                   nestSidebarOrder: nestSidebarDisplayOrder,
                   signatures: signatures,
                   templates: templates, templateFolderOrder: templateFolderOrder,
                   pipelines: [],   // §8: pipelines now live in `workflows` (marked .pipeline)
                   workflows: workflows,
                   authorizedWebhookHosts: authorizedWebhookHosts,
                   defaultAccount: defaultAccount, llm: llm,
                   mcp: mcpConfig, diagnostics: diagnostics)
    }

    func saveConfig() {
        ConfigFile.save(currentConfig)
        // Accounts/servers may have changed — the IDLE engine reconciles its
        // live sessions (fingerprint diff; no-op when nothing connection-
        // relevant moved, and inert until startAutoSync started it).
        idleEngine.accountsChanged()
    }

    var configJSON: String { ConfigFile.jsonString(currentConfig) }

    /// Power-user path: replace the whole config from edited JSON, then persist.
    func applyJSON(_ json: String) throws {
        let cfg = try ConfigFile.parse(json)
        servers = cfg.servers
        accounts = cfg.accounts
        groups = cfg.groups
        savedSearches = cfg.savedSearches
        nestGroups = Self.adoptedNestGroups(cfg.nestGroups, members: cfg.savedSearches)
        nestSidebarOrder = Self.mergedNestSidebarOrder(cfg.nestSidebarOrder,
                                                       nests: savedSearches, groups: nestGroups)
        signatures = hydratedSignatures(cfg.signatures)
        templates = hydratedTemplates(cfg.templates)
        templateFolderOrder = cfg.templateFolderOrder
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

    /// The macOS Local Network privacy-gate hint, shared by the server + account
    /// save paths (both open the setting and re-offer Save Anyway).
    private static let localNetworkHint =
        " It's on your local network — opening System Settings ▸ Privacy & Security ▸ Local Network; enable Vireo there, then Save Anyway."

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
                    ? Self.localNetworkHint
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
        if replacingID == nil {
            // A newly-added account backfills its whole history: re-arm the
            // arrival floor so that download can never banner (it re-settles when
            // this sync completes — see arrivalFireFloorRevision), and open the
            // PERSISTED workflow backfill window so the same download can never
            // fire workflows — even if the app quits mid-download and the rest
            // of the history streams in on a later launch.
            arrivalFireFloorRevision = nil
            workflowState.beginBackfillWindow()
            refreshMail()                          // pull mail right after adding an account
        }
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
        let hint = localNetwork ? Self.localNetworkHint : ""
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
        // The decision lives on LaunchPlan (test host → nothing starts).
        guard LaunchPlan.current.startsBackgroundWork else { return }
        // `--smoke` boots the real app to introspect its menus/windows, then exits in
        // ~2s (see SmokeTest). It must NOT sync the user's live accounts underneath.
        if SmokeTest.isActive { return }
        autoSyncStarted = true
        // Sync, IDLE, the timers and the catch-up passes all wait for the
        // first list page (#24): they started from this `.task` — before the
        // list's first query — and the first sync's 24 mbsync channels and
        // IDLE connects ran alongside the first render.
        firstPaintGate.whenOpen { [weak self] in self?.startBackgroundLaunchWork() }
    }

    /// The launch orchestration `startAutoSync` arms, run when the first
    /// page is on screen.
    private func startBackgroundLaunchWork() {
        dockBadge.start()               // unread count on the Dock icon (Settings ▸ Notifications)
        restoreDrafts()                 // bring back any drafts left from last session
        syncEngine.refresh()            // first sync as soon as the client opens
        syncEngine.startTimer()
        idleEngine.start()              // IMAP IDLE doorbell — a peer of the timer, requesting
                                        // syncs through the same serialized chain (see IdleEngine)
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
        // Finish a bulk Fallen restore the last session didn't (BACKUPS.md
        // §2.4's "safe to quit mid-way"). Detached so a 100k-message DR restore
        // can't hold up launch, and behind the same test/`--smoke` guards above.
        Task { await fallenEngine.resumePendingRestore() }
        reminderCount = reminders.reminderMessageIDs.count
        reminders.$items
            .receive(on: DispatchQueue.main)
            .sink { [weak self] items in
                let count = items.filter { $0.kind == .reminder }.count
                if let self, self.reminderCount != count { self.reminderCount = count }
            }
            .store(in: &eventCancellables)
        // Scheduled-send count mirror (the reminderCount pattern): the sidebar
        // observes AppState, not the engine — equality-guarded, low-frequency.
        scheduledSendCount = scheduledSends.drafts.count
        scheduledSends.$drafts
            .receive(on: DispatchQueue.main)
            .sink { [weak self] drafts in
                if let self, self.scheduledSendCount != drafts.count {
                    self.scheduledSendCount = drafts.count
                }
            }
            .store(in: &eventCancellables)
    }
    private var reminderTimer: Timer?

    /// React to the user changing the sync interval in Settings (forwarded —
    /// the timer and its tests/`--smoke` no-op guard live on the engine).
    func rescheduleAutoSync() { syncEngine.rescheduleTimer() }

    /// Settings ▸ Advanced flipped "Instant new mail (IMAP IDLE)" (forwarded —
    /// the engine owns the sessions and reads the @AppStorage pref itself).
    func idleSettingChanged() { idleEngine.settingChanged() }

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
    // 1.5s (design review, 0.0.76: the "Saving…" caption should promptly
    // resolve to "Saved" rather than sit in an indeterminate state) — was 2s.
    private static let draftAutosaveDebounce: TimeInterval = 1.5

#if DEBUG
    /// Test hook: drop every live autosave subscription and the backstop timer.
    ///
    /// A debounced save fires 1.5s after an edit — long after a test's
    /// `tearDown` has restored `BundledTools.supportDirectoryOverride` to nil.
    /// The write then resolves against the REAL Application Support directory
    /// and drops a stray draft in the maintainer's own Drafts folder; a full
    /// suite run reliably left one titled "Edited after pop-out" (owner report,
    /// 2026-09-18). Any test that puts a draft on an AppState must call this
    /// before it clears the override.
    func cancelDraftAutosavesForTesting() {
        draftAutosaves.removeAll()
        draftSaveTimer?.invalidate()
        draftSaveTimer = nil
    }
#endif

    func observeDraftForAutosave(_ draft: ComposeDraft) {
        guard draftAutosaves[draft.id] == nil else { return }
        draftAutosaves[draft.id] = draft.objectWillChange
            .debounce(for: .seconds(Self.draftAutosaveDebounce), scheduler: DispatchQueue.main)
            .sink { [weak self, weak draft] _ in
                guard let draft else { return }
                // 0.0.76: the composer's "Saved to Drafts" caption
                // (ComposeSaveStatusModel) is driven off this attempt, not a
                // new AppState @Published — a plain notification, same
                // shape as the Telemetry crash flag.
                guard !draft.isEmpty else {
                    NotificationCenter.default.post(name: .composeDraftDidSave, object: nil,
                                                    userInfo: ["draftID": draft.id, "empty": true])
                    return
                }
                // The write lands on the store writer's queue (#21); the
                // caption updates when it has actually succeeded or failed.
                let id = draft.id
                self?.draftStore.save(draft) { ok in
                    NotificationCenter.default.post(name: .composeDraftDidSave, object: nil,
                                                    userInfo: ["draftID": id, "success": ok, "date": Date()])
                }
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
        let all = draftStore.loadAll()
        let restored = all.filter { d in
            d.scheduledAt == nil && !minimizedDrafts.contains { $0.id == d.id } && !d.isEmpty
        }
        minimizedDrafts.append(contentsOf: restored)
        // Scheduled sends route to their engine, never the pill tray: launch
        // catch-up fires anything that came due while the app was closed
        // (always sends — Apple Mail parity, Matt's ruling 2026-07-30), the
        // rest re-arm their wakes. Only ever called from startAutoSync, so
        // the engine's timers sit behind the XCTest/--smoke guards.
        scheduledSends.start(with: all.filter { $0.scheduledAt != nil })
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
        // Quiet pass — `notmuch new` reported nothing at all (see
        // MbsyncRunner.isQuietPass, which pins notmuch's exact wording) — skips the
        // whole refresh cascade: no cache clear, no full list re-query, no sidebar
        // folder rescan + unread recount. Steady-state syncs with no new mail otherwise
        // churned every observer for nothing. On error, assume changed (a spurious
        // refresh is safe; a skipped real one is not).
        let changed = (try? await sync.reindex()) ?? true
        // Hygiene runs EVERY pass, not only on changed reindexes: a server-side
        // move (a phone delete) lands in one sync, and if that pass's tag write
        // fails or races, gating on `changed` left the stale inbox row until the
        // next NEW mail arrived — half an hour, in the 2026-07-22 field find.
        // Idempotent + indexed, so the steady-state pass is a cheap no-op.
        let hygiene = Signposts.begin("index hygiene + adoption")   // #13 attribution
        let retagged = await retagAfterIndex()   // inbox hygiene + spam mirror + bogofilter (all fast)
        // Inbox adoption (the hygiene strip's symmetric half): a fresh file
        // joining an ALREADY-INDEXED message gets no `new.tags`, so a known
        // message landing in an INBOX folder — mail sent between two
        // configured accounts, an external move into the inbox, an undone
        // move coming home — re-gains `inbox` (+`unread`) here. Runs after
        // hygiene, watermarked, cheap no-op steady-state.
        let adopted = await inboxAdoption.reconcile()
        Signposts.end(hygiene)
        // Label pills for the list (0.0.74). Hooked to the INDEX, not to a
        // successful sync: folder membership changes when notmuch reindexes,
        // and hanging this off afterSync meant an account that couldn't reach
        // its server never showed a label at all. Background lane and
        // coalesced, so a burst of passes costs one rebuild.
        if changed { membershipIndex.refresh() }
        if changed {
            // The pre-render visibility sweep (no-flash workflow filing): file
            // this tick's workflow-matched arrivals BEFORE the version bump so
            // they never appear in the inbox — Apple Mail files rules before
            // the inbox ever shows the message; so do we. Same shape as the
            // awaited retagAfterIndex above (spam filing already never
            // flashes). Bounded: llm workflows and backfill-sized ticks defer
            // wholesale to the detached pass below, and the sweep skips rather
            // than wait if a pass is mid-flight — it delays the render only by
            // its own tag writes, never by a model, a webhook, or a backlog.
            await sweepWorkflows()
            await notmuch.clearThreadCache()
            let publish = Signposts.begin("index publish")
            mailArrived += 1              // new mail → the list does a full re-query (not a scoped reconcile)
            inboxVersion += 1              // surface new mail NOW — never blocked on the LLM
            Signposts.end(publish)
        } else if retagged || adopted {
            // Quiet reindex but hygiene corrected tags (e.g. an externally-moved
            // message dropped out of the inbox) — the list must re-query to show it.
            await notmuch.clearThreadCache()   // row tags are baked into cached summaries
            inboxVersion += 1
        }
        // The detached tail, in deliberate order: workflow tick FIRST so its
        // discovery queries enter the background lane ahead of the unbounded
        // screening/assistant backfills (the 2026-07-16 class of delay — a
        // firing queued minutes behind a backlog — shrinks to "behind
        // nothing"; matters even for the tag/notify workflows the sweep never
        // covers). Best-effort ordering, not a guarantee: the filing
        // GUARANTEE for visibility verbs is the sweep above.
        //
        // Workflows (incl. §8 notification pipelines): evaluate the fresh-
        // marked lastmod window, at-most-once per message per workflow
        // (durable seen-watermark), notify banners batched per workflow per
        // tick. Overlapped ticks coalesce into a follow-up pass. Runs on
        // QUIET passes too (near-free: one revision read when nothing moved)
        // so an arrival missed under an overlap is caught within one sync
        // interval. Also the completion pass for everything the sweep
        // deferred (llm workflows, backfills, overlaps).
        //
        // ONE chained task, order load-bearing: nest notifications consume
        // the same `vireo::fresh` markers the workflow windows do (they run
        // unconditionally, not just on changed passes, so a late-caught
        // overlap arrival still banners), and the STRIP must run only after
        // both consumers have — mid-tick arrivals keep their marker for the
        // next window (bounded by workflowLastArrivalRev).
        // Settle gate for nest banners, captured at SPAWN — this tick belongs to
        // the sync pass that spawned it. Evaluating inside the task raced
        // afterSync's arming: on the FINAL tick of an account download the arm
        // could land while runWorkflows() was still running, flipping the flag
        // false before check() read it — and that tick's backfill tail bannered
        // into notify-enabled nests (the second-account onboarding case; audit
        // find 2026-08-06). The workflow pass has no such race: it reads ITS
        // gate (the WorkflowStateStore settle state — since 0.0.64 workflows
        // no longer use this session floor, so mail that arrived while Vireo
        // was closed still fires) once at pass start, and `recordSettle`
        // fast-forwards marks before stamping, so an arm landing mid-pass
        // can't change what that pass fires.
        let suppressNestBanners = arrivalFireFloorRevision == nil
        Task {
            await runWorkflows()
            // Same settle gate as the workflow pass: until the first full sync
            // arms the arrival floor, nests adopt new matches silently (no banner).
            await nestNotifier.check(nests: savedSearches, notmuch: notmuch,
                                     suppressBanners: suppressNestBanners)
            await clearFreshArrivalMarkers()
        }
        // The assistant's LLM review is the slow part (model calls), so run it DETACHED:
        // the list already shows the mail; verdict badges fill in when it finishes.
        // Runs even on a quiet pass (cheap no-op when nothing is unreviewed) so a pass
        // halted by a model outage retries on the next sync tick, as documented there.
        // Self-guards against overlap + an unreachable model. The one-time heals of
        // stored results follow it, so this sync's new mail is classified first.
        Task {
            await self.assistant.catchUpAssistant()
            await self.assistant.healStoredResultsIfNeeded()
        }
        // Human/automated screening (the tags behind `is:human`) also runs detached —
        // the first pass backfills the whole index (tens of thousands of header reads),
        // and even steady-state it must never delay new mail appearing. Runs on quiet
        // passes too (cheap no-op once the backlog is clear). Self-guarded.
        Task { await screenSenders() }
    }

    /// Reconcile the index when the reader hits a stale path (a message file renamed/moved
    /// out from under notmuch). Routes through the SAME `indexNewMail` the sync uses, so the
    /// rename is detected once and the whole refresh cascade runs (cache clear, new-mail
    /// splice, screening, notifications) — a private `notmuch new` in the reader would consume
    /// that one-shot detection and silently drop unrelated new mail.
    func reconcileIndex() async { await indexNewMail() }

    /// The chunk-sized index pass for long bulk jobs (the Fallen DR restore,
    /// BACKUPS.md §2.4). Still THE single indexer — `sync.reindex()`, never a
    /// private `notmuch new` (the 0.0.37 lesson: a second indexer steals the
    /// one-shot change detection and silently drops unrelated new mail) — but
    /// without `indexNewMail`'s cascade: no hygiene retag, no inbox adoption, no
    /// thread re-query storm, and crucially no assistant review, which would
    /// otherwise march the model across every restored message.
    ///
    /// Safe to skip those because each is idempotent and watermarked, so the
    /// next sync tick covers anything this pass surfaced — and the bulk job ends
    /// with one real `reconcileIndex()` regardless. Use `reconcileIndex()` for
    /// anything that isn't a chunk of a long job.
    func reindexOnly() async {
        let changed = (try? await sync.reindex()) ?? true
        guard changed else { return }
        await notmuch.clearThreadCache()   // restored files join existing threads
        inboxVersion += 1                  // the chunk's messages appear in the list
    }

    /// Reload key for the message list: query + sync version.
    var reloadKey: String { "\(effectiveQuery.string)#\(inboxVersion)" }

    /// Credential files for mbsync's PassCmd (forwarded — OutboxEngine owns them).
    private func prepareCredentialFiles(accounts: [Account], servers: [MailServer]) async throws {
        try await outbox.prepareCredentialFiles(accounts: accounts, servers: servers)
    }

    /// The persisted servers PLUS any built-in presets an account references (the
    /// iCloud/Yahoo/AOL servers are implicit and never stored; Gmail is stored).
    /// The sync + credential-file paths look up servers by name in this list, so
    /// without folding the presets back in, a built-in account is silently
    /// skipped — no channel, no token, no mail.
    /// A user-defined server that shares a preset's name (only reachable via the JSON
    /// editor; the load filter clears it next launch) suppresses the fold — never a
    /// duplicate name in the list.
    var resolvedServers: [MailServer] {
        let missing = MailServer.builtins.filter { builtin in
            accounts.contains { $0.server == builtin.name }
                && !servers.contains { $0.name == builtin.name }
        }
        return missing.isEmpty ? servers : servers + missing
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

    /// The server an account cites. A built-in preset (iCloud/Yahoo/AOL) wins
    /// the name, so a hand-edited config can't shadow one with a bogus server —
    /// the load filter clears such an entry next launch anyway. Gmail is NOT a
    /// built-in any more, so it resolves from the stored list; the final
    /// fallback is belt-and-braces for a config the migration hasn't touched
    /// yet, because a Gmail account must never resolve to nothing and silently
    /// stop syncing.
    func mailServer(for account: Account) -> MailServer? {
        if let builtin = MailServer.builtin(named: account.server) { return builtin }   // implicit, not user-managed
        if let stored = servers.first(where: { $0.name == account.server }) { return stored }
        return account.server == MailServer.gmailName ? .gmail : nil
    }

    /// Append the Gmail prefill to `servers` when an account cites Gmail and
    /// none is stored. Returns true when it changed anything (the caller
    /// persists). Pure over its inputs so `GmailServerTests` can pin it.
    static func materializedGmailServer(into servers: inout [MailServer], accounts: [Account]) -> Bool {
        let cited = accounts.contains { $0.server == MailServer.gmailName }
        let stored = servers.contains { $0.name == MailServer.gmailName }
        guard cited && !stored else { return false }
        servers.append(.gmail)
        return true
    }

    // MARK: - Sending / auth resolution (forwarded — OutboxEngine owns them)

    /// Outgoing-mail machinery (decomposition cut #6): auth/credential
    /// resolution, SMTP send + optimistic local Sent append, server drafts.
    private(set) lazy var outbox = OutboxEngine(
        mailer: mailer, oauth: oauth, tombstones: draftTombstones,
        hooks: .init(
            accounts: { [weak self] in self?.accounts ?? [] },
            sendingAccount: { [weak self] in self?.sendingAccount },
            mailServer: { [weak self] in self?.mailServer(for: $0) },
            indexNewMail: { [weak self] in await self?.indexNewMail() },
            purgeLocalDraftFiles: { [weak self] in self?.purgeLocalDraftFiles(messageID: $0, lane: $1) },
            localDraftFiles: { [weak self] mid in
                guard let self else { return [] }
                let paths = (try? await self.notmuch.files(matching: NotmuchClient.idTerm(mid),
                                                           lane: .background)) ?? []
                return paths.filter { $0.hasPrefix("\(MbsyncConfig.maildirRoot)/") }
            }))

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
                             accounts: self.accounts, nests: self.savedSearches,
                             countKinds: self.llm.isConfigured)
            },
            allMailScope: { [weak self] in self?.allMailScopeClause(unless: $0) }))
    func refreshUnreadCounts() { unreadCounter.refresh() }
    /// The Dock icon's unread badge — mirrors the counter; started with the
    /// app's timers in `startAutoSync` (so test hosts never touch the tile).
    private(set) lazy var dockBadge = DockBadge(unread: DockBadge.allAccountsUnread(from: unreadCounter))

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
        if sidebarSelection == .group(name) { sidebarSelection = .inbox }
        saveConfig()
    }

    func renameGroup(_ oldName: String, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed != oldName,
              !groups.contains(where: { $0.name == trimmed }),
              let i = groups.firstIndex(where: { $0.name == oldName }) else { return }
        groups[i].name = trimmed
        if sidebarSelection == .group(oldName) { sidebarSelection = .group(trimmed) }
        saveConfig()
    }

    /// Remove an account from config + groups, delete its Keychain password,
    /// remove its downloaded mail, and purge it from the index. Also purges
    /// the account's Vault mirror + sidecar rows + tombstones (BACKUPS.md
    /// §2.3): the account and every message-id under it are about to be gone
    /// for good, so nothing should linger to haunt a future Fallen
    /// reconcile as a false "the server lost this" positive.
    func deleteAccount(_ address: String) {
        guard let account = accounts.first(where: { $0.id == address }) else { return }
        Keychain.delete(account: account.username, service: account.keychainService)
        // main-actor I/O: one unlink, and the plaintext credential must be gone before this returns.
        try? FileManager.default.removeItem(at: MbsyncConfig.tokenURL(for: account))
        outbox.clearPasswordCache(username: account.username)
        let maildirPath = "\(MbsyncConfig.maildirRoot)/\(account.maildir)"
        let vaultPrefix = "\(MbsyncConfig.maildirRoot)/\(VaultKeeper.vaultDirName)/\(account.maildir)/"
        for i in groups.indices { groups[i].accounts.removeAll { $0 == address } }
        accounts.removeAll { $0.id == address }
        if sidebarSelection == .account(address) { sidebarSelection = .inbox }
        saveConfig()
        // Delete downloaded mail and reindex so its messages leave the list.
        Task {
            // Resolve BEFORE the maildir removal below — the live copies are
            // about to vanish, and this is the tombstone-worthy id set (see
            // the MailEvent.purged doc comment).
            let selector = "path:\(account.maildir)/** and (tag:deleted or not tag:deleted) and (tag:spam or not tag:spam)"
            let ids = (try? await self.notmuch.messageIDs(matching: selector, lane: .background)) ?? []
            if !ids.isEmpty {
                self.mailEvents.send(.purged(messageIDs: ids, reason: "account “\(account.address)” deleted", source: .user))
            }
            let vaultPaths = (try? await self.vaultStore.deleteVaultRows(vaultPathPrefix: vaultPrefix)) ?? []
            // The account is gone for good — no tombstone can ever be honored
            // for these ids again, so drop them rather than let them linger.
            if !ids.isEmpty { try? await self.vaultStore.dropTombstones(ids) }
            // A whole account's mail — tens of thousands of files — so the
            // unlinks run off main (#21); the reindex below waits for them.
            await Task.detached(priority: .utility) {
                for path in vaultPaths { try? FileManager.default.removeItem(atPath: path) }
                try? FileManager.default.removeItem(atPath: maildirPath)
            }.value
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
    func folderMessageCount(_ folder: MailFolder, recursive: Bool = false) async -> Int {
        await folderStore.folderMessageCount(folder, recursive: recursive)
    }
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

    // MARK: - Query mapping (forwarded — QueryBuilder owns the logic; cut #12a)

    /// The pure query-mapping core, rebuilt per read from snapshots of the
    /// store's current state. Folder lookups stay lazy closures so a cold
    /// cache is probed (and its scan kicked) exactly when the pre-cut code
    /// did — see QueryBuilder.swift.
    private var queryBuilder: QueryBuilder {
        QueryBuilder(
            accounts: accounts,
            savedSearches: savedSearches,
            nestGroups: nestGroups,
            sidebarSelection: sidebarSelection,
            activeSavedSearch: activeSavedSearch,
            searchTerms: queryLayerSearchString,
            listFilterTerms: listFilters.compactMap(\.queryTerm),
            reminderMessageIDs: reminders.reminderMessageIDs,
            resolveGroup: { [weak self] in self?.resolvedGroup(named: $0) },
            folders: { [folderStore] in folderStore.folders(forAccountID: $0) },
            junkPaths: { [folderStore] in folderStore.junkFolderPaths() },
            trashPaths: { [folderStore] in folderStore.trashFolderPaths() },
            sentPaths: { [folderStore] in folderStore.sentFolderPaths() })
    }

    /// Map the current sidebar selection to a notmuch query.
    var selectedQuery: NotmuchQuery { queryBuilder.selectedQuery }

    /// Map any sidebar route to its notmuch query (so actions can target a
    /// right-clicked row, not just the active selection).
    func query(for route: SidebarRoute?) -> NotmuchQuery { queryBuilder.query(for: route) }

    /// True when a sidebar selection shows spam mail: the smart Spam view, an
    /// account's junk-ROLE folder ([Gmail]/Spam, Junk, …), or a group's common
    /// Junk view. The list/reader spam actions key off this — "Not Spam" must be
    /// offered in EVERY spam context, not just the smart view (field find
    /// 2026-07-15: in the Gmail account's Spam FOLDER the menu offered "Mark as
    /// Spam" instead, and rescuing was impossible from there).
    func isSpamContext(_ route: SidebarRoute?) -> Bool {
        QueryBuilder.isSpamContext(route, junkPaths: junkFolderPaths())
    }

    /// True when a sidebar selection shows trashed mail: an account's trash-ROLE
    /// folder or a group's common Trash view (there is no smart Trash mailbox).
    /// The spam-context twin: in a trash view the triage surfaces offer Restore
    /// instead of Trash — trashing what's already in the Trash is meaningless,
    /// and this catches EXTERNALLY-trashed mail too (moved there by another
    /// client, so it carries no local `deleted` tag for `isTrashed` to see).
    func isTrashContext(_ route: SidebarRoute?) -> Bool {
        QueryBuilder.isTrashContext(route, trashPaths: trashFolderPaths())
    }

    /// Mark every unread message under a sidebar item read, in a single notmuch pass —
    /// independent of how many rows the message list has loaded (so it clears the
    /// whole badge, not just the visible page).
    func markAllRead(route: SidebarRoute) {
        markRead(matching: query(for: route).and(.tag("unread")), label: route.rawString)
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

    /// The search narrowing as the QUERY LAYER sees it — chips live, typed
    /// text debounced+stabilized (see `debouncedSearchText`). The LIVE compile
    /// (`currentSearchQueryString`) is still what save-nest and dirty checks
    /// read — saving must capture what's in the bar right now.
    private var queryLayerSearchString: String {
        SearchSuggestionEngine.compile(
            chips: searchChips, typedText: debouncedSearchText,
            newsletterSenders: newsletterSenders,
            trashFolderPaths: trashFolderPaths(), junkFolderPaths: junkFolderPaths(),
            groupOperators: searchGroupOps)
    }

    /// The effective query = selected sidebar item, narrowed by the search chips +
    /// search field. Both go through `SearchQueryTranslator`, so bare words
    /// prefix-match and Datadog-style wildcards/exclusions work (raw notmuch syntax
    /// still passes through untouched). Assembly lives on QueryBuilder.
    var effectiveQuery: NotmuchQuery { queryBuilder.effectiveQuery }

    /// The all-mail scope guard — see `QueryBuilder.allMailScopeClause`.
    /// Forwarded for the unread counter's hook (its nest and Flock badges must
    /// narrow the same way the list narrows rows).
    func allMailScopeClause(unless query: String) -> String? {
        queryBuilder.allMailScopeClause(unless: query)
    }

    // MARK: - Saved searches (smart mailboxes from the search bar)

    /// Senders recorded with a List-Unsubscribe header — the data behind
    /// `is:newsletter`. Unsubscribed ones stay in: their old mail is still a
    /// newsletter.
    var newsletterSenders: [String] {
        subscriptions.cachedSenderEmailsLowercased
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
                                       trashFolderPaths: trashFolderPaths(),
                                       junkFolderPaths: junkFolderPaths(),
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
    /// affordances. Keyed by uuid (not name) so renaming the active nest can't
    /// strand this — not persisted, so no migration.
    @Published var activeSavedSearch: UUID?

    /// Display name for the active saved search (SearchBarView's labels).
    var activeSavedSearchName: String? {
        savedSearches.first { $0.uuid == activeSavedSearch }?.name
    }

    /// Load a saved search's definition into the bar. Legacy entries (compiled
    /// string only) load as raw query text — still editable, and re-saving
    /// upgrades them to the structured form.
    private func loadSavedSearch(_ saved: SavedSearch) {
        searchChips = saved.chips
        searchGroupOps = saved.groupOps
        searchText = (saved.chips.isEmpty && saved.text.isEmpty) ? saved.query : saved.text
        commitSearchTextNow()
        activeSavedSearch = saved.uuid
    }

    /// The bar has diverged from the active saved search's stored definition.
    var activeSavedSearchIsDirty: Bool {
        guard let uuid = activeSavedSearch,
              let saved = savedSearches.first(where: { $0.uuid == uuid }) else { return false }
        return currentSearchQueryString != saved.query
    }

    /// Datadog's "Save current view": overwrite the active saved search with
    /// what's in the bar now.
    func updateActiveSavedSearch() {
        guard let uuid = activeSavedSearch,
              let i = savedSearches.firstIndex(where: { $0.uuid == uuid }) else { return }
        savedSearches[i].chips = searchChips
        savedSearches[i].text = searchText
        savedSearches[i].groupOps = searchGroupOps
        savedSearches[i].query = currentSearchQueryString
        saveConfig()
        refreshUnreadCounts()
    }

    /// Throw away bar edits and reload the active saved search's definition.
    func revertActiveSavedSearch() {
        guard let uuid = activeSavedSearch,
              let saved = savedSearches.first(where: { $0.uuid == uuid }) else { return }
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
        let nest = SavedSearch(name: trimmed, query: query, chips: searchChips,
                               text: searchText, groupOps: searchGroupOps)
        savedSearches.append(nest)
        saveConfig()
        sidebarSelection = nest.route   // didSet loads it back as active
        refreshUnreadCounts()
        return true
    }

    func deleteSavedSearch(_ name: String) {
        guard let nest = savedSearches.first(where: { $0.name == name }) else { return }
        savedSearches.removeAll { $0.uuid == nest.uuid }
        if activeSavedSearch == nest.uuid { activeSavedSearch = nil; clearSearch() }
        if sidebarSelection == nest.route { sidebarSelection = .inbox }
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

    /// True when a pipeline already covers this preset's query — the Settings ▸
    /// Notifications starters hide themselves on it, and the onboarding
    /// Notifications toggle reads it as the current truth. One definition of
    /// "covered", shared by both surfaces.
    func pipelineCovers(_ preset: NotificationPipeline) -> Bool {
        pipelines.contains { $0.query == preset.query }
    }

    /// One-click preset add (the Settings starters and onboarding both land
    /// here): a no-op when covered, so neither surface can ever duplicate.
    func addPipelinePreset(_ preset: NotificationPipeline) {
        guard !pipelineCovers(preset) else { return }
        addPipeline(preset)
    }

    /// The onboarding Notifications toggle (live-apply, like the pipelines
    /// lens): ON ensures the New Mail rule exists, OFF deletes it — the
    /// first-run seed (`FirstRunSeed`) is what OFF removes on a fresh install.
    /// No macOS permission prompt here; that waits for Continue (the moment of
    /// expressed intent) or, failing that, the first banner post.
    func setNewMailNotifications(_ on: Bool) {
        if on {
            addPipelinePreset(.newMail)
        } else if let existing = pipelines.first(where: { $0.query == NotificationPipeline.newMail.query }) {
            removePipeline(existing.id)
        }
    }

    /// The Notifications step's Continue with the toggle on is the natural
    /// consent point — ask macOS for banner permission now, not as a surprise
    /// at the first arrival. Continue with it off asks for nothing.
    func confirmNewMailNotificationChoice() {
        guard pipelineCovers(.newMail) else { return }
        Task { _ = await ReminderStore.ensureAuthorized() }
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
                                       trashFolderPaths: trashFolderPaths(),
                                       junkFolderPaths: junkFolderPaths(),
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
        sidebarSelection = .all
        searchText = query
        commitSearchTextNow()
    }

    // (moveSavedSearch lives in AppState+NestGroups.swift — since Nest groups
    // it is a section-aware move: `savedSearches` array order is the display
    // order WITHIN each group section, the Template idiom.)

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
        if activeSavedSearch == savedSearches[i].uuid { inboxVersion += 1 }   // re-query the visible list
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
        // No selection rewrite needed: the sidebar id and activeSavedSearch key
        // on the uuid, so a selected/active nest follows its rename for free
        // (the old name-keyed id left Save/Revert dead after a rename).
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

    // MARK: - Templates (the library behind Settings ▸ Templates, 0.0.55)

    /// Attach each template's rich body to its config metadata — the
    /// hydratedSignatures pattern exactly (live cache > in-memory > disk > empty).
    private func hydratedTemplates(_ metas: [Template]) -> [Template] {
        metas.map { meta in
            var tpl = meta
            // An HTML template's payload is markup, not an archive — the flag
            // in config.json picks which file the store reads.
            if meta.isHTML {
                tpl.htmlBody = liveTemplateHTML[meta.id]
                    ?? templates.first(where: { $0.id == meta.id })?.htmlBody
                    ?? templateStore.loadHTML(for: meta.id)
                    ?? ""
                return tpl
            }
            tpl.body = liveTemplateBodies[meta.id]
                ?? templates.first(where: { $0.id == meta.id })?.body
                ?? templateStore.loadBody(for: meta.id)
                ?? NSAttributedString()
            return tpl
        }
    }

    /// Create an empty HTML template and return it for immediate selection —
    /// `addTemplate` with the markup flag set. Seeded with a minimal document
    /// rather than an empty file so the preview pane has something to draw and
    /// the shape of what belongs here is obvious.
    @discardableResult
    func addHTMLTemplate() -> Template {
        let name = Signature.uniqueName("New HTML Template", existing: templates.map(\.name))
        var template = Template(id: UUID(), name: name)
        template.isHTML = true
        template.htmlBody = Self.starterHTMLTemplate
        templates.append(template)
        templateStore.saveHTML(template.htmlBody ?? "", for: template.id)
        saveConfig()
        return template
    }

    static let starterHTMLTemplate = """
    <!DOCTYPE html>
    <html>
      <head>
        <meta charset="utf-8">
        <style>
          body { margin: 0; padding: 24px; font-family: -apple-system, Helvetica, Arial, sans-serif; color: #1c1c1e; }
          .wrap { max-width: 600px; margin: 0 auto; }
          h1 { font-size: 22px; margin: 0 0 12px; }
          p { font-size: 15px; line-height: 1.5; margin: 0 0 16px; }
          .btn { display: inline-block; padding: 10px 18px; border-radius: 6px;
                 background: #7C4585; color: #ffffff; text-decoration: none; font-weight: 600; }
        </style>
      </head>
      <body>
        <div class="wrap">
          <h1>Your headline</h1>
          <p>Write the message here. Everything in this file goes out exactly as written.</p>
          <p><a class="btn" href="https://example.com">A button</a></p>
        </div>
      </body>
    </html>
    """

    /// Live edit of an HTML template's markup — `updateTemplateBody` for
    /// markup, sharing its debounce so a template can only ever have one
    /// pending write.
    func updateTemplateHTML(_ id: UUID, html: String) {
        liveTemplateHTML[id] = html
        pendingTemplateSave = id
        templateSaveDebounce?.cancel()
        templateSaveDebounce = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
            self?.flushTemplateBodySave()
        }
    }

    /// The current markup for an HTML template id: the live edit when one
    /// exists, else the loaded copy. EVERY markup read goes through here.
    func templateHTML(id: UUID) -> String? {
        liveTemplateHTML[id] ?? templates.first { $0.id == id }?.htmlBody
    }

    /// Create an empty template ("New Template", unique-ified) and return it
    /// so the pane can select it immediately.
    @discardableResult
    func addTemplate() -> Template {
        let name = Signature.uniqueName("New Template", existing: templates.map(\.name))
        let template = Template(id: UUID(), name: name)
        templates.append(template)
        templateStore.saveBody(template.body, for: template.id)
        saveConfig()
        return template
    }

    /// Adopt an imported template (fresh id from TemplateShare; the name
    /// unique-ifies against the library). Returns the adopted copy.
    @discardableResult
    func importTemplate(_ template: Template, body: NSAttributedString) -> Template {
        var adopted = template
        adopted.name = Signature.uniqueName(template.name, existing: templates.map(\.name))
        adopted.body = body
        templates.append(adopted)
        templateStore.saveBody(body, for: adopted.id)
        saveConfig()
        return adopted
    }

    func renameTemplate(_ id: UUID, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty,
              !templates.contains(where: { $0.name == trimmed }),
              let i = templates.firstIndex(where: { $0.id == id }) else { return }
        templates[i].name = trimmed
        saveConfig()
    }

    /// Delete a template. Nothing references templates by id (unlike
    /// signatures), so there is no dangling-reference cleanup.
    func deleteTemplate(_ id: UUID) {
        flushTemplateBodySave()
        templates.removeAll { $0.id == id }
        templateStore.deleteBody(for: id)
        liveTemplateBodies[id] = nil
        liveTemplateHTML[id] = nil
        saveConfig()
    }

    /// Live edit from the Templates pane's editor — the NON-published cache +
    /// 500ms debounce, exactly `updateSignatureBody` (keystroke-invalidation
    /// rule: hot-frequency state never rides an app-wide @Published).
    func updateTemplateBody(_ id: UUID, body: NSAttributedString) {
        liveTemplateBodies[id] = body
        pendingTemplateSave = id
        templateSaveDebounce?.cancel()
        templateSaveDebounce = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
            self?.flushTemplateBodySave()
        }
    }

    /// Write the pending body now (editor closing, template deleted, quit).
    func flushTemplateBodySave() {
        templateSaveDebounce?.cancel()
        templateSaveDebounce = nil
        guard let id = pendingTemplateSave else { return }
        pendingTemplateSave = nil
        // Exactly one of the two caches holds this id — the store's own
        // save methods clear the other file, so disk can't end up with both.
        if let html = liveTemplateHTML[id] {
            templateStore.saveHTML(html, for: id)
        } else if let body = liveTemplateBodies[id] {
            templateStore.saveBody(body, for: id)
        }
    }

    private var templateSaveDebounce: Task<Void, Never>?
    private var pendingTemplateSave: UUID?
    /// Bodies edited this session, keyed by template id — deliberately NOT
    /// @Published (see updateTemplateBody).
    private var liveTemplateBodies: [UUID: NSAttributedString] = [:]
    /// Markup edited this session, keyed by HTML-template id — same
    /// non-@Published rule as liveTemplateBodies.
    private var liveTemplateHTML: [UUID: String] = [:]

    /// The current rich body for a template id: the live edit when one exists,
    /// else the loaded copy. EVERY body read goes through here.
    func templateBody(id: UUID) -> NSAttributedString? {
        liveTemplateBodies[id] ?? templates.first { $0.id == id }?.body
    }

    /// The template's optional header metadata (subject / trigger alias /
    /// To / Cc — all may be nil; empty strings normalize to nil). One save
    /// for however many changed.
    func updateTemplateMeta(_ id: UUID, subject: String?, trigger: String?,
                            to: String?, cc: String?) {
        guard let i = templates.firstIndex(where: { $0.id == id }) else { return }
        func norm(_ s: String?) -> String? {
            let t = s?.trimmingCharacters(in: .whitespaces)
            return (t?.isEmpty ?? true) ? nil : t
        }
        var tpl = templates[i]
        tpl.subject = norm(subject)
        tpl.trigger = norm(trigger)
        tpl.to = norm(to)
        tpl.cc = norm(cc)
        guard tpl != templates[i] else { return }
        templates[i] = tpl
        saveConfig()
    }

    // MARK: Template folders (one level, ruled 2026-07-30)

    /// Every folder, in DISPLAY order: the persisted order first (EMPTY
    /// folders included — a folder is first-class once created, like sidebar
    /// groups; it never vanishes just because its last member moved out),
    /// then unlisted names that appear on templates, alphabetically. Drives
    /// the pane's sections and the Move to Folder menu.
    var templateFolders: [String] {
        var seen = Set<String>()
        var ordered: [String] = []
        for name in templateFolderOrder where seen.insert(name.lowercased()).inserted {
            ordered.append(name)
        }
        let rest = Set(templates.compactMap(\.folder))
            .filter { !seen.contains($0.lowercased()) }
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        return ordered + rest
    }

    /// Create an EMPTY folder (the list's container menu). No-op on a blank
    /// or duplicate name.
    func createTemplateFolder(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty,
              !templateFolders.contains(where: {
                  $0.caseInsensitiveCompare(trimmed) == .orderedSame
              }) else { return }
        templateFolderOrder = templateFolders + [trimmed]
        saveConfig()
    }

    /// Drag-reorder a folder to `index` within the folder strip (insertion
    /// semantics — the SidebarDnD slot model).
    func moveTemplateFolder(_ name: String, toIndex index: Int) {
        var order = templateFolders
        guard let from = order.firstIndex(of: name) else { return }
        order.remove(at: from)
        order.insert(name, at: min(max(from < index ? index - 1 : index, 0), order.count))
        templateFolderOrder = order
        saveConfig()
    }

    /// Move a template to a folder (nil = top level), optionally to a precise
    /// slot within that section (nil = keep position / append on section
    /// change). The templates ARRAY is the order truth within each section.
    func moveTemplate(_ id: UUID, toFolder folder: String?, atIndex slot: Int? = nil) {
        guard let reordered = Self.reorderedTemplates(templates, moving: id,
                                                      toFolder: folder, atIndex: slot)
        else { return }
        templates = reordered
        if let value = reordered.first(where: { $0.id == id })?.folder,
           !templateFolderOrder.contains(value) {
            templateFolderOrder = templateFolders   // adopt + append the newcomer
        }
        saveConfig()
    }

    /// The pure move arithmetic (test-pinned — "pure logic in nonisolated
    /// statics"). `slot` is an INSERTION index in the pre-removal section
    /// (SidebarDnD semantics): dragging downward within one section shifts by
    /// one once the item is removed (the moveAccount idiom). nil = no change.
    nonisolated static func reorderedTemplates(_ templates: [Template], moving id: UUID,
                                               toFolder folder: String?,
                                               atIndex slot: Int?) -> [Template]? {
        guard let from = templates.firstIndex(where: { $0.id == id }) else { return nil }
        let trimmed = folder?.trimmingCharacters(in: .whitespaces)
        let value = (trimmed?.isEmpty ?? true) ? nil : trimmed
        guard templates[from].folder != value || slot != nil else { return nil }
        var adjustedSlot = slot
        if let slot, templates[from].folder == value,
           let preIdx = templates.filter({ $0.folder == value })
               .firstIndex(where: { $0.id == id }),
           preIdx < slot {
            adjustedSlot = slot - 1
        }
        var out = templates
        var moved = out.remove(at: from)
        moved.folder = value
        let section = out.enumerated().filter { $0.element.folder == value }
        let target: Int
        if let adjustedSlot, adjustedSlot < section.count {
            target = section[adjustedSlot].offset
        } else if let last = section.last {
            target = last.offset + 1
        } else {
            target = out.count
        }
        out.insert(moved, at: min(target, out.count))
        return out
    }

    func renameTemplateFolder(_ oldName: String, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed != oldName else { return }
        for i in templates.indices where templates[i].folder == oldName {
            templates[i].folder = trimmed
        }
        templateFolderOrder = templateFolderOrder.map { $0 == oldName ? trimmed : $0 }
        saveConfig()
    }

    /// Delete a folder: its templates move to the top level (never deleted —
    /// the folder is organization, not content).
    func deleteTemplateFolder(_ name: String) {
        for i in templates.indices where templates[i].folder == name {
            templates[i].folder = nil
        }
        templateFolderOrder.removeAll { $0 == name }
        saveConfig()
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

    /// Start a brand-new Nest: a blank query in the workbench, ready to build and
    /// "Save as Nest". The from-scratch counterpart to "Save as Nest…" (which pins
    /// the search you're already looking at) — so a Nest can be made without running
    /// a search first (the sidebar's New Nest).
    func newNest() {
        clearSearch()                 // blank slate (drops chips + any melt snapshot)
        queryWorkbenchActive = true   // open the builder on the empty query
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
            newsletterSenders: newsletterSenders,
            trashFolderPaths: trashFolderPaths(), junkFolderPaths: junkFolderPaths(),
            groupOperators: searchGroupOps)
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
                                                   trashFolderPaths: trashFolderPaths(),
                                                   junkFolderPaths: junkFolderPaths(),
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
                                                   trashFolderPaths: trashFolderPaths(),
                                                   junkFolderPaths: junkFolderPaths(),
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
    //
    // The pure maildir-file statics (`folderLocation`, `messageID(fromFile:)`,
    // `normalizedNotmuchID`, `rawHeaders(atPath:)`) live on `MaildirMessage` —
    // pure logic off the root store (DESIGN.md: "AppState stays spare").

    /// Apply a tag edit to a selector, then refresh the list (forwarded).
    @discardableResult
    private func applyTags(add: [String] = [], remove: [String] = [], to selector: String) -> Task<Void, Never> {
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
        QueryBuilder.notSpamClause(inboxClause: inboxFolderClause(), junkPaths: junkFolderPaths(),
                                   trashPaths: trashFolderPaths())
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
    // grouping, loop safety) without a second mutation path. The returned Task
    // (discardable) is the tag write's completion — awaited only by the
    // pre-render sweep, which also passes `captureRetry: false`.
    @discardableResult
    func archive(messageID id: String, source: MailEventSource = .user,
                 captureRetry: Bool = true) -> Task<Void, Never> {
        archiveWithMove(selector: selector(message: id), source: source, captureRetry: captureRetry)
    }
    @discardableResult
    func trash(messageID id: String, source: MailEventSource = .user,
               captureRetry: Bool = true) -> Task<Void, Never> {
        trashWithMove(selector: selector(message: id), source: source, captureRetry: captureRetry)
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
        QueryBuilder.trashSideClause(trashPaths: trashFolderPaths())
    }

    // MARK: - Fallen Restore / Delete Forever (BACKUPS.md §2.4/§2.3)
    //
    // NOT `restoreWithMove`/`.restoreFromTrash` — that path issues an IMAP
    // MOVE assuming a live server copy in Trash, which a vault-only message
    // never has (see FallenEngine.restoreToInbox's doc). No op-queue entry
    // either: the next sync's `Push New` uploads the hardlinked INBOX file on
    // its own schedule.

    func restoreFromFallen(messageID id: String) {
        Task { await self.fallenEngine.restoreToInbox(ids: [id]) }
    }
    /// Thread-level, batched: only the messages ACTUALLY tagged
    /// `vireo::fallen` within the selection (a thread can mix a
    /// vault-only message with a live reply) — one selector, resolved to ids
    /// once, then one restore pass. Not a per-thread loop.
    func restoreFromFallen(_ threads: [ThreadSummary]) {
        guard !threads.isEmpty else { return }
        let sel = "(\(selector(threads: threads))) and tag:\(FallenEngine.fallenTag)"
        Task {
            let ids = (try? await self.notmuch.messageIDs(matching: sel)) ?? []
            guard !ids.isEmpty else { return }
            await self.fallenEngine.restoreToInbox(ids: ids)
        }
    }

    /// §2.4's second verb: back into the folder each message was vaulted
    /// from. Same shapes as the inbox pair above.
    func restoreFromFallenToOriginal(messageID id: String) {
        Task { await self.fallenEngine.restoreToOriginalFolder(ids: [id]) }
    }
    func restoreFromFallenToOriginal(_ threads: [ThreadSummary]) {
        guard !threads.isEmpty else { return }
        let sel = "(\(selector(threads: threads))) and tag:\(FallenEngine.fallenTag)"
        Task {
            let ids = (try? await self.notmuch.messageIDs(matching: sel)) ?? []
            guard !ids.isEmpty else { return }
            await self.fallenEngine.restoreToOriginalFolder(ids: ids)
        }
    }

    /// The list footer's Stop, for a bulk restore in flight. The queue survives,
    /// so this is exactly equivalent to quitting: the next launch resumes it.
    func stopFallenRestore() { fallenEngine.stopRestore() }

    func deleteForeverFromFallen(messageID id: String) {
        Task { await self.fallenEngine.deleteForever(ids: [id]) }
    }
    func deleteForeverFromFallen(messageIDs ids: [String]) {
        guard !ids.isEmpty else { return }
        Task { await self.fallenEngine.deleteForever(ids: ids) }
    }
    func deleteForeverFromFallen(_ threads: [ThreadSummary]) {
        guard !threads.isEmpty else { return }
        let sel = "(\(selector(threads: threads))) and tag:\(FallenEngine.fallenTag)"
        Task {
            let ids = (try? await self.notmuch.messageIDs(matching: sel)) ?? []
            guard !ids.isEmpty else { return }
            await self.fallenEngine.deleteForever(ids: ids)
        }
    }
    /// The nest row's bulk restore (BACKUPS.md §2.4): EVERYTHING currently
    /// tagged, via the engine's own uncapped query — never the list
    /// selection, whose ⌘A reach ends at the newest-2000 display cap (the
    /// 2026-07-24 demo field find: a 3k restore-all left 1k "reappearing").
    func restoreAllFromFallen(toOriginal: Bool) {
        Task {
            let ids = await self.fallenEngine.allFallenIDs()
            guard !ids.isEmpty else { return }
            if toOriginal {
                await self.fallenEngine.restoreToOriginalFolder(ids: ids)
            } else {
                await self.fallenEngine.restoreToInbox(ids: ids)
            }
        }
    }

    /// "Clear Fallen…" — the nest row's bulk escape hatch (BACKUPS.md
    /// §2.3): delete-forever everything currently tagged, after the caller's
    /// confirmation.
    func clearFallen() {
        Task {
            let ids = await self.fallenEngine.allFallenIDs()
            guard !ids.isEmpty else { return }
            await self.fallenEngine.deleteForever(ids: ids)
        }
    }
    @discardableResult
    func move(messageID id: String, to folder: MailFolder, source: MailEventSource = .user) -> Task<Void, Never> {
        moveToFolder(selector: selector(message: id), to: folder, source: source)
    }
    /// Raw notmuch tag edit on one message — the workflow `tag` action
    /// (power users; feeds nests/queries). Same path as flag/read: tag-only,
    /// not undoable, mbsync propagates flags on the normal cadence.
    @discardableResult
    func setWorkflowTags(add: [String], remove: [String], messageID id: String) -> Task<Void, Never> {
        applyTags(add: add, remove: remove, to: selector(message: id))
    }

    // Whole-thread (reader conversation view) — `thread:{id:X}` = the thread
    // containing message X, so the verb hits every message in the conversation.
    func archiveThread(messageID id: String) { archiveWithMove(selector: "thread:{\(NotmuchClient.idTerm(id))}") }
    func trashThread(messageID id: String)   { trashWithMove(selector: "thread:{\(NotmuchClient.idTerm(id))}") }
    func moveThread(messageID id: String, to folder: MailFolder) { moveToFolder(selector: "thread:{\(NotmuchClient.idTerm(id))}", to: folder) }

    // MARK: - Labels (0.0.74)
    //
    // A label is additive: the message gains a place without leaving the one
    // it has. Every surface routes here; availability and wording come from
    // the `MessageActions` oracle, never from a local branch.

    @discardableResult
    func addToFolder(messageID id: String, folder: MailFolder,
                  source: MailEventSource = .user) -> Task<Void, Never> {
        triage.addToFolder(selector: "id:{\(NotmuchClient.idTerm(id))}", folder: folder, source: source)
    }
    @discardableResult
    func removeFromFolder(messageID id: String, folder: MailFolder,
                     source: MailEventSource = .user) -> Task<Void, Never> {
        triage.removeFromFolder(selector: "id:{\(NotmuchClient.idTerm(id))}", folder: folder, source: source)
    }
    func addToFolder(_ threads: [ThreadSummary], folder: MailFolder) {
        guard !threads.isEmpty else { return }
        triage.addToFolder(selector: selector(threads: threads), folder: folder)
    }
    func removeFromFolder(_ threads: [ThreadSummary], folder: MailFolder) {
        guard !threads.isEmpty else { return }
        triage.removeFromFolder(selector: selector(threads: threads), folder: folder)
    }
    func addToFolderForThread(messageID id: String, folder: MailFolder) {
        triage.addToFolder(selector: "thread:{\(NotmuchClient.idTerm(id))}", folder: folder)
    }
    func removeFromFolderForThread(messageID id: String, folder: MailFolder) {
        triage.removeFromFolder(selector: "thread:{\(NotmuchClient.idTerm(id))}", folder: folder)
    }

    // Menu-bar parity (2026-08-21): the Message menu acts on the current
    // selection but holds only its message id — thread-of-message variants of
    // the row verbs, beside their archive/trash/move siblings above. Same
    // selector scoping as the ThreadSummary versions (spam only files the
    // received inbox copies; not-spam rescues via `notSpamClause`).
    func markSpamThread(messageID id: String) {
        let inbox = inboxFolderClause()
        let base = "thread:{\(NotmuchClient.idTerm(id))}"
        applySpamLabel(selector: inbox.isEmpty ? base : "\(base) and (\(inbox))", spam: true)
    }
    func markNotSpamThread(messageID id: String) {
        applySpamLabel(selector: "thread:{\(NotmuchClient.idTerm(id))} and \(notSpamClause())", spam: false)
    }
    /// Explicit direction (the menu's paired verbs — a pair can't lie about
    /// mixed/unknown state). `id` is a row's top message, so the optimistic
    /// read overlay keys on it directly.
    func setUnreadThread(_ on: Bool, messageID id: String) {
        if on { optimisticallyRead.remove(id) } else { optimisticallyRead.insert(id) }
        applyTags(add: on ? ["unread"] : [], remove: on ? [] : ["unread"],
                  to: "thread:{\(NotmuchClient.idTerm(id))}")
    }
    /// The `toggleFlag(_ t:)` semantics at message-id granularity: flagging
    /// stars the representative message (Gmail model), unflagging clears the
    /// whole thread so the row's star actually goes out.
    func setFlaggedThread(_ on: Bool, messageID id: String) {
        if on { applyTags(add: ["flagged"], to: NotmuchClient.idTerm(id)) }
        else  { applyTags(remove: ["flagged"], to: "thread:{\(NotmuchClient.idTerm(id))}") }
    }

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
    /// Highest revision the FULL arrival pass has processed — the fresh-marker
    /// strip (clearFreshArrivalMarkers) clears `vireo::fresh` only up to here,
    /// so an arrival landing mid-tick keeps its marker for the next window.
    var workflowLastArrivalRev: Int?
    /// Messages the FULL arrival pass acted on since the last strip. Their
    /// own actions (a tag, an llm-gated tag, a move) re-stamp lastmod ABOVE
    /// `workflowLastArrivalRev`, so the revision bound alone left exactly the
    /// processed arrivals marked — and one retag later they read as arrivals
    /// to every workflow that had not seen them. The strip clears these by id.
    var workflowProcessedSinceStrip: Set<String> = []
    /// A workflow tick arrived while a pass was running — re-run when it ends.
    var workflowRerunRequested = false
    /// The revision where "new mail" begins for arrival notifications. `nil`
    /// until the FIRST full sync after launch (or after an account is added)
    /// settles — while nil the arrival pass fires NOTHING and adopts every
    /// window silently, so a new account's years of backfilled history can never
    /// banner, however it's batched across sync ticks (the connection-
    /// independent guarantee the size cap alone can't give). `afterSync` arms it
    /// AFTER that sync's final index, so every backfilled message sits at or
    /// below it and can never fire; genuinely new mail arrives above it. Adding
    /// an account resets it to nil. It is a REVISION, not a flag: clamping each
    /// window's floor to it means a backfill a pass is mid-adopting when the arm
    /// lands still can't fire — arming can never race a running pass. Matt's
    /// ruling 2026-08-06 (a first account add bannered mail back to 2021).
    ///
    /// Failure direction is always SILENT, never a storm: if arming's revision
    /// read fails the floor stays nil (no banners until the next full sync
    /// settles), and after a mid-session index REBUILD a stale floor from the
    /// old uuid can suppress banners until revisions catch up or next launch —
    /// a rebuilt index is a backfill-shaped event, so quiet is correct there too.
    var arrivalFireFloorRevision: Int?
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
    /// Scheduled-send count — drives the conditional Scheduled sidebar row.
    /// Mirrored from ScheduledSendEngine (its own ObservableObject) at launch
    /// and on every change, the reminderCount pattern exactly.
    @Published var scheduledSendCount = 0
    /// A pending "Custom…" date+time pick (sheet presented at the window root).
    @Published var customSnoozeRequest: CustomSnoozeRequest?
    /// A pending "New Folder…" prompt (0.0.74). Justified @Published, same
    /// shape and reason as `customSnoozeRequest`: a menu can't present its own
    /// text field, so it parks the intent here and the root view presents it.
    @Published var newFolderRequest: NewFolderRequest?
    /// Menu-bar Message ▸ Insert Template routing (0.0.55): the ACTIVE
    /// composer (key-window guard in ComposeView) consumes and clears it.
    /// Justified @Published: cross-window intent, the customSnoozeRequest shape.
    @Published var requestedTemplateInsertID: UUID?
    /// Menu-bar Message ▸ Edit as HTML routing (0.0.81) — the Insert Template
    /// mechanism with no payload: the menu parks a fresh token, the ACTIVE
    /// composer (key-window guard) consumes it and switches the open draft into
    /// HTML mode. A token rather than a Bool so two uses in a row both fire.
    @Published var requestedEditAsHTMLToken: UUID?
    /// Menu-bar Message ▸ Add Mailing List routing (0.0.69) — the Insert
    /// Template mechanism exactly: every live composer sees the intent, the
    /// key window's consumes it (chip lands in To). Same justification.
    @Published var requestedMailingListInsertID: UUID?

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
        guard !AppDefaults.store.bool(forKey: key) else { return }
        AppDefaults.store.set(true, forKey: key)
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

    // The reveal/advance ticks live on SelectionModel (the message list is
    // their one observer); `advanceSelection` forwards for reader/intent code.
    func advanceSelection(pastThreadID id: String) { selection.advanceSelection(pastThreadID: id) }
    /// Open a message from the Assistant view: select it (the reader loads it) and
    /// scroll the list to it. Pass `in:` to first switch the sidebar to the mailbox
    /// that holds the message (e.g. `.spam` for one that's already been moved), so it
    /// actually appears in the list to be highlighted — just like inbox reveals.
    func revealMessage(_ id: String, in route: SidebarRoute? = nil) {
        if let route, sidebarSelection != route { sidebarSelection = route }
        selectThread(id)   // clears any sub-message focus + selects the thread
        selection.revealTick += 1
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

    // Role-derived folder paths — forwarded to the store. trash/junk are
    // internal (not private): the workflow engine's trash/spam guard and the
    // MCP search path inject them into SearchQueryTranslator.
    private func draftsFolderPaths() -> [String] { folderStore.draftsFolderPaths() }
    private func sentFolderPaths() -> [String] { folderStore.sentFolderPaths() }
    func trashFolderPaths() -> [String] { folderStore.trashFolderPaths() }
    func junkFolderPaths() -> [String] { folderStore.junkFolderPaths() }
    private func inboxFolderClause() -> String { folderStore.inboxFolderClause() }
    func sentFolderClause() -> String { folderStore.sentFolderClause() }

    // Post-index pass + is:human screen (forwarded — the pipeline owns them).
    @discardableResult
    private func retagAfterIndex() async -> Bool { await spamPipeline.retagAfterIndex() }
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
    @discardableResult
    func markSpam(messageID id: String, reason: String? = nil, source: MailEventSource = .user,
                  captureRetry: Bool = true) -> Task<Void, Never> {
        applySpamLabel(selector: NotmuchClient.idTerm(id), spam: true, reason: reason,
                       source: source, captureRetry: captureRetry)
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
    func retryStrandedMoves(syncedOK: Set<String>) async { await triage.retryStrandedMoves(syncedOK: syncedOK) }
    // The Fallen reconcile lives on its own engine (BACKUPS.md §2.2);
    // forwarded for the sync engine's afterSync hook and tests.
    func reconcileFallen() async { await fallenEngine.reconcile() }

    // The `stranded*Selector` / `externalRescueSelector` query builders live on
    // TriageEngine (their only consumer); the junk-folder file filter lives on
    // MaildirMessage.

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
    /// STACK lives on UndoModel (observed UI state — Edit menu + list toast
    /// watch the model); the engine records via the pushUndo hook and
    /// AppState's undo() hands popped ops back to applyInverse.
    /// Parked folder moves awaiting the post-sync retry (durable — see
    /// MoveRetryStore). Owned here so it shares the support-directory seam.
    private(set) lazy var moveRetries = MoveRetryStore()

    /// The L0 overlay for label add/remove — the reader's chips reflect the
    /// gesture on the next frame, while the copy/expunge rides the op queue.
    /// Views observe it directly (`.environmentObject`), so a settled overlay
    /// re-renders the chips and nothing else.
    let membershipOverlay = FolderMembershipOverlay()

    /// threadID → labels, so the message list can show label pills without a
    /// per-row query. Refreshed on the background lane after a sync and after a
    /// label op; the overlay covers the gap in between.
    private(set) lazy var membershipIndex = FolderMembershipIndex(
        notmuch: notmuch,
        folders: { [weak self] in
            guard let self else { return [] }
            return self.accounts.flatMap { self.folders(forAccountID: $0.id) }
        },
        warmFolders: { [weak self] in
            guard let self else { return }
            for account in self.accounts {
                await self.folderStore.warmFolderCacheIfCold(for: account)
            }
        },
        allAccountMaildirs: { [weak self] in self?.accounts.map(\.maildir) ?? [] })

    private(set) lazy var triage = TriageEngine(
        notmuch: notmuch, llmActivity: llmActivity, senderRules: senderRules,
        folders: folderStore, moveRetries: moveRetries, membershipOverlay: membershipOverlay,
        mailEvents: mailEvents,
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
            pushUndo: { [weak self] in self?.undoModel.push($0) },
            notifyOpFailed: { [weak self] in self?.undoModel.showNotice($0) },
            noteReconcileProgress: { [weak self] in self?.syncEngine.noteCascadeProgress() }))

    /// The op queue, owned by the triage engine (forwarded — the E2E harness
    /// quiesces it, and diagnostics read its pending count).
    var mailOps: MailOpQueue { triage.mailOps }

    // Verb cores forwarded to the engine (the wrappers below keep their shape).
    // Each forwards the engine's inner Task so the workflow sweep can await the
    // tag write pre-render; every other call site stays fire-and-forget.
    // `captureRetry: false` = the sweep's in-sync-chain mode (see TriageEngine).
    @discardableResult
    private func trashWithMove(selector: String, source: MailEventSource = .user,
                               captureRetry: Bool = true) -> Task<Void, Never> {
        triage.trashWithMove(selector: selector, source: source, captureRetry: captureRetry)
    }
    @discardableResult
    private func restoreWithMove(selector: String, source: MailEventSource = .user) -> Task<Void, Never> {
        triage.restoreWithMove(selector: selector, source: source)
    }
    @discardableResult
    private func archiveWithMove(selector: String, source: MailEventSource = .user,
                                 captureRetry: Bool = true) -> Task<Void, Never> {
        triage.archiveWithMove(selector: selector, source: source, captureRetry: captureRetry)
    }
    @discardableResult
    private func moveToFolder(selector: String, to folder: MailFolder,
                              source: MailEventSource = .user) -> Task<Void, Never> {
        triage.moveToFolder(selector: selector, to: folder, source: source)
    }
    @discardableResult
    private func applySpamLabel(selector: String, spam: Bool, reason: String? = nil,
                                source: MailEventSource = .user,
                                captureRetry: Bool = true) -> Task<Void, Never> {
        triage.applySpamLabel(selector: selector, spam: spam, reason: reason,
                              source: source, captureRetry: captureRetry)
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
        let ops = undoModel.popForUndo()
        guard !ops.isEmpty else { return }
        Task { for o in ops { await self.triage.applyInverse(o) } }
    }

    @discardableResult
    func setFlag(_ on: Bool, messageID id: String) -> Task<Void, Never> {
        optimisticFlagState[id] = on   // menus read the effective state before notmuch commits
        return applyTags(add: on ? ["flagged"] : [], remove: on ? [] : ["flagged"], to: selector(message: id))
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
        let sub = knownSubscription(for: m)
        return MessageActions(isUnread: effectiveIsUnread(m),
                       isFlagged: effectiveIsFlagged(m),
                       isDraft: m.isDraft,
                       inSpamContext: isSpamContext(sidebarSelection),
                       inSnoozedContext: sidebarSelection == .snoozed,
                       // Message state OR view context: a Trash-folder view shows
                       // externally-trashed mail with no local `deleted` tag.
                       isTrashed: m.isTrashed || isTrashContext(sidebarSelection),
                       isFallen: m.tags.contains(FallenEngine.fallenTag) || sidebarSelection == .fallen,
                       scope: scope,
                       hasKnownSubscription: sub != nil,
                       isUnsubscribed: sub?.unsubscribed == true,
                       // The reader always has exactly one real message in hand —
                       // the abuse report needs its raw bytes.
                       isSingleMessage: true,
                       // Grey Report Spam… when the forensics already know there is
                       // nowhere real to send one (nil = unknown → stays enabled).
                       reportAbuseEnabled: abuseReportEngine.reportability(for: m) ?? true,
                       pendingHandOffNote: sub.flatMap { unsubscribeEngine.acknowledgedHandOffs[$0.id]?.label },
                       flocksEnabled: llm.isConfigured,
                       currentKind: MailKind.allCases.first { m.tags.contains($0.tag) },
                       // Labels: the reader holds a real message, so its files
                       // say which labels it carries (overlay applied, so one
                       // just applied is already checked).
                       userFoldersAvailable: !userFolders(forMessageFiles: m.filenames).isEmpty,
                       currentFolders: membershipOverlay.labels(forMessageID: m.id, files: m.filenames,
                                                          folders: userFolders(forMessageFiles: m.filenames))
                           .map(\.relativePath))
    }

    /// The account the current VIEW is about, when the sidebar names one — an
    /// account row, one of its folders, or a synthetic label container.
    ///
    /// Lets a list surface scope its Label menu without resolving any files: a
    /// `ThreadSummary` carries no filenames, and a per-row notmuch query would
    /// land on the list-reload hot path. nil in a unified/smart view, where the
    /// selection genuinely may span accounts and the menu falls back to
    /// per-account submenus.
    var accountMaildirInContext: String? {
        switch sidebarSelection {
        case .account(let id)?:
            return accounts.first(where: { $0.id == id })?.maildir
        case .folder?, .vfolder?:
            let maildir = sidebarSelection?.folderMaildir
            return accounts.contains(where: { $0.maildir == maildir }) ? maildir : nil
        default:
            return nil
        }
    }

    /// The custom folders that could serve as labels for a message, resolved
    /// from the account its files live in. Empty when the message's account
    /// has no custom folders (nothing to label with) or can't be resolved.
    func userFolders(forMessageFiles files: [String]) -> [MailFolder] {
        guard let maildir = MessageFolders.locations(files: files).first?.accountMaildir,
              let account = accounts.first(where: { $0.maildir == maildir })
        else { return [] }
        return folders(forAccountID: account.id).filter(\.isUserFolder)
    }

    /// Thread-row variant (list surfaces). The row's `ThreadSummary` already
    /// carries the optimistic-read overlay when rebuilt on right-click; the
    /// overlay is applied again here so a caller with a stale summary still
    /// gets the live answer.
    func messageActions(for t: ThreadSummary, count: Int = 1) -> MessageActions {
        // A multi-selection spans many senders — there is no single list to
        // leave, so Unsubscribe stays off the menu.
        let sub = count == 1 ? knownSubscription(for: t) : nil
        return MessageActions(isUnread: optimisticallyRead.contains(t.id) ? false : t.isUnread,
                       isFlagged: t.isFlagged,
                       isDraft: t.isDraftOnly,
                       inSpamContext: isSpamContext(sidebarSelection),
                       inSnoozedContext: sidebarSelection == .snoozed,
                       isTrashed: t.tags.contains("deleted") || isTrashContext(sidebarSelection),
                       isFallen: t.tags.contains(FallenEngine.fallenTag) || sidebarSelection == .fallen,
                       scope: .thread,
                       count: count,
                       hasKnownSubscription: sub != nil,
                       isUnsubscribed: sub?.unsubscribed == true,
                       // A one-message thread DOES name one message: `topMessageID`.
                       // Only a multi-message thread is ambiguous about whose
                       // headers would be reported.
                       isSingleMessage: count == 1 && t.total == 1,
                       // Cache-only here (a summary row carries no file path); a
                       // miss kicks a background resolve and stays enabled.
                       reportAbuseEnabled: count == 1 && t.total == 1
                           ? (abuseReportEngine.reportability(messageID: t.topMessageID) ?? true)
                           : true,
                       pendingHandOffNote: sub.flatMap { unsubscribeEngine.acknowledgedHandOffs[$0.id]?.label },
                       flocksEnabled: llm.isConfigured,
                       // A multi-selection can span mixed kinds — the clicked row's
                       // kind would lie about the rest, so disable nothing.
                       currentKind: count == 1 ? MailKind.allCases.first { t.tags.contains($0.tag) } : nil,
                       // A row can apply AND remove labels, including across a
                       // multi-selection. It doesn't need to know how many
                       // copies a message has — TriageEngine decides per
                       // message at execution time whether a removal is an
                       // expunge or a move to the archive. `currentFolders` is
                       // left empty because a ThreadSummary carries no
                       // filenames: resolving them per row would put a second
                       // notmuch query on the list-reload hot path.
                       userFoldersAvailable: accounts.contains { !folders(forAccountID: $0.id)
                           .filter(\.isUserFolder).isEmpty })
    }

    /// The recorded subscription behind a message's sender (exact address
    /// key) — the oracle's `hasKnownSubscription` input and the Unsubscribe
    /// surfaces' action payload.
    func knownSubscription(for m: ParsedMessage) -> Subscription? {
        subscriptions.items[m.from.address.lowercased()]
    }

    /// Correct a message's Flock: re-file it (user = ground truth) and, when `remember`,
    /// pin the sender to this kind so future mail files here without a model guess. A
    /// local metadata edit — an interactive-lane tag write, then a list re-query so the
    /// message leaves its old Flock and the sidebar badges follow.
    func setMessageKind(messageID mid: String, kind: MailKind, sender: String?, remember: Bool) {
        if remember, let sender, !sender.isEmpty { senderKinds.set(sender, kind) }
        Task {
            await assistant.userSetKind(messageID: mid, kind: kind)
            inboxVersion += 1
            refreshUnreadCounts()
        }
    }

    /// Thread-row variant: summaries carry display AUTHORS, not addresses, so
    /// match the recorded sender NAME against the author list (heuristic; only
    /// senders the user has opened are in the store). Most-recently-seen wins
    /// when several match.
    func knownSubscription(for t: ThreadSummary) -> Subscription? {
        subscriptions.all.first { t.authors.localizedCaseInsensitiveContains($0.senderName) }
    }
    @discardableResult
    func setUnread(_ on: Bool, messageID id: String) -> Task<Void, Never> {
        if on { optimisticallyRead.remove(id) }   // explicit "mark unread" wins over an optimistic read
        return applyTags(add: on ? ["unread"] : [], remove: on ? [] : ["unread"], to: selector(message: id))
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
            await Task.detached(priority: .userInitiated) {   // off main (#21): attachments run to MBs
                do { try data.write(to: url) } catch {
                    DebugLog.log("save attachment failed: \(error.localizedDescription)")
                }
            }.value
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
            var paths = await Self.existingFiles(knownFiles)
            if paths.isEmpty {
                paths = await Self.existingFiles((try? await notmuch.files(matching: NotmuchClient.idTerm(messageID))) ?? [])
            }
            guard let source = paths.first else {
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
            await Task.detached(priority: .userInitiated) {   // off main (#21)
                do { try Data(contentsOf: URL(fileURLWithPath: source)).write(to: url) }
                catch { DebugLog.log("export .eml failed: \(error.localizedDescription)") }
            }.value
        }
    }

    /// The paths that still exist, stat'ed off main (#21).
    nonisolated static func existingFiles(_ paths: [String]) async -> [String] {
        guard !paths.isEmpty else { return [] }
        return await Task.detached(priority: .userInitiated) {
            paths.filter { FileManager.default.fileExists(atPath: $0) }
        }.value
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
        // Stat + read the whole message file off main (#21) — it can be MBs.
        return await Task.detached(priority: .userInitiated) { () -> RawMessageSource.Content? in
            guard let path = paths.first(where: { FileManager.default.fileExists(atPath: $0) }) else { return nil }
            return RawMessageSource.load(path: path)
        }.value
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
        if AppDefaults.store.bool(forKey: Self.composeNewInWindowKey),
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

    /// MCP compose-with-template: a fresh draft built the way `newDraft()`
    /// builds one (signature body, prefill baseline), carrying the template as
    /// a PENDING insertion — ComposeView's onAppear performs it through the
    /// composer's own `insertTemplate` path (embeds, auto-vars, only-empty
    /// To/Cc/subject prefill, the footer fill flow), so MCP and the slash menu
    /// share one insertion rulebook. Routed through `startNewDraft` so the
    /// windowed-vs-panel preference holds.
    func newDraft(applying template: Template, to: [EmailAddress] = [],
                  cc: [EmailAddress] = [], bcc: [EmailAddress] = [],
                  subject: String = "") {
        let account = sendingAccount
        let draft = ComposeDraft(to: to, cc: cc, bcc: bcc, subject: subject,
                                 body: DraftBody.newMessage(signature: signatureBody(for: account)),
                                 fromAddress: account?.address)
        draft.markBodyAsPrefill()
        draft.pendingTemplateID = template.id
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

    /// Forward the current selection from anywhere (Message ▸ Forward) — the
    /// same target resolution as `replyToSelection`.
    func forwardSelection() {
        guard composeDraft == nil, let id = selectedMessageID else { return }
        Task {
            guard let thread = try? await notmuch.showThread(messageID: id),
                  !thread.isEmpty else { return }
            let target = focusedMessageID.flatMap { fid in thread.first { $0.id == fid } }
                ?? replyTarget(in: thread)
            if let target { forward(target) }
        }
    }

    /// The message the reader is showing for the current selection — the
    /// focused sub-message when one is singled out, else the newest of the
    /// thread (the `exportSelectedMessage` resolution). Backs the menu-bar
    /// inspection verbs (View ▸ View Raw Source), which need a subject the
    /// selection id alone can't provide.
    func selectedReaderMessage() async -> ParsedMessage? {
        guard let id = selectedMessageID,
              let thread = try? await notmuch.showThread(messageID: id),
              !thread.isEmpty else { return nil }
        return focusedMessageID.flatMap { fid in thread.first { $0.id == fid } } ?? thread.last
    }

    // MARK: - Subscriptions / unsubscribe

    /// The unsubscribe subsystem (decomposition cut #10): harvesting, click
    /// matching, the one-click POST, the DNS-blackhole preflight + blocked
    /// sheet flow, and the blocked-page webhook all live on the engine
    /// (`Backend/Net/UnsubscribeEngine.swift`). The blocked-sheet request is
    /// the engine's own published state — the sheet host observes the engine
    /// (`.environmentObject(state.unsubscribeEngine)`), not AppState.
    private(set) lazy var unsubscribeEngine = UnsubscribeEngine(
        subscriptions: subscriptions,
        hooks: .init(
            stashCurrent: { [weak self] in self?.stashCurrent() },
            presentDraft: { [weak self] in self?.composeDraft = $0 },
            sendingAccountAddress: { [weak self] in self?.sendingAccount?.address },
            openInBrowser: { NSWorkspace.shared.open($0) }))

    /// The abuse-report subsystem (0.0.57) — the tier below unsubscribe, for
    /// mail whose unsubscribe is dead. Like the unsubscribe engine it owns its
    /// own sheet request, so a report invalidates one sheet node rather than
    /// every AppState observer (`.environmentObject(state.abuseReportEngine)`).
    private(set) lazy var abuseReportEngine = AbuseReportEngine(
        notmuch: notmuch,
        store: abuseReports,
        hooks: .init(
            accounts: { [weak self] in self?.accounts ?? [] },
            mailServer: { [weak self] in self?.mailServer(for: $0) },
            smtpAuth: { [weak self] account, server in
                guard let self else { throw AbuseReportEngine.AppGoneError() }
                return try await self.outbox.smtpAuth(for: account, server: server)
            },
            spamCopAddress: { SpamCopSubmission.Setting.address }))

    /// Open the review sheet for a message. Local reads only — nothing is sent
    /// until the sheet's Send button (SECURITY.md egress row 13).
    func reportAbuse(messageID id: String) {
        Task { await abuseReportEngine.prepareReport(messageID: id) }
    }

    // Verb forwarders to the engine (DESIGN.md blesses these) — the reader,
    // list, and Subscriptions tab keep dispatching through AppState.
    func noteSubscription(_ m: ParsedMessage) { unsubscribeEngine.noteSubscription(m) }
    /// Reader link clicks route through the engine BEFORE opening: a click on
    /// the sender's known unsubscribe target IS the hand-off (preflight +
    /// blocked sheet). Returns true when the engine consumed the click and
    /// owns opening it — the web view must not also open a (possibly dead) tab.
    @discardableResult
    func handleUnsubscribeClick(_ url: URL, in message: ParsedMessage?) -> Bool {
        unsubscribeEngine.handleUnsubscribeClick(url, in: message)
    }
    /// ONE unsubscribe implementation, N entry points (drawer row, message
    /// menus, reader toolbar + header pill): one-click with preflight when the
    /// list offers it, else the preflighted browser hand-off, else mailto.
    func unsubscribe(_ sub: Subscription) {
        unsubscribeEngine.unsubscribe(sub.info,
                                      from: EmailAddress(name: sub.senderName, address: sub.senderEmail))
    }

    // MARK: - Contact cards

    /// Show all mail involving this person (contact-card action).
    func filterMail(involving address: String) {
        searchText = address
        commitSearchTextNow()
    }

    /// True if the message was sent by one of the user's own accounts —
    /// including their send-as identities, so mail sent as an alias still
    /// reads as yours — and reply targets the latest message from the *other*
    /// party, not your own last send.
    func isFromMe(_ m: ParsedMessage) -> Bool {
        accounts.contains { $0.sends(as: m.from.address) }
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
        // The reply arithmetic is pure and pinned (ReplyBuilder /
        // ReplyBuilderTests): reply FROM the account that SENT it (if it was
        // one of mine) else the one that RECEIVED it — where "the account"
        // now includes its send-as identities, so mail addressed to an alias
        // replies AS that alias (To/Cc/Delivered-To, case-insensitive). Falls
        // back to the default sending account. To/Cc never include any of my
        // own addresses (identities included), deduped, order preserved.
        let addressBook = accounts.map(ReplyBuilder.AccountAddresses.init)
        let resolved = ReplyBuilder.resolveFrom(
            accounts: addressBook,
            sender: m.from.address,
            recipients: (m.to + m.cc + m.deliveredTo).map(\.address))
        let fromAccount = resolved.flatMap { r in
            accounts.first { $0.address.caseInsensitiveCompare(r.primary) == .orderedSame }
        } ?? sendingAccount
        let recipients = ReplyBuilder.recipients(
            replyingTo: m.from, to: m.to, cc: m.cc, all: all,
            own: ReplyBuilder.ownAddresses(addressBook))

        let draft: ComposeDraft
        if m.isHTML {
            // An HTML original rides the draft opaquely and goes out VERBATIM
            // under an attribution line + <blockquote> (0.0.55) — the same
            // carry the forward path uses, with quote framing instead of the
            // forwarded-message header. The editor holds only the user's own
            // words + signature; the band below offers a one-way "Edit as
            // text" melt for quote trimming.
            draft = ComposeDraft(
                to: recipients.to,
                cc: recipients.cc,
                subject: subject,
                // The signature is the ACCOUNT's even when replying as an
                // identity — identity-level signatures are a future feature.
                body: DraftBody.newMessage(signature: signatureBody(for: fromAccount)),
                fromAddress: fromAccount?.address,
                fromIdentity: resolved?.identity,
                inReplyTo: m.id,
                references: m.references.isEmpty ? [m.id] : m.references + [m.id])
            draft.forwardedOriginal = ForwardedOriginal(
                of: m,
                html: HTMLSanitizer.forwardableHTML(m.body),
                plain: HTMLSanitizer.plainText(from: m.body),
                kind: .replyQuote)
        } else {
            // A plain-text original: the quoted text IS the original, so it
            // stays in the editor where the user can trim it.
            draft = ComposeDraft(
                to: recipients.to,
                cc: recipients.cc,
                subject: subject,
                body: DraftBody.replyOrForward(signature: signatureBody(for: fromAccount),
                                               quote: quotedHeader(for: m)),
                fromAddress: fromAccount?.address,
                fromIdentity: resolved?.identity,
                inReplyTo: m.id,
                references: m.references.isEmpty ? [m.id] : m.references + [m.id])
        }
        draft.markBodyAsPrefill()
        composeDraft = draft
        loadCarriedInlineImages(into: draft, from: m)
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
        loadCarriedInlineImages(into: draft, from: m)
        // A forward carries the original's files: the chips PLUS orphan images
        // (no Content-ID — the iPhone-photo shape; before 0.0.57 these were in
        // neither list, so the forward of a photo mail went out empty — the
        // 2026-08-03 field find). Bytes load async via notmuch; the draft is a
        // reference type, so the chips appear as they land — same staging as a
        // manual attach.
        let carried = m.forwardableAttachments
        guard !carried.isEmpty else { return }
        Task {
            let attachments = await Self.forwardedAttachments(of: carried, messageID: m.id) { id, part in
                try await notmuch.attachmentData(messageID: id, partID: part)
            }
            // Carried files are prefill, not user content — a comment-less
            // forward still reads as blank to the send confirmation.
            draft.prefillAttachmentIDs.formUnion(attachments.map(\.id))
            draft.attachments.append(contentsOf: attachments)
        }
    }

    /// Embedded images a carried original's HTML shows via cid: — loaded async
    /// after the composer opens, then merged into the outgoing message as
    /// inline parts under their original Content-IDs. Shared by reply (0.0.55)
    /// and forward; a draft without a carried original is a no-op.
    private func loadCarriedInlineImages(into draft: ComposeDraft, from m: ParsedMessage) {
        guard let fwd = draft.forwardedOriginal, !m.inlineParts.isEmpty else { return }
        Task {
            let images = await Self.forwardedInlineImages(of: m, referencedIn: fwd.html) { id, part in
                try await notmuch.attachmentData(messageID: id, partID: part)
            }
            guard !images.isEmpty, var updated = draft.forwardedOriginal else { return }
            updated.inlineImages = images
            draft.forwardedOriginal = updated
            // If the bytes landed AFTER the draft left the live surfaces
            // (scheduled or minimized before the async load finished), no
            // autosave observer will persist them — a relaunch would fire a
            // husk with broken cid: images (review find). Persist explicitly;
            // guarded on membership so a discarded draft can't resurrect.
            if scheduledSends.drafts.contains(where: { $0.id == draft.id })
                || minimizedDrafts.contains(where: { $0.id == draft.id }) {
                draftStore.save(draft)
            }
        }
    }

    /// Assemble a forward's staged attachments: filename/MIME carried over from
    /// the original's parts (chips + synthetic-named orphan images — see
    /// `ParsedMessage.forwardableAttachments`), bytes loaded per part (the
    /// same notmuch path the attachment chips use). A part whose bytes can't
    /// load is skipped — never attach an empty file — and order is preserved.
    nonisolated static func forwardedAttachments(
        of attachments: [Attachment], messageID: String,
        dataFor: (String, Int) async throws -> Data
    ) async -> [ComposeAttachment] {
        var result: [ComposeAttachment] = []
        for att in attachments {
            guard let data = try? await dataFor(messageID, att.partID), !data.isEmpty else { continue }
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
        let lower = html.lowercased()
        for part in m.inlineParts
        where lower.contains("cid:\(part.contentID.lowercased())") && seen.insert(part.contentID).inserted {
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
        // A held or in-flight send owns this draft: its synced copy can still
        // show in the list until the send discards it. Opening it would give
        // a second editor on a message that's already going out — edits lost
        // (queueSend ignores the same UUID) or, for a foreign draft opened
        // under a fresh UUID, a second send. Undo on the toast is the way
        // back into the draft while the hold is open.
        if let pending = pendingSend(forDraftMessageID: m.id) {
            pending.editBlockedNotice = UndoModel.Notice(text: pending.canUndo
                ? "This message is sending \u{2014} click Undo to edit it."
                : "This message is already being sent.")
            return nil
        }
        if let live = liveComposeSession(forDraftMessageID: m.id) {
            if windowedDrafts[live.id] != nil { return live.id }
            if composeDraft?.id != live.id { reopen(live) }
            return nil
        }
        // The server copy of a SCHEDULED send (it syncs to Drafts like any
        // draft): open the engine's session KEEPING the schedule (ruling
        // 2026-07-30) — a cold DraftOpener re-open here would mean two live
        // copies of one draft.
        if let uuid = DraftOpener.draftUUID(fromMessageID: m.id),
           scheduledSends.drafts.contains(where: { $0.id == uuid }) {
            openScheduledDraft(uuid)
            return nil
        }
        stashCurrent()
        let file = MaildirMessage.locatableFile(m.filenames)
        let headers = file.flatMap { MaildirMessage.rawHeaders(atPath: $0) } ?? [:]
        let draft = DraftOpener.compose(
            from: m,
            headers: headers,
            accounts: accounts,
            accountMaildir: file.flatMap(MaildirMessage.folderLocation)?.accountMaildir,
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
        let file = MaildirMessage.locatableFile(m.filenames)
        let headers = file.flatMap { MaildirMessage.rawHeaders(atPath: $0) } ?? [:]
        discard(DraftOpener.compose(
            from: m,
            headers: headers,
            accounts: accounts,
            accountMaildir: file.flatMap(MaildirMessage.folderLocation)?.accountMaildir,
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
    /// The held or in-flight send that owns a draft message, matched the same
    /// way as `liveComposeSession`: by embedded UUID or foreign origin.
    func pendingSend(forDraftMessageID mid: String) -> PendingSend? {
        let uuid = DraftOpener.draftUUID(fromMessageID: mid)
        return pendingSends.first { pending in
            guard let d = pending.draft else { return false }
            return d.id == uuid || d.origin?.messageID == mid
        }
    }

    private func liveComposeSession(forDraftMessageID mid: String) -> ComposeDraft? {
        let uuid = DraftOpener.draftUUID(fromMessageID: mid)
        func owns(_ d: ComposeDraft) -> Bool { d.id == uuid || d.origin?.messageID == mid }
        if let d = composeDraft, owns(d) { return d }
        return minimizedDrafts.first(where: owns) ?? windowedDrafts.values.first(where: owns)
    }

    /// Collapse the open draft to a pill (keeping it) so the user can browse.
    /// Empty drafts are dropped rather than cluttering the tray.
    /// Forwarder — drafts popped out into their own window (see
    /// ComposeModel.windowedDrafts). NOT @Published here on purpose.
    var windowedDrafts: [UUID: ComposeDraft] {
        get { compose.windowedDrafts }
        set { compose.windowedDrafts = newValue }
    }

    func minimizeCompose() {
        guard let d = composeDraft else { return }
        composeDraft = nil
        guard !d.isEmpty else { return }
        // A SCHEDULED draft closes back to the Scheduled nest, never a pill
        // (Matt's ruling 2026-07-30, reversing the earlier cancel-on-edit
        // model): it never left the engine — closing the editor is just
        // putting it down. Edits are saved; the send stays booked, and if it
        // came DUE while being edited (fires defer for open drafts) it goes
        // out now rather than at the next sweep tick.
        if d.scheduledAt != nil {
            draftStore.save(d)
            serverSaveDraft(d)
            scheduledSends.processDue()
            return
        }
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
        scheduledSends.forget(draft.id) // a scheduled entry dies with its draft
        stopDraftAutosave(draft.id)     // a late debounce tick must not resurrect it
        draftStore.delete(draft.id)     // sent or discarded → drop the saved copy (attachments sidecar too)
        // Tombstone BEFORE the server delete: if the delete can't reach the
        // server (or an in-flight save would land after it), the post-sync
        // reconcile keeps killing every copy until the server has heard it —
        // without this, a discard during an outage came back as a ghost
        // thread item the reader could never get rid of (2026-08-07).
        draftTombstones.add(messageID: Self.draftMessageID(for: draft),
                            accountAddress: draft.fromAddress)
        serverDeleteDraft(draft)        // …and the server copy, if it was synced there
        purgeLocalDraftFiles(messageID: Self.draftMessageID(for: draft))   // …and any already-synced maildir copies, NOW
        outbox.supersedeOrigin(of: draft)      // …and the foreign original it was opened from
    }

    /// Remove a retired draft's local maildir copies immediately, not at the next
    /// sync. `Expunge Near` cleans them up eventually, but in the window between
    /// send and the next mbsync the thread view would still show the draft — and
    /// notmuch dedup can serve a STALE earlier save of it, which reads as "my sent
    /// email is missing a paragraph".
    private func purgeLocalDraftFiles(messageID mid: String,
                                      lane: NotmuchClient.Lane = .interactive) {
        Task {
            guard let paths = try? await notmuch.files(matching: NotmuchClient.idTerm(mid), lane: lane),
                  !paths.isEmpty else { return }
            let doomed = paths.filter { $0.hasPrefix("\(MbsyncConfig.maildirRoot)/") }
            let maildirCopies = !doomed.isEmpty
            await Task.detached(priority: .utility) {   // off main (#21)
                for p in doomed { try? FileManager.default.removeItem(atPath: p) }
            }.value
            // The index knew these files — whether we just removed them or a
            // sync already renamed/moved them from under us, the index is
            // stale either way: reindex unconditionally, or the ghost keeps
            // rendering off dead paths.
            guard maildirCopies else { return }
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
        if d.scheduledAt != nil {   // scheduled: back to the nest, not a pill
            draftStore.save(d)
            return
        }
        if !minimizedDrafts.contains(where: { $0.id == d.id }) { minimizedDrafts.append(d) }
        draftStore.save(d)
    }

    private func stashCurrent() { minimizeCompose() }

    // MARK: - Undo send (a short hold before SMTP fires)

    // MARK: - Scheduled send (Send Later, 0.0.55)

    /// The timing engine (wakes, sweep, launch catch-up, the Scheduled nest's
    /// list). Owns nothing about SMTP — its fire hook funnels into the one
    /// send path below (queueSend → performSend), 5s hold included.
    lazy var scheduledSends: ScheduledSendEngine = {
        let engine = ScheduledSendEngine()
        engine.hooks = ScheduledSendEngine.Hooks(
            saveDraft: { [weak self] in self?.draftStore.save($0) },
            fire: { [weak self] in await self?.fireScheduledSend($0) },
            notifyFailure: { NestNotifier.postScheduledSendFailed(subject: $0, error: $1) },
            isDraftBusy: { [weak self] id in
                self?.composeDraft?.id == id || self?.windowedDrafts[id] != nil
            })
        return engine
    }()

    /// Open a scheduled draft for viewing/editing WITHOUT unscheduling
    /// (Matt's ruling 2026-07-30, reversing the earlier Gmail cancel-on-edit
    /// model): the entry stays in the engine, the send stays booked (fires
    /// defer while it's open), the composer footer shows the time with
    /// Send Now / Cancel Send, and closing returns it to the nest — no pill.
    func openScheduledDraft(_ id: UUID) {
        guard let draft = scheduledSends.drafts.first(where: { $0.id == id }) else { return }
        reopen(draft)
    }

    /// The open composer's "Cancel Send": unschedule in place — the draft
    /// stays open and becomes an ordinary draft (the footer flips back to
    /// Send / Send Later live via scheduledAt's publisher).
    func unscheduleOpenDraft(_ draft: ComposeDraft) {
        _ = scheduledSends.cancel(draft.id)
    }

    /// Schedule the composer's draft for later (Send ▸ Send Later). The
    /// composer has already validated (recipients/account/blank/attachments —
    /// at SCHEDULE time, while the user can fix things); assembly waits for
    /// fire time so the draft record stays the single truth. The composer
    /// closes now, exactly like queueSend.
    func scheduleSend(_ draft: ComposeDraft, at date: Date) {
        draft.sendError = nil
        if composeDraft?.id == draft.id { composeDraft = nil }
        windowedDrafts[draft.id] = nil
        minimizedDrafts.removeAll { $0.id == draft.id }
        stopDraftAutosave(draft.id)     // closed for editing; the engine owns it now
        scheduledSends.schedule(draft, at: date)
        // The booking ceremony — the only confirmation the user gets, since
        // the composer just closed. Auto-dismisses; a fresh booking replaces
        // a lingering toast (the id check keeps the old task from clearing it).
        let toast = ScheduledToast(id: UUID(), fireDate: date)
        scheduledToast = toast
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            if self?.scheduledToast?.id == toast.id { self?.scheduledToast = nil }
        }
    }

    /// Cancel a scheduled send back to an editable draft. `toComposer` opens
    /// it (the nest's Edit verb — Gmail model: editing cancels the schedule);
    /// otherwise it returns to the pill tray.
    /// The nest's "Cancel Schedule": unbook the send, the draft returns to
    /// the pill tray as an ordinary draft. (Opening for EDIT keeps the
    /// schedule — `openScheduledDraft`; unscheduling in an open composer is
    /// `unscheduleOpenDraft`.)
    func cancelScheduledSend(_ id: UUID) {
        guard let draft = scheduledSends.cancel(id) else { return }
        if !minimizedDrafts.contains(where: { $0.id == draft.id }) {
            minimizedDrafts.append(draft)
        }
    }

    /// A scheduled fire: re-resolve the account (it can be gone days later),
    /// assemble NOW (the record was the truth until this moment), and queue
    /// through the standard 5s hold — toast, undo, and the messageSent
    /// workflow trigger all ride for free. Failure parks the draft back in
    /// the Scheduled nest with an error badge + banner; it never reopens a
    /// composer into an unattended session.
    ///
    /// Account resolution is EXACT — never the default-account fallback the
    /// interactive path uses: silently sending scheduled mail through a
    /// different account than the user chose is worse than not sending
    /// (review find, 2026-07-30). The composer stamps the resolved account
    /// at schedule time, so a nil/missing match here means it was deleted.
    private func fireScheduledSend(_ draft: ComposeDraft) async {
        guard let account = accounts.first(where: { $0.id == draft.fromAddress }),
              mailServer(for: account) != nil else {
            scheduledSends.parkFailed(draft, error: "The sending account is no longer configured.")
            return
        }
        // Mailing-list chips resolve NOW, against the current roster (the
        // whole point of send-time expansion) — so the same staleness that
        // can hit the account can hit a list. A deleted or emptied list
        // parks, exactly like the account: silently sending to nobody (or
        // to fewer people than the chip promised) is worse than not sending.
        let resolveList: (UUID) -> [EmailAddress]? = { [weak self] in self?.mailingLists.members(for: $0) }
        let refs = draft.allListRefs
        if let missing = MailingListExpansion.unresolved(refs, resolve: resolveList).first {
            scheduledSends.parkFailed(draft, error: "The mailing list \u{201C}\(missing.name)\u{201D} no longer exists.")
            return
        }
        if MailingListExpansion.expand(draft.to + draft.cc + draft.bcc, refs: refs,
                                       resolve: resolveList).isEmpty {
            scheduledSends.parkFailed(draft, error: "This message has no recipients \u{2014} its mailing list is empty.")
            return
        }
        // CLAIM the record before the hold: scheduledAt clears and persists
        // NOW, so a crash anywhere between here and discard() restores the
        // draft as a pill, never as an auto-refiring overdue send (the
        // duplicate-send window the review closed). The pending carries
        // isScheduledFire so the failure path still knows to park.
        draft.scheduledAt = nil
        draftStore.save(draft)
        let outgoing = OutgoingContent.outgoing(from: draft, account: account,
                                                listMembers: resolveList)
        queueSend(outgoing, account: account, draft: draft, isScheduledFire: true)
    }

    /// How long a send is held before SMTP actually fires. Fixed on purpose —
    /// no setting, per Vireo minimalism.
    static let sendHoldDuration: TimeInterval = 5   // short: the toast reads as done, Undo is the escape hatch

    /// Send clicked: close the composer NOW and hold the message for a short
    /// undo window (the "Sending — Undo" toast). On expiry the existing
    /// `sendMessage` path fires; Undo reopens the composer with the draft
    /// intact; a failure after the composer is gone reopens it with the error
    /// in its status line. The draft is snapshotted to disk first so a crash
    /// during the hold restores it as a pill instead of losing the mail.
    func queueSend(_ outgoing: Mailer.Outgoing, account: Account, draft: ComposeDraft,
                   isScheduledFire: Bool = false) {
        // One draft, one send. A second Send for a draft that is already held
        // or in flight is a no-op: the compose panel stays hit-testable while
        // it slides out, so a click landing where Send just was (or a double
        // ⌘↩) queued a second hold and delivered the message twice (owner
        // report, 2026-12-12). Undo removes the pending, so Undo → Send still
        // works; a sent draft is discarded, so its id never comes back.
        guard !pendingSends.contains(where: { $0.id == draft.id }) else {
            DebugLog.log("send: ignored duplicate queueSend for draft \(draft.id)")
            return
        }
        draft.sendError = nil
        if composeDraft?.id == draft.id { composeDraft = nil }
        windowedDrafts[draft.id] = nil          // its window auto-closes (ComposeWindowView)
        minimizedDrafts.removeAll { $0.id == draft.id }
        draftStore.save(draft)

        let pending = PendingSend(draft: draft, outgoing: outgoing, account: account,
                                  fireDate: Date().addingTimeInterval(Self.sendHoldDuration),
                                  isScheduledFire: isScheduledFire)
        pendingSends.append(pending)
        pending.countdown = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.sendHoldDuration * 1_000_000_000))
            guard !Task.isCancelled else { return }   // undone or quit-flushed
            await self?.performSend(pending)
        }
    }

    /// Stop a held send (toast Undo / ⌘Z) and put the composer back exactly as
    /// it was — or, for a draftless send (RSVP), just cancel and let its
    /// `onUndone` hook roll back. No-ops once SMTP is in flight.
    func undoSend(_ pending: PendingSend) {
        guard pending.canUndo else { return }
        pending.countdown?.cancel()
        pendingSends.removeAll { $0.id == pending.id }
        if let draft = pending.draft {
            // Undoing a scheduled fire's hold means "stop — let me at it":
            // the schedule cancels (Gmail model — editing a scheduled draft
            // always unschedules) and the composer opens.
            if draft.scheduledAt != nil {
                draft.scheduledAt = nil
                draftStore.save(draft)
            }
            reopen(draft)
        } else {
            pending.onUndone?()
        }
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
            if let draft = pending.draft {
                discard(draft)                  // local/server/store draft copies are obsolete
            }
            pendingSends.removeAll { $0.id == pending.id }
        } catch {
            pendingSends.removeAll { $0.id == pending.id }
            if let draft = pending.draft {
                // A scheduled fire's failure parks back in the Scheduled nest
                // (error badge + banner) — reopening a composer at 3am into an
                // unattended session helps nobody. Interactive sends keep the
                // reopen-with-error behavior. Keyed off the pending's flag:
                // the draft's scheduledAt was already claimed at fire time.
                if pending.isScheduledFire {
                    scheduledSends.parkFailed(draft, error: "Send failed: \(error.localizedDescription)")
                    return
                }
                draft.sendError = "Send failed: \(error.localizedDescription)"
                reopen(draft)
            } else {
                // Draftless (RSVP): no composer to reopen — the hook rolls the
                // optimistic state back so the UI is honest about the failure.
                DebugLog.log("draftless send failed: \(error.localizedDescription)")
                pending.onFailure?(error.localizedDescription)
            }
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
                if let draft = pending.draft { discard(draft) }
            } catch {
                DebugLog.log("quit-flush send failed: \(error.localizedDescription)")
                if let draft = pending.draft {
                    draftStore.save(draft)
                } else {
                    pending.onFailure?(error.localizedDescription)   // roll back the RSVP record
                }
            }
        }
        let deadline = Date().addingTimeInterval(15)
        while pendingSends.contains(where: { $0.phase == .sending }), Date() < deadline {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        pendingSends.removeAll()
    }

    // MARK: - Calendar invite RSVP (the reader's invite bar)

    /// RSVP to a calendar invite: record the response optimistically (the bar
    /// flips to "Accepted ✓" now), build the iMIP METHOD:REPLY message, and
    /// hold it in the standard undo-send window — the same PendingSend toast a
    /// composed send gets. Undo (toast / ⌘Z) or a send failure clears the
    /// recorded response, so the bar never claims a reply that didn't go out.
    /// Choosing a different response within the hold REPLACES the counting
    /// send (one reply per decision, not one per click). Thin intent — the
    /// pure assembly lives on `CalendarInvite`, state on `CalendarRSVPStore`.
    func rsvp(_ response: CalendarInvite.Response, to invite: CalendarInvite, in message: ParsedMessage) {
        guard let organizer = invite.organizer, !organizer.address.isEmpty,
              !invite.uid.isEmpty else { return }
        // Identity: the ATTENDEE-listed address — each account's own address
        // or one of its send-as identities, account-major, primary first, so
        // an invite sent to an alias RSVPs as that alias — else the address
        // that received the invite mail, else the default sender (forwarded
        // invites — servers accept a REPLY from an unlisted attendee by
        // adding them).
        let resolved = CalendarInvite.rsvpAccountAddress(
            accountAddresses: accounts.flatMap { [$0.address] + $0.identities.map(\.address) },
            attendees: invite.attendees,
            messageRecipients: (message.to + message.cc + message.deliveredTo).map(\.address),
            defaultAddress: sendingAccount?.address)
        guard let address = resolved,
              let account = accounts.first(where: { $0.sends(as: address) })
        else { return }

        let uid = invite.uid
        // A changed mind within the hold: cancel the still-counting reply.
        if let prior = pendingSends.first(where: { $0.calendarUID == uid && $0.canUndo }) {
            prior.countdown?.cancel()
            pendingSends.removeAll { $0.id == prior.id }
        }
        calendarRSVPs.record(response, uid: uid, account: account.address)

        let outgoing = CalendarInvite.rsvpOutgoing(
            invite: invite, response: response,
            // `address` may be a send-as identity — the REPLY's From and
            // ATTENDEE line must match what the organizer invited.
            from: account.outgoingFrom(as: address),
            organizer: EmailAddress(name: organizer.name, address: organizer.address),
            inReplyTo: message.id)
        let pending = PendingSend(outgoing: outgoing, account: account,
                                  fireDate: Date().addingTimeInterval(Self.sendHoldDuration),
                                  calendarUID: uid)
        pending.onUndone = { [weak self] in self?.calendarRSVPs.clear(uid: uid) }
        pending.onFailure = { [weak self] _ in self?.calendarRSVPs.clear(uid: uid) }
        pendingSends.append(pending)
        pending.countdown = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.sendHoldDuration * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.performSend(pending)
        }
    }

    /// Resolve + parse a message's calendar part: the inline ICS text when
    /// notmuch's show JSON carried it, else a part fetch. Reader-open path (a
    /// user gesture) → the default interactive lane is correct.
    func calendarInvite(for m: ParsedMessage) async -> CalendarInvite? {
        guard let part = m.calendarPart else { return nil }
        if let inline = part.inline { return CalendarInvite.parse(inline) }
        guard let data = try? await notmuch.attachmentData(messageID: m.id, partID: part.partID) else { return nil }
        return CalendarInvite.parse(String(decoding: data, as: UTF8.self))
    }

    /// Hand the invite's .ics to the system default calendar app (Calendar /
    /// Fantastical) — the same temp-file path attachments use. This is the
    /// whole "calendar integration": no calendar UI in Vireo (ROADMAP.md).
    func openInviteInCalendar(_ invite: CalendarInvite, message: ParsedMessage) {
        Task {
            guard let part = message.calendarPart else { return }
            let ics: String
            if let inline = part.inline {
                ics = inline
            } else if let data = try? await notmuch.attachmentData(messageID: message.id, partID: part.partID) {
                ics = String(decoding: data, as: UTF8.self)
            } else { return }
            let base = part.filename ?? "\(invite.summary.isEmpty ? "invite" : invite.summary).ics"
            let filename = base.lowercased().hasSuffix(".ics") ? base : base + ".ics"
            AttachmentOpener.open(data: Data(ics.utf8), filename: filename)
        }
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
