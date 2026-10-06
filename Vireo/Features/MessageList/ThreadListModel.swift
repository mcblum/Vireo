import SwiftUI
import Combine

/// The message list's data (#29 — extracted from `MessageListView`, ARCHITECTURE-REVIEW-2026-10
/// §2.12): the loaded threads, the filtered/veiled visible rows and their badge map, expansion
/// and sub-message previews, the reply/wake bump and the L0 hide veil — plus the reload
/// pipeline that keeps them current (`ThreadListModel+Reload.swift`).
///
/// **Why an object, not `@State` on the view.** Every list commit used to be a pile of `@State`
/// writes on `MessageListView`, so each one re-ran the whole list body (the header, the View
/// chip, every modifier) on top of whatever the 7 environment objects it held were already
/// invalidating it for — 1–5 passes at ~30 ms each per commit (Debug, #18's measurement).
/// Now the table host (`ThreadListContent`) observes this model; the column shell observes only
/// what decides the scope, header and empty state, and a commit never re-renders it.
///
/// Only what a view draws is `@Published` (rows, badges, versions, expansion, the loading/cap
/// flags, the scroll target, reminder bells, label pills); the pipeline's bookkeeping (`threads`,
/// the veil, `dirty`, the per-query cache, the splice window) are plain properties, because a
/// change there reaches the screen only through `recompute()`. Writes that can repeat a value
/// are equality-guarded (DESIGN.md "AppState stays spare", rule 7).
@MainActor
final class ThreadListModel: ObservableObject {

    /// Holds the model for `MessageListView` without observing it — an ObservableObject
    /// with nothing `@Published`, so its `@StateObject` owner is never invalidated by it.
    @MainActor final class Owner: ObservableObject {
        let model = ThreadListModel()
    }

    // MARK: Inputs

    /// The store, bound by the owning view (`attach(to:)`) — a `@StateObject` can't read the
    /// environment at init. Weak: the app's AppState outlives every list.
    private(set) weak var state: AppState?
    private var subscriptions: Set<AnyCancellable> = []

    /// Bind the store once; later calls are no-ops. Label pills follow the membership index and
    /// its L0 overlay directly (they used to be re-derived on every list body pass).
    func attach(to state: AppState) {
        guard self.state !== state else { return }
        self.state = state
        subscriptions = []
        // `objectWillChange` fires BEFORE the write lands — hop a turn so the read sees it.
        state.membershipIndex.objectWillChange
            .merge(with: state.membershipOverlay.objectWillChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshFolderPills() }
            .store(in: &subscriptions)
    }

    // MARK: Published — what the table, footer and empty state draw

    /// The visible list: base threads narrowed by the filter chips, minus optimistically
    /// hidden rows. CACHED, recomputed only when the underlying data changes (`recompute()`) —
    /// never on selection.
    @Published private(set) var displayed: [ThreadSummary] = []
    /// threadID/messageID → assistant badge + preview line (`ListVerdicts`).
    @Published private(set) var verdicts: [String: AssistantBadge] = [:]
    @Published private(set) var messageCount = 0
    /// Bumps only when the cached rows change; `ThreadTableView` rebuilds its flat model on it.
    @Published private(set) var listVersion = 0
    /// Bumps when verdict badges change → reload visible rows, not a full rebuild.
    @Published private(set) var badgeVersion = 0
    /// A query-change search is in flight (the skeleton shows).
    @Published private(set) var isLoading = false
    /// Expanded threadIDs. A change re-badges (children carry their own summaries).
    @Published private(set) var expanded: Set<String> = [] {
        didSet { if expanded != oldValue { refreshVerdictsForNewRows() } }
    }
    /// threadID → messages (newest first). Kept for the session, across collapse/re-expand.
    @Published private(set) var previews: [String: [ParsedMessage]] = [:] {
        didSet { if previews != oldValue { refreshVerdictsForNewRows() } }
    }
    /// Expanded threads the user widened past the compact window ("Show all N
    /// messages" — ExpandedThreadWindow). Kept for the session, across
    /// collapse/re-expand, like `previews`.
    @Published var showAllThreads: Set<String> = []
    /// Row to scroll into view (query change / keyboard nav).
    @Published private(set) var scrollTarget: String?
    /// Mirror of ReminderStore's pending-reminder ids (the store is its own
    /// ObservableObject the table doesn't observe) — so the table's bells
    /// re-render when it changes. Fed by `applyReminders` (ReminderOverlayWiring).
    @Published private(set) var reminderIDs: Set<String> = []
    /// threadID → label leaf names for the row pills (0.0.74) — see `refreshFolderPills`.
    @Published private(set) var foldersByThread: [String: [String]] = [:]
    /// The user lifted the cap for this view (reset on folder/search change). Setting it
    /// re-queries uncapped.
    @Published var loadAll = false {
        didSet { if loadAll, !oldValue { Task { await reload() } } }   // "Load all" → re-query uncapped
    }
    /// A full search hit the limit (more exist beyond the window). Set by reload(), NOT
    /// derived from threads.count — triage removes rows scoped, which would otherwise drop
    /// the count below the cap and wrongly hide "Load all".
    @Published private(set) var listIsCapped = false

    /// The list is showing a capped window and more exist beyond it.
    var isCapped: Bool { !loadAll && listIsCapped }

    /// Flag/remind gesture pops — rows consume on the reload (IconPop).
    let pops = PopLedger()

    // MARK: Pipeline state (not drawn directly)

    /// ALL matched threads for the query.
    var threads: [ThreadSummary] = []
    /// Last query we showed results for.
    var loadedQuery = ""
    /// Last results per folder/search (instant switch-back).
    var threadsByQuery: [String: [ThreadSummary]] = [:]
    /// L0 veil: trashed/archived/moved rows, dropped instantly; pruned on reload.
    var optimisticallyHidden: Set<String> = [] {
        didSet { if optimisticallyHidden != oldValue { recompute() } }   // triage hide/restore
    }
    /// Threads touched by triage → reconcile just these, not the whole mailbox.
    var dirty: [ThreadSummary] = []
    /// Mirrors mailTicker.mailArrived to tell new mail from triage.
    var lastMailArrived = 0
    /// Newest sent-message time per thread, for the reply bump (see `bumped`).
    /// Refreshed by each full reload; empty outside inbox-flavored views.
    var sentThreadDates: [String: Date] = [:]
    /// Fired-wake times (topMessageID → date), same mirror pattern as `reminderIDs`:
    /// bumps woken threads to the top while unread-since-wake.
    var wakeDates: [String: Date] = [:]
    /// The DB revision the list last committed (full load or splice). nil until the
    /// first full commit, or when the probe fails — either way the next new-mail
    /// tick takes the full path and re-arms.
    var indexRevision: NotmuchClient.DatabaseRevision? = nil

    // MARK: Recompute

    /// Rebuild the cached view (filtered list, count) from `threads`. Call only when an
    /// INPUT changes — threads, filter chips, optimistic hides — never on selection. This
    /// is the one O(n) pass per change.
    func recompute() {
        guard let state else { return }
        let base = state.filtered(threads)
        let display = optimisticallyHidden.isEmpty ? base : base.filter { !optimisticallyHidden.contains($0.id) }
        // NOTE: the optimistic-read dot is applied PER-ROW in ThreadTableView (the `read`
        // set), not baked in here — so opening a message reloads one row instead of
        // recomputing + reloading the whole list (that was the "Load all" selection lag).
        guard display != displayed else { return }   // nothing to rebuild (#18)
        displayed = display
        messageCount = displayed.reduce(0) { $0 + $1.matched }
        listVersion += 1
        refreshFolderPills()
    }

    /// threadID → label leaf names for the row pills (0.0.74), from the background-built
    /// `FolderMembershipIndex` with the pending `FolderMembershipOverlay` applied so a
    /// just-applied label shows on the next frame instead of after the next sync. Only
    /// threads that actually carry a label appear, so the common case is an empty map.
    /// Resolved here — once per row change or index/overlay publish — not per row and not
    /// per body pass: reading an ObservableObject inside every hosted cell would defeat
    /// the row's Equatable gate.
    func refreshFolderPills() {
        guard let state else { return }
        let next = Self.folderPills(rows: displayed, state: state)
        if next != foldersByThread { foldersByThread = next }
    }

    private static func folderPills(rows: [ThreadSummary], state: AppState) -> [String: [String]] {
        let index = state.membershipIndex
        guard !index.byThread.isEmpty || !state.membershipOverlay.pending.isEmpty else { return [:] }
        let all = state.accounts.flatMap { state.folders(forAccountID: $0.id) }
        var out: [String: [String]] = [:]
        for thread in rows {
            let folders = index.labels(forThreadID: thread.threadID,
                                       messageID: thread.topMessageID,
                                       overlay: state.membershipOverlay, all: all)
            if !folders.isEmpty { out[thread.threadID] = folders.map(\.leaf) }
        }
        return out
    }

    // MARK: Verdict badges

    /// Every badge rebuilt — for the inputs badges depend on (activity, snippets,
    /// sender rules, the Appearance prefs).
    func rebuildVerdicts() { applyVerdicts(reusing: nil) }
    /// A new row set (reload, splice, filters, expansion): build badges for the rows
    /// it brought in, keep the rest (#18 — see `ListVerdicts.build(reusing:)`).
    func refreshVerdictsForNewRows() { applyVerdicts(reusing: verdicts) }

    /// Rebuild the assistant-verdict badge map. Kept SEPARATE from recompute() so triage /
    /// filter passes don't pay this O(n) scan, and so a verdict landing during the
    /// assistant's catch-up bumps `badgeVersion` (reload only the visible rows) instead of
    /// a full table rebuild — which used to stutter scroll while classifying 87k.
    private func applyVerdicts(reusing previous: [String: AssistantBadge]?) {
        guard let state else { return }
        let prefs = PreviewPrefs.current
        let builder = ListVerdicts(
            activity: state.llmActivity, snippets: state.snippetStore, isTrustedSender: state.senderRules.contains,
            previewChars: max(40, min(SnippetStore.storedLength, prefs.chars)),
            bodyPreferred: Self.bodyPreviewMode(state), badgesHidden: !prefs.showBadges,
            flocksEnabled: state.llm.isConfigured && prefs.showFlocks && prefs.showFlockInSummary)
        let children = previews.filter { expanded.contains($0.key) }.flatMap(\.value)
        let out = builder.build(rows: displayed, children: children, reusing: previous)
        guard out != verdicts else { return }   // same-value publish = a free invalidation
        verdicts = out
        badgeVersion += 1
    }

    /// Body-preview mode: rows show the message's opening text INSTEAD of the AI
    /// summary (Settings ▸ Appearance), even where a summary exists. Distinct from
    /// the FALLBACK, which fills only the rows that have no summary — so every row
    /// renders a preview line in every mode. Verdict pills are unaffected either way.
    private static func bodyPreviewMode(_ state: AppState) -> Bool {
        AppDefaults.store.string(forKey: "pmListPreview") == "body"
            || !(state.llm.isConfigured && state.llm.summaries)
    }

    /// The Appearance prefs the badge pass reads — the same keys and defaults as the
    /// `@AppStorage` properties `MessageListView` held, read at build time (the badge
    /// rebuilds on their change are wired by the view's `PreviewPrefRefresh`).
    private struct PreviewPrefs {
        var chars: Int
        var showBadges: Bool
        // Flocks in the summary line: gated by the master (`showFlocks`) AND the
        // per-glyph toggle. Both Settings ▸ Appearance, default on.
        var showFlocks: Bool
        var showFlockInSummary: Bool

        static var current: PreviewPrefs {
            let d = AppDefaults.store
            return PreviewPrefs(chars: d.object(forKey: "pmListPreviewChars") as? Int ?? 120,
                                showBadges: d.object(forKey: "pmShowAssistantBadges") as? Bool ?? true,
                                showFlocks: d.object(forKey: MailKind.showFlocksKey) as? Bool ?? true,
                                showFlockInSummary: d.object(forKey: MailKind.showFlockInSummaryKey) as? Bool ?? true)
        }
    }

    // MARK: Reminders

    /// ReminderStore changed (or the list appeared): refresh the bell overlay, and re-sort
    /// when a fired wake moved.
    func applyReminders(_ ids: Set<String>, wakes: [String: Date]) {
        if reminderIDs != ids { reminderIDs = ids }
        if wakeDates != wakes {
            wakeDates = wakes
            threads = prepared(threads); recompute()   // a wake re-sorts the visible list
        }
    }

    // MARK: Expansion + previews

    /// Expand/collapse a thread's inline message preview, loading it on first open.
    func toggleExpand(_ thread: ThreadSummary) {
        if expanded.contains(thread.threadID) {
            expanded.remove(thread.threadID)
            return
        }
        expanded.insert(thread.threadID)
        guard previews[thread.threadID] == nil else { return }
        loadPreview(threadID: thread.threadID, top: thread.topMessageID)
    }

    /// Re-fetch the inline previews for any currently-expanded threads. Called when
    /// new mail is indexed so an open thread picks up replies (the previews are
    /// otherwise cached for the session).
    func refreshExpandedPreviews() {
        for tid in expanded {
            guard let top = threads.first(where: { $0.threadID == tid })?.topMessageID else { continue }
            loadPreview(threadID: tid, top: top)
        }
    }

    /// Clear the unread dot on cached sub-rows whose thread the user just read.
    /// The overlay is keyed by ROW id (the thread's top message id); opening a
    /// thread reads the whole conversation, so every cached sub-message follows.
    func syncPreviewReadState(_ read: Set<String>) {
        guard !read.isEmpty else { return }
        for (tid, msgs) in previews where msgs.contains(where: \.isUnread) {
            guard let row = threads.first(where: { $0.threadID == tid }),
                  read.contains(row.id) else { continue }
            previews[tid] = msgs.map { $0.markedRead() }
        }
    }

    private func loadPreview(threadID: String, top: String) {
        guard let state else { return }
        Task {
            let msgs = (try? await state.notmuch.showThread(messageID: top)) ?? []
            for m in msgs { state.snippetStore.note(messageID: m.id, body: m.body, isHTML: m.isHTML) }
            previews[threadID] = msgs.sorted { $0.date > $1.date }   // newest first
            // Expanding is reading intent: backfill summaries for the newest
            // few sub-messages that have none (paced; see AppState).
            state.assistant.summarizeExpandedThread(msgs)
        }
    }

    // MARK: Selection + the L0 veil

    /// Triage a set of rows out of the view *now*: move the selection past them and
    /// hide them immediately. The server move/tag runs in the background; the next
    /// reload (after it commits) clears the optimistic set, with notmuch authoritative.
    func dismiss(_ targets: [ThreadSummary]) {
        advanceSelectionPast(targets)
        optimisticallyHidden.formUnion(targets.map(\.id))
        DebugLog.info("veil: hid \(targets.count) row(s)")   // keypress marker for latency triage
    }

    /// After archiving/trashing `targets`, select the nearest remaining thread so
    /// triage keeps flowing (rather than landing on an empty selection).
    private func advanceSelectionPast(_ targets: [ThreadSummary]) {
        guard let selection = state?.selection else { return }
        let visible = displayed
        let ids = Set(targets.map(\.id))
        guard let last = visible.lastIndex(where: { ids.contains($0.id) }) else { return }
        let next = visible[(last + 1)...].first { !ids.contains($0.id) }
            ?? visible[..<last].last { !ids.contains($0.id) }
        selection.selectedMessageIDs = next.map { [$0.id] } ?? []
    }

    /// Move the (collapsed) selection by `offset` from the last selected row (j/k).
    /// Unlike native arrow nav, a programmatic selection doesn't auto-scroll, so we
    /// nudge the list to the new row.
    func moveSelection(by offset: Int) {
        guard let selection = state?.selection else { return }
        let visible = displayed
        guard !visible.isEmpty else { return }
        let targetID: String
        if let idx = visible.lastIndex(where: { selection.selectedMessageIDs.contains($0.id) }) {
            targetID = visible[min(max(idx + offset, 0), visible.count - 1)].id
        } else {
            targetID = visible[0].id
        }
        selection.selectedMessageIDs = [targetID]
        scrollTarget = nil
        DispatchQueue.main.async { self.scrollTarget = targetID }
    }

    /// Keep the selected thread visible across a query change: if it's in the new
    /// results, ask the list to scroll to it.
    func revealSelectedThread() {
        guard let sel = state?.selection.selectedMessageIDs.first,
              displayed.contains(where: { $0.id == sel }) else { scrollTarget = nil; return }
        // Re-trigger even if the same row was the previous target.
        scrollTarget = nil
        DispatchQueue.main.async { self.scrollTarget = sel }
    }

    /// The displayed rows the selection names, in list order.
    var selectedThreads: [ThreadSummary] {
        guard let ids = state?.selection.selectedMessageIDs else { return [] }
        return displayed.filter { ids.contains($0.id) }
    }

    /// Reader triaged the open message → advance selection to the next one (+ hide it),
    /// exactly like triaging from the list, so it flows to the next message.
    func advancePast(threadID id: String?) {
        if let id, let t = displayed.first(where: { $0.id == id }) { dismiss([t]) }
    }

    /// Mail-event veil (0.0.64) — see `MessageListView`'s `.onReceive(state.mailEvents)`.
    func applyMailEvent(_ event: MailEvent) {
        guard let state else { return }
        if case let .undone(ids) = event { optimisticallyHidden.subtract(ids); return }
        // Event-driven veil (0.0.64): every publisher of the canonical
        // verbs — the workflow arrival pass, "Run Workflow ▸", MCP apply,
        // reminder pipelines — hides its rows NOW instead of waiting for
        // the next full re-query. Keypress paths already veiled at click
        // time, so their echo finds no displayed rows (policy-pinned).
        let hits = Set(ListEventVeil.rowIDs(
            for: event,
            displayedRowIDs: displayed.map(\.id),
            // A label removal only empties the row when the view IS that
            // label — the selection already names which folder that is.
            viewingFolderPath: state.sidebarSelection?.folderPath))
        guard !hits.isEmpty else { return }
        let rows = displayed.filter { hits.contains($0.id) }
        if rows.contains(where: { state.selection.selectedMessageIDs.contains($0.id) }) {
            dismiss(rows)   // it took the selection with it → full triage flow (advance + veil)
        } else {
            optimisticallyHidden.formUnion(hits)
            DebugLog.info("veil: hid \(hits.count) row(s) (event-driven)")
        }
    }

    // MARK: Pipeline write helpers (ThreadListModel+Reload.swift)

    /// Equality-guarded setters for the published flags the reload pipeline writes.
    func setLoading(_ on: Bool) { if isLoading != on { isLoading = on } }
    func setCapped(_ on: Bool) { if listIsCapped != on { listIsCapped = on } }
}
