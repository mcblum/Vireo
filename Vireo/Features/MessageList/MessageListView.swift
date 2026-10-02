import SwiftUI
import AppKit

/// Virtualized list of threads for the current query. `List` lazily renders only
/// visible rows, so tens of thousands of messages scroll smoothly. Selecting a
/// row sets `selectedMessageID` to the thread's top message (opened in the reader).
///
/// Rows carry hover-revealed triage actions (archive / trash / flag / unread),
/// and the list is keyboard-driven: j/k or arrows move the selection, and
/// e/#/u/s/r/a/f act on the focused thread (see `handleKey`).
struct MessageListView: View {
    @EnvironmentObject var assistant: AssistantEngine
    @EnvironmentObject var state: AppState
    @EnvironmentObject var selection: SelectionModel  // per-click churn — observed here, not via AppState
    @EnvironmentObject var undoModel: UndoModel       // undo stack/toast — same isolation
    @EnvironmentObject var syncEngine: SyncEngine
    @EnvironmentObject var activity: LLMActivityLog   // assistant verdicts, shown inline
    @Environment(\.openWindow) private var openWindow
    @State private var threads: [ThreadSummary] = []               // ALL matched threads for the query
    @State private var isLoading = false                           // a query-change search is in flight
    @State private var loadedQuery = ""                            // last query we showed results for
    @State private var expanded: Set<String> = []                  // expanded threadIDs
    @State private var previews: [String: [ParsedMessage]] = [:]   // threadID → messages (newest first)
    /// Expanded threads the user widened past the compact window ("Show all N
    /// messages" — ExpandedThreadWindow). Kept for the session, across
    /// collapse/re-expand, like `previews`.
    @State private var showAllThreads: Set<String> = []
    @State private var threadsByQuery: [String: [ThreadSummary]] = [:]  // last results per folder/search (instant switch-back)
    @State private var scrollTarget: String?                       // row to scroll into view (query change / keyboard nav)
    @State private var draftToDiscard: DraftDiscardTarget?          // pending Discard Draft confirmation (menus / Delete key)
    @State private var deleteForeverTarget: FallenDeleteTarget?  // pending Delete Forever confirmation (Fallen)
    @State private var optimisticallyHidden: Set<String> = []      // trashed/archived/moved rows, dropped instantly; cleared on reload
    @State private var dirty: [ThreadSummary] = []                 // threads touched by triage → reconcile just these, not the whole mailbox
    @State private var pops = PopLedger()                          // flag/remind gesture pops — rows consume on the reload (IconPop)
    @State private var lastMailArrived = 0                         // mirrors state.mailArrived to tell new mail from triage
    /// Narrow-column header mode (see ListColumnLayout): folds the search bar's
    /// auxiliary buttons into an overflow menu and the filter pills to icon-only.
    /// A Bool (not the live width) with an equality guard, so dragging the split
    /// divider re-renders the header ONLY when it crosses the threshold.
    @State private var isCompactColumn = false
    @State private var isTwoRowColumn = false   // narrower still: bar stacks search over buttons
    @State private var columnWidth: CGFloat = 0 // live column width, for the toolbar-strip row
    // Window-space X coordinates measured by WindowXSpanReader — the toolbar
    // strip is a separate hosting hierarchy, so aligning its button row with
    // the search bar can't use SwiftUI geometry; both sides report real
    // NSView-in-window frames and the row is laid out from the difference.
    @State private var searchSpanLo: CGFloat = 0
    @State private var searchSpanHi: CGFloat = 0
    @State private var toolbarRowX: CGFloat = 0
    // Mirror of ReminderStore's pending-reminder ids (the store is its own
    // ObservableObject that this view doesn't observe) — @State so the table's
    // bells re-render when it changes. Seeded onAppear, updated onReceive.
    @State private var reminderIDs: Set<String> = []
    // Fired-wake times (topMessageID → date), same mirror pattern: bumps woken
    // threads to the top while unread-since-wake.
    @State private var wakeDates: [String: Date] = [:]

    // Row heights live in Theme.listRowHeight (base 50, 80 with the AI-summary
    // line — uniform, not per-row, to keep the fast fixed-height table path)
    // and scale with the user's Text Size setting; a change flows through
    // ThreadTableView's rowHeight compare → one reloadData.
    @AppStorage(TextSize.storageKey) private var textSizeRaw = TextSize.standard.rawValue
    // Reading-pane layout: the trailing hairline is right-layout-only (in the
    // bottom layout nothing sits to the list's right); bottom swaps rows to
    // the single-line columns style with the From|Subject|Date header.
    @AppStorage(ReadingPaneLayout.storageKey) private var readingPaneRaw = ReadingPaneLayout.right.rawValue
    private var compact: Bool { ReadingPaneLayout.from(readingPaneRaw) == .bottom }
    @AppStorage(CompactListColumns.senderKey) private var compactSenderStored = 0.0
    @AppStorage(CompactListColumns.dateKey) private var compactDateStored = 0.0
    // The list is a WINDOW of the newest threads, not the whole mailbox. A no-limit
    // `notmuch search` on a large store returned 70k+ threads in ~7.6s — and re-ran on
    // every triage — which dominated the app's sluggishness. We cap the list and let
    // `notmuch` search cover everything older. `firstPageLimit` paints instantly; the
    // background load fills out to `listLimit`. (Nobody scrolls tens of thousands of rows.)
    private static let firstPageLimit = 400
    /// Default newest-N window for the list, configurable in Settings (0 = no cap). The
    /// full mailbox is always reachable via search; "Load all" in the footer lifts the cap
    /// for the current view when you want the complete timeline in context.
    @AppStorage("pmListLimit") private var listLimitSetting = 2000
    @State private var loadAll = false   // user lifted the cap for this view (reset on folder/search change)
    @State private var listIsCapped = false   // a full search hit the limit (more exist beyond the window).
                                              // Set by reload(), NOT derived from threads.count — triage
                                              // removes rows scoped, which would otherwise drop the count
                                              // below the cap and wrongly hide "Load all".

    /// The list is showing a capped window and more exist beyond it.
    private var isCapped: Bool { !loadAll && listIsCapped }

    // The visible list, verdict map, and count are CACHED, recomputed only when the
    // underlying data changes (recompute()) — never on selection.
    @State private var displayedCache: [ThreadSummary] = []
    @State private var verdictsCache: [String: AssistantBadge] = [:]

    /// The account(s) a right-click target set lives in, for scoping the Label
    /// menu (0.0.74).
    ///
    /// In a unified view the sidebar names no account and a ThreadSummary
    /// carries none, so this reads the background-built `FolderMembershipIndex`, which
    /// maps every thread to its account. Falls back to the sidebar context
    /// (an account or folder view) and then to nothing — which lets the menu
    /// show every account rather than guessing wrong.
    private func folderAccounts(for targets: [ThreadSummary]) -> [String] {
        let resolved = Set(targets.flatMap { state.membershipIndex.accounts(forThreadID: $0.threadID) })
        if !resolved.isEmpty { return resolved.sorted() }
        return [state.accountMaildirInContext].compactMap { $0 }
    }

    /// threadID → label leaf names for the row pills (0.0.74). Built once per
    /// render from the background-built `FolderMembershipIndex`, with the pending
    /// `FolderMembershipOverlay` applied so a just-applied label shows on the next frame
    /// instead of after the next sync. Only threads that actually carry a
    /// label appear, so the common case is an empty map and a cheap lookup.
    private var foldersByThread: [String: [String]] {
        let index = state.membershipIndex
        guard !index.byThread.isEmpty || !state.membershipOverlay.pending.isEmpty else { return [:] }
        let all = state.accounts.flatMap { state.folders(forAccountID: $0.id) }
        var out: [String: [String]] = [:]
        for thread in displayedThreads {
            let folders = index.labels(forThreadID: thread.threadID,
                                       messageID: thread.topMessageID,
                                       overlay: state.membershipOverlay, all: all)
            if !folders.isEmpty { out[thread.threadID] = folders.map(\.leaf) }
        }
        return out
    }
    @State private var messageCountCache = 0
    @State private var listVersion = 0   // bumps only when the cached data changes; ThreadList is Equatable on this
    @State private var badgeVersion = 0  // bumps when verdict badges change → reload visible rows, not a full rebuild

    /// The visible list: base threads narrowed by the filter chips, minus optimistically
    /// hidden rows. Reads the cache — see `recompute()`.
    private var displayedThreads: [ThreadSummary] { displayedCache }
    private var assistantVerdicts: [String: AssistantBadge] { verdictsCache }
    private var messageCount: Int { messageCountCache }

    /// Rebuild the cached view (filtered list, verdicts, count) from `threads`. Call
    /// only when an INPUT changes — threads, filter chips, optimistic hides, or
    /// assistant verdicts — never on selection. This is the one O(n) pass per change.
    private func recompute() {
        let base = state.filtered(threads)
        let display = optimisticallyHidden.isEmpty ? base : base.filter { !optimisticallyHidden.contains($0.id) }
        // NOTE: the optimistic-read dot is applied PER-ROW in ThreadTableView (the `read`
        // set), not baked in here — so opening a message reloads one row instead of
        // recomputing + reloading the whole list (that was the "Load all" selection lag).
        displayedCache = display
        messageCountCache = displayedCache.reduce(0) { $0 + $1.matched }
        listVersion += 1
    }

    /// Rebuild the assistant-verdict badge map. Kept SEPARATE from recompute() so triage /
    /// filter passes don't pay this O(n) scan, and so a verdict landing during the
    /// assistant's catch-up bumps `badgeVersion` (reload only the visible rows) instead of
    /// a full table rebuild — which used to stutter scroll while classifying 87k.
    @AppStorage("pmListPreview") private var listPreviewPref = "summary"
    @AppStorage("pmListPreviewChars") private var listPreviewChars = 120
    /// Appearance ▸ show the assistant's verdict pills on list rows. Hiding
    /// keeps the summary/preview line — only the colored pill goes.
    @AppStorage("pmShowAssistantBadges") private var showAssistantBadges = true
    // Flocks in the summary line: gated by the master (`showFlocks`) AND the
    // per-glyph toggle. Both Settings ▸ Appearance, default on.
    @AppStorage(MailKind.showFlocksKey) private var showFlocks = true
    @AppStorage(MailKind.showFlockInSummaryKey) private var showFlockInSummary = true

    /// Body-preview mode: rows show the message's opening text INSTEAD of the AI
    /// summary (Settings ▸ Appearance), even where a summary exists. Distinct from
    /// the FALLBACK below, which fills only the rows that have no summary — so
    /// every row renders a preview line in every mode. Verdict pills are
    /// unaffected either way.
    private var bodyPreviewMode: Bool {
        AppDefaults.store.string(forKey: "pmListPreview") == "body"
            || !(state.llm.isConfigured && state.llm.summaries)
    }

    private func rebuildVerdicts() {
        let chars = max(40, min(SnippetStore.storedLength, listPreviewChars))
        func bodyPreview(_ mid: String) -> String? {
            state.snippetStore.snippet(for: mid).map { String($0.prefix(chars)) }
        }
        func needsSnippet(_ mid: String) -> Bool {
            ListPreviewResolver.needsSnippet(summary: activity.byMessage[mid]?.summary,
                                             bodyPreferred: bodyPreviewMode)
        }
        // Snippets: fetch-once, stored forever (SnippetStore). Ask for whatever the
        // current view is missing — in summary mode that's only the un-summarized
        // rows, which on a real mailbox is still most of them (the backlog cap
        // watermarks older mail reviewed without ever scanning it). The store
        // debounces, batches, and bumps its revision when they land (observed
        // below); the ask is bounded by the list cap, not the whole mailbox.
        var wanted = displayedCache.map(\.topMessageID).filter(needsSnippet)
        for (threadID, msgs) in previews where expanded.contains(threadID) {
            wanted.append(contentsOf: msgs.map(\.id).filter(needsSnippet))
        }
        state.snippetStore.request(wanted)
        // NOTE: no "assistant unconfigured / nothing classified yet" early-out any
        // more. Snippets need NO assistant (SnippetStore reads the maildir) and now
        // back EVERY mode, so this pass has work to do in every configuration — the
        // old guard is exactly what left summary-mode rows blank until their first
        // verdict landed.
        /// One row's badge: its live assistant state or settled verdict, plus the
        /// preview line. The precedence lives in `AssistantBadge.forRow` (pure,
        /// tested); this closure only gathers the inputs.
        func badge(forMessage mid: String) -> AssistantBadge? {
            let entry = activity.byMessage[mid]
            let line = ListPreviewResolver.line(summary: entry?.summary ?? "",
                                                snippet: bodyPreview(mid),
                                                bodyPreferred: bodyPreviewMode)
            return AssistantBadge.forRow(
                entry: entry,
                isTrusted: entry.flatMap { MailSender.extractAddress($0.from) }
                    .map(state.senderRules.contains) ?? false,
                line: line,
                isQueued: activity.queued.contains(mid),
                // A summary call in flight counts as working too — same state to the
                // user, and it's what the reader's own spinner already keys off.
                isWorking: activity.processing.contains(mid) || activity.summarizing.contains(mid),
                badgesHidden: !showAssistantBadges,
                flocksEnabled: state.llm.isConfigured && showFlocks && showFlockInSummary)
        }
        var out: [String: AssistantBadge] = [:]
        for thread in displayedCache {
            out[thread.id] = badge(forMessage: thread.topMessageID)
        }
        // Sub-messages of expanded threads badge/summarize like top-level rows —
        // same dict, keyed by their own message id (bounded: only open threads).
        for (threadID, msgs) in previews where expanded.contains(threadID) {
            for m in msgs where out[m.id] == nil {
                out[m.id] = badge(forMessage: m.id)
            }
        }
        verdictsCache = out
        badgeVersion += 1
    }

    var body: some View {
        // The Scheduled nest lists DRAFT records (ScheduledSendEngine), not
        // notmuch messages — the search bar/filters don't apply, so the whole
        // column swaps (0.0.55). It carries the SAME trailing hairline +
        // width floor as the standard column (the system split divider is
        // hidden; each branch must draw its own right edge).
        if state.sidebarSelection == "scheduled" {
            ScheduledListView(engine: state.scheduledSends)
                .overlay(alignment: .trailing) { trailingHairline }
                .frame(minWidth: WindowFloors.list)
        } else {
            standardBody
        }
    }

    /// The list's hand-drawn right edge — RIGHT reading-pane layout only. In the
    /// bottom layout the list spans the full detail width (nothing sits to its
    /// right, and the pane divider below it is drawn by RootView.stackedDetail).
    @ViewBuilder private var trailingHairline: some View {
        if ReadingPaneLayout.from(readingPaneRaw) == .right {
            Rectangle().fill(Color(nsColor: .separatorColor)).frame(width: 1).ignoresSafeArea()
        }
    }

    private var listColumnCore: some View {
        VStack(spacing: 0) {
            // zIndex lifts the bar above later siblings so the search autocomplete
            // dropdown (an overlay hanging below the bar) draws over the list.
            listBar.zIndex(10)
            // Active structured query gets its own full-width, wrapping band
            // (Datadog-style) — complex queries need more room than the bar has.
            if !state.searchChips.isEmpty { SearchChipsStrip() }
            Divider()        // meets the reader's toolbar divider (search bar = toolbarHeight)
            // Nothing sits between this divider and the list any more
            // (2026-10-02): the filter-pill + sort row folded into the View
            // menu in listBar. Anything added back here must stay BELOW the
            // divider — it has to land at exactly toolbarHeight to line up
            // with the reader/assistant-panel dividers.
            // Bottom layout: the classic From | Subject | Date column header —
            // the mount for the column drag handles (rows mirror the widths).
            if compact {
                compactColumnHeader
                Divider()
            }
            if isLoading {
                skeletonList
            } else if displayedThreads.isEmpty {
                // Fill the column so an empty folder doesn't let the pane collapse
                // (the footer must stay pinned to the bottom).
                emptyState.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                // NSTableView-backed (ThreadTableView): reuses ~visible row views,
                // constant row height, native scroll — the full 56k mailbox is instant.
                ThreadTableView(
                    threads: displayedThreads,
                    verdicts: assistantVerdicts,
                    read: state.optimisticallyRead,
                    reminders: reminderIDs,
                    flags: state.optimisticFlagState,
                    pops: pops,
                    foldersByThread: foldersByThread,
                    version: listVersion,
                    badgeVersion: badgeVersion,
                    // Every state renders a preview line now (AI summary when
                    // available, else the body-snippet fallback — see
                    // bodyPreviewMode), so every row gets the tall layout. The
                    // old `llm.isConfigured && llm.summaries` condition left
                    // body-preview rows 56pt with no room for their snippet.
                    // Bottom reading-pane layout swaps to the single-line
                    // columns-style row (ThreadRow.compactLine) at compact
                    // height — the two-line card reads as bloat at full width.
                    rowHeight: ReadingPaneLayout.from(readingPaneRaw) == .bottom
                        ? Theme.compactListRowHeight(textSize: TextSize.from(textSizeRaw))
                        : Theme.listRowHeight(withSummary: true,
                                              textSize: TextSize.from(textSizeRaw)),
                    expanded: expanded,
                    previews: previews,
                    showAllThreads: showAllThreads,
                    focusedID: selection.focusedMessageID,
                    // Selecting a thread clears any single-message focus (back to the
                    // conversation); sub-message taps set focus instead.
                    selection: Binding(
                        get: { selection.selectedMessageIDs },
                        set: { selection.selectedMessageIDs = $0; selection.focusedMessageID = nil }
                    ),
                    scrollTargetID: scrollTarget,
                    onToggleExpand: { toggleExpand($0) },
                    onSelectChild: { top, id in state.focusMessage(top: top, id: id) },
                    onShowAll: { showAllThreads.insert($0) },
                    onClearFocus: { if selection.focusedMessageID != nil { selection.focusedMessageID = nil } },
                    menu: { AnyView(contextMenu(for: $0)) },
                    childMenu: { AnyView(childContextMenu(for: $0)) },
                    onMove: { moveSelection(by: $0) },
                    onChar: { handleTriageChar($0) },
                    onDelete: { deleteKeyPressed() },
                    onSelectAll: { selection.selectedMessageIDs = Set(displayedThreads.map(\.id)) },
                    composeOpen: { state.composeDraft != nil }
                )
            }
            // Footer: sync status (left) + message count (right). Top stays reserved
            // for newest mail. Bottom layout relocates it to the WINDOW bottom
            // (below the reader) — the status-bar position every bottom-preview
            // client uses; the inputs travel up the ListFooterPreference and
            // RootView.stackedDetail hosts the same SyncFooter there.
            if !compact {
                Divider()
                footer
            }
        }
        .preference(key: ListFooterPreference.Key.self,
                    value: compact ? ListFooterPreference(
                        messageCount: messageCount, isCapped: isCapped,
                        isLoadingAll: loadAll && listIsCapped,
                        onLoadAll: { loadAll = true }) : nil)
        // The compose slab covers this column — no hover/clicks from under it.
        // INNERMOST in the chain on purpose: the `.toolbar` attached further down
        // must stay OUTSIDE the hit-test-dead region (see ComposeCoveredGate —
        // dead toolbar items collapse the titlebar). The strip row gates itself.
        .modifier(ComposeCoveredGate())
        // Orphaned-restore destination picker — its own modifier/node (the
        // ClearFallenConfirm pattern; rule: one alert per view node).
        .modifier(FallenDestinationPicker(state: state))
        // The system split divider to the reader is hidden (its color was too dark);
        // draw our own trailing hairline in the standard separator color so it matches
        // every other divider in the app.
        .overlay(alignment: .trailing) { trailingHairline }
        // Transient "· Undo" toast for the last reversible triage action. Undo also
        // clears the optimistic-hide set so a just-undone row reappears immediately,
        // even if its triage reload hadn't committed yet.
        .overlay(alignment: .bottom) {
            // The failure notice stacks ABOVE the undo toast when both are live
            // (rare — e.g. a bulk gesture where one op applied and one couldn't).
            VStack(spacing: 8) {
                if let n = undoModel.notice {
                    NoticeToast(notice: n,
                                onDismiss: { if undoModel.notice?.id == n.id { undoModel.notice = nil } })
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                if let op = undoModel.toast {
                    UndoToast(operation: op,
                              onUndo: { optimisticallyHidden = []; state.undo() },
                              onDismiss: { if undoModel.toast?.id == op.id { undoModel.toast = nil } })
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .padding(.bottom, Theme.bottomBarHeight + Theme.sidebarBottomInset + 10)
        }
        .animation(.spring(response: 0.32, dampingFraction: 0.86), value: undoModel.toast?.id)
        .animation(.spring(response: 0.32, dampingFraction: 0.86), value: undoModel.notice?.id)
        .task(id: state.reloadKey) { await reload() }
        .onChange(of: loadAll) { if loadAll { Task { await reload() } } }   // "Load all" → re-query uncapped
        // Recompute the cached view ONLY when an input changes (never on selection).
        .onChange(of: state.sortNewestFirst) { threads = sortedByDate(threads); recompute() }
        .onChange(of: state.listFilters) { recompute(); rebuildVerdicts() }   // filter chips → re-narrow (+ badges for the new subset)
        .modifier(PreviewPrefRefresh(pref: listPreviewPref, chars: listPreviewChars,
                                     badges: showAssistantBadges,
                                     onPref: rebuildVerdicts, onChars: rebuildVerdicts))
        // Snippets back the preview line in EVERY mode now (as the body-preview
        // source, or as the fallback for un-summarized rows), so a batch landing
        // always re-renders — the old bodyPreviewMode gate left summary-mode rows
        // blank until some unrelated rebuild happened to run.
        .onReceive(state.snippetStore.$revision) { _ in rebuildVerdicts() }
        // Child badges/summaries key off expanded threads' previews — refresh the
        // map when a thread opens and again when its previews finish loading.
        // (A ViewModifier, not two inline onChange — the body chain is at the
        // type-checker's limit, the SidebarView lesson.)
        .modifier(ChildBadgeRefresh(expanded: expanded, previews: previews, refresh: rebuildVerdicts))
        // "Discard Draft…" (context menu / Delete key) confirmation.
        .modifier(DraftDiscardConfirm(item: $draftToDiscard, discard: discardDraft))
        // "Delete Forever…" (Fallen's escape hatch, both zoom levels).
        .modifier(FallenDeleteForeverConfirm(item: $deleteForeverTarget,
                                                count: fallenDeleteTargetCount,
                                                deleteForever: deleteForeverConfirmed))
    }

    /// The narrow-mode titlebar button row: edges pinned to the search bar
    /// below via measured math (toolbar insets differ by launch state and
    /// macOS version); ComposeCoveredGate on the CONTENT (the item itself
    /// must stay contributed, or the titlebar collapses). Its own function —
    /// a separate type-inference context — because this expression inside
    /// the body chain is what blew the CI runner's smaller checker budget
    /// (local Xcode passed; macos-15's toolchain didn't. Third dose of the
    /// SidebarView medicine).
    private var narrowToolbarRow: some View {
        HStack(spacing: 8) {
            viewMenu
            Spacer(minLength: 0)
            syncButton
            composeButton
        }
        .padding(.leading, max(searchSpanLo - toolbarRowX, 0))
        .frame(width: max(searchSpanHi - toolbarRowX, 10), alignment: .leading)
        .background(WindowXSpanReader { lo, _ in
            if abs(lo - toolbarRowX) > 0.5 { toolbarRowX = lo }
        })
        // Sit low in the strip, toward the search bar (system centers
        // toolbar items high relative to our header underneath).
        .offset(y: 6)
        .modifier(ComposeCoveredGate())
    }

    /// Second third of the modifier chain (see standardBody). Split because
    /// ONE expression carrying all ~30 modifiers exceeds the type-checker's
    /// budget — and the CI runner's budget is SMALLER than local Xcode's, so
    /// each piece must clear the lower bar.
    private var listColumnMid: some View {
        listColumnCore
        // Trusting/untrusting a sender ("Not Spam", Settings) re-badges rows right away,
        // so the list's pill always agrees with the activity pane's "Trusted". The Task
        // defers past objectWillChange so we read the store AFTER the mutation lands.
        .onReceive(state.senderRules.objectWillChange) { Task { @MainActor in rebuildVerdicts() } }
        // Narrow mode: the View menu (leading) + compose (trailing) render
        // in the titlebar strip above THIS column (macOS per-column toolbar
        // sections) — see listBar/narrowToolbarRow. Wide mode keeps them
        // inline beside search. sharedBackgroundVisibility(.hidden) strips
        // macOS 26's glass capsule chrome (older macOS never drew it).
        .toolbar {
            if isTwoRowColumn && !state.showLaunchOverlay {
                // #if compiler: sharedBackgroundVisibility is a macOS 26 SDK
                // symbol — #available only guards RUNTIME, so building against
                // an older SDK (the CI runner's default Xcode) still fails to
                // compile. Swift 6.2 == Xcode 26, the SDK that introduced it.
                // (Same class of guard as AppleIntelligenceClient's canImport.)
                #if compiler(>=6.2)
                if #available(macOS 26.0, *) {
                    ToolbarItem(placement: .navigation) { narrowToolbarRow }
                        .sharedBackgroundVisibility(.hidden)
                } else {
                    ToolbarItem(placement: .navigation) { narrowToolbarRow }
                }
                #else
                ToolbarItem(placement: .navigation) { narrowToolbarRow }
                #endif
            }
        }
    }

    /// Final third of the modifier chain (splits documented on listColumnMid).
    private var standardBody: some View {
        listColumnMid
        // Reminder set/cancelled → refresh the bell overlay. (A ViewModifier,
        // not inline onReceive+onAppear — the body chain is at the
        // type-checker's limit; adding the 0.0.55 scheduled branch tipped it.)
        .modifier(ReminderOverlayWiring(
            store: state.reminders,
            apply: { ids, wakes in
                reminderIDs = ids
                if wakeDates != wakes {
                    wakeDates = wakes
                    threads = prepared(threads); recompute()   // a wake re-sorts the visible list
                }
            }))
        .onChange(of: optimisticallyHidden) { recompute() }                // triage hide/restore
        // Undo lifts the veil for its messages — a FAST undo (before the delete's
        // reconcile settles the row) otherwise leaves the id veiled forever: the
        // restored message matches every fresh query, so the prune keeps the veil
        // and the row never comes back ("undo didn't work").
        .onReceive(state.mailEvents) { event in
            if case let .undone(ids) = event { optimisticallyHidden.subtract(ids); return }
            // Event-driven veil (0.0.64): every publisher of the canonical
            // verbs — the workflow arrival pass, "Run Workflow ▸", MCP apply,
            // reminder pipelines — hides its rows NOW instead of waiting for
            // the next full re-query. Keypress paths already veiled at click
            // time, so their echo finds no displayed rows (policy-pinned).
            let hits = Set(ListEventVeil.rowIDs(
                for: event,
                displayedRowIDs: displayedThreads.map(\.id),
                // A label removal only empties the row when the view IS that
                // label — the selection already names which folder that is.
                viewingFolderPath: state.sidebarSelection
                    .flatMap { $0.hasPrefix("folder:") ? String($0.dropFirst("folder:".count)) : nil }))
            guard !hits.isEmpty else { return }
            let rows = displayedThreads.filter { hits.contains($0.id) }
            if rows.contains(where: { selection.selectedMessageIDs.contains($0.id) }) {
                dismiss(rows)   // it took the selection with it → full triage flow (advance + veil)
            } else {
                optimisticallyHidden.formUnion(hits)
                DebugLog.info("veil: hid \(hits.count) row(s) (event-driven)")
            }
        }
        // optimistic-read dot now flows via ThreadTableView's `read` overlay (reloads the
        // single touched row), so no whole-list recompute here.
        // Verdict changes refresh the inline pills, but `revision` bumps on EVERY verdict
        // — during a sync the assistant classifies many messages in a burst, and each
        // bump would otherwise drive a full list recompute + table reload. Debounce so
        // the badges settle once per burst instead of churning the table.
        .task(id: activity.revision) {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            rebuildVerdicts()   // badges only → reload visible rows, not a full list rebuild
        }
        .onChange(of: state.inboxVersion) { refreshExpandedPreviews() }    // new mail → refresh open threads
        // Reading a thread marks the whole conversation read, but the expanded
        // sub-rows render from previews captured at expand time — their pink
        // dots survived the click (reads don't re-query by design, so nothing
        // refetched). Mirror the optimistic read overlay onto the cache.
        .onChange(of: state.optimisticallyRead) { syncPreviewReadState() }
        .onChange(of: selection.revealTick) { revealSelectedThread() }   // Assistant "open" → scroll to it
        // Reader triaged the open message → advance selection to the next one (+ hide it),
        // exactly like triaging from the list, so it flows to the next message.
        .onChange(of: selection.advanceTick) {
            if let id = selection.advancePastThreadID,
               let t = displayedThreads.first(where: { $0.id == id }) { dismiss([t]) }
        }
        // Measure the COLUMN (not the window — the sidebar/reader widths are
        // independent) to drive the compact header. A ViewModifier, not inline
        // onChange — the body chain is at the type-checker's limit (SidebarView lesson).
        .modifier(ColumnWidthReader(onWidth: updateCompactColumn))
        .frame(minWidth: WindowFloors.list)
    }

    /// Equality-guarded flip: live divider drags report every pixel, but the
    /// header only re-renders when the width actually crosses the threshold.
    private func updateCompactColumn(_ width: CGFloat) {
        let compact = ListColumnLayout.isCompact(width: width)
        if compact != isCompactColumn { isCompactColumn = compact }
        let twoRow = ListColumnLayout.isTwoRow(width: width)
        if twoRow != isTwoRowColumn { isTwoRowColumn = twoRow }
        // The toolbar-strip button row spans exactly the column (see .toolbar) —
        // whole-point granularity so divider drags don't re-render it per pixel.
        let rounded = width.rounded()
        if twoRow, rounded != columnWidth { columnWidth = rounded }
    }

    /// Inline search + View menu + sync + compose, in SwiftUI content (not the
    /// window toolbar) so the compose panel can sit over it. Below
    /// `ListColumnLayout.twoRowWidth` the single row can't fit (search field at
    /// its floor + the siblings bled off the 320pt column minimum) — the View
    /// menu, sync and compose move up into the titlebar strip instead.
    ///
    /// **One header row (2026-10-02, "reduce toolbar competition").** It used
    /// to be search with three embedded buttons, sync, compose, then a second
    /// row of four filter pills + a sort arrow. Now: search (one in-field
    /// options menu — see `SearchBarView`), ONE labeled View menu (a panel of
    /// filters and sort; accent + the filter names while any
    /// filter is on, with a one-click clear), a quiet sync button, and
    /// compose — all exactly `Theme.headerControlHeight` tall. Sync progress
    /// and failure stay visible in the footer (`SyncFooter`).
    ///
    /// **The scope label is the search field's placeholder** (0.0.76 —
    /// "Search Inbox · All Accounts", see `SearchBarView`). It was briefly a
    /// caption stacked above a slimmed field inside this bar, but 48pt is not
    /// enough for two lines without the field touching the divider, and the
    /// toolbar height is load-bearing for the cross-column divider alignment
    /// (see `listColumnCore`). The placeholder carries the scope for free.
    @ViewBuilder private var listBar: some View {
        if isTwoRowColumn {
            // Narrow mode: the header keeps its standard height with ONLY the
            // search bar; the action buttons move UP into the titlebar strip
            // (the per-column .toolbar attached in `body`) — full-size controls
            // in space that was empty anyway, and nothing pushes down.
            SearchBarView()
                .background(WindowXSpanReader { lo, hi in
                    if abs(lo - searchSpanLo) > 0.5 { searchSpanLo = lo }
                    if abs(hi - searchSpanHi) > 0.5 { searchSpanHi = hi }
                })
                .padding(.horizontal, 12)
                .frame(height: Theme.toolbarHeight)
        } else {
            // Every control here is `Theme.headerControlHeight` tall, so the
            // row's default centre alignment puts them on one centre line.
            HStack(spacing: 8) {
                SearchBarView()
                viewMenu
                syncButton
                composeButton
            }
            .padding(.horizontal, 12)
            .frame(height: Theme.toolbarHeight)   // matches the reader toolbar → dividers align
        }
    }

    /// The ONE labeled control for everything secondary about the list:
    /// quick filters and sort order, in a `MenuPanel` popover whose active
    /// rows wear the list's own selection bar (no checkmarks; 2026-10-02).
    /// Sync lives on the sync button beside it and ⇧⌘N. While a filter is on
    /// the chip goes accent and names it ("Unread · Flagged") and a clear ✕
    /// sits beside it — one click back to everything (`ListViewMenuSummary`).
    /// Behaviour is untouched: the toggles write the same `state.listFilters`
    /// the pills did (Unread/Flagged/Attachments narrow the QUERY via
    /// `QueryBuilder.listFilterTerms`; Multiple-message threads stays
    /// client-side), the sort is the same client-side `sortNewestFirst`.
    private var viewMenu: some View {
        let filters = state.listFilters
        let active = ListViewMenuSummary.isActive(filters: filters)
        return HStack(spacing: 4) {
            MenuChip(title: ListViewMenuSummary.title(filters: filters, newestFirst: state.sortNewestFirst),
                     // Narrow single-row header only — in two-row mode the chip
                     // sits in the roomy titlebar strip and keeps its words.
                     compactTitle: isCompactColumn && !isTwoRowColumn
                        ? ListViewMenuSummary.compactTitle(filters: filters) : nil,
                     systemImage: "line.3.horizontal.decrease",
                     active: active,
                     height: Theme.headerControlHeight,
                     help: ListViewMenuSummary.help(filters: filters, newestFirst: state.sortNewestFirst),
                     accessibilityID: "list.viewMenu") {
                ListViewPanelView(state: state)
            }
            if active {
                HoverIconButton(size: CGSize(width: Theme.headerControlHeight, height: Theme.headerControlHeight),
                                action: { state.listFilters = [] }) {
                    Image(systemName: "xmark").font(.caption2.weight(.bold)).foregroundStyle(.secondary)
                }
                .help("Clear filters — show everything")
                .accessibilityLabel("Clear filters")
                .accessibilityIdentifier("list.clearFilters")
            }
        }
    }

    /// Header controls share ONE height (`Theme.headerControlHeight`) — the
    /// search field, the View chip, its ✕, sync and compose — in every layout.
    private static let headerButtonSize = CGSize(width: Theme.headerControlHeight,
                                                 height: Theme.headerControlHeight)

    /// Sync back in reach (2026-10-02): a quiet icon button beside compose —
    /// a spinner while syncing (disabled), `arrow.clockwise` otherwise.
    /// File ▸ Sync Now (⇧⌘N) does the same thing (the View panel has no
    /// sync row — this button already shows the spinner); the
    /// footer (`SyncFooter`) keeps the progress and "Sync failed" + Retry.
    private var syncButton: some View {
        HoverIconButton(size: Self.headerButtonSize,
                        disabled: !SyncControlCopy.isEnabled(syncEngine.status),
                        action: { state.refreshMail() }) {
            if syncEngine.status == .syncing {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: "arrow.clockwise")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .help(SyncControlCopy.buttonHelp(syncEngine.status))
        .accessibilityLabel(SyncControlCopy.menuTitle(syncEngine.status))
        .accessibilityIdentifier("list.sync")
    }

    private var composeButton: some View {
        HoverIconButton(size: Self.headerButtonSize, action: { state.newDraft() }) {
            Image(systemName: "square.and.pencil")
                .font(.body)
                .foregroundStyle(Theme.accent)
        }
        .help("New Message (⌘N)")
        .keyboardShortcut("n", modifiers: .command)
    }

    /// Bottom bar — a child view (SyncFooter) on purpose: it's the only part of the
    /// list that reads the high-frequency SyncActivity progress, so per-tick renders
    /// during a sync touch just that small view, never this whole body.
    private var footer: some View {
        SyncFooter(messageCount: messageCount, isCapped: isCapped,
                   isLoadingAll: loadAll && listIsCapped, loadAll: $loadAll)
    }

    /// Column header for the compact (bottom-layout) list: From | Subject | Date,
    /// with the column drag handles mounted HERE once — the rows just mirror the
    /// resolved widths, so a drag realigns the whole list.
    private var compactColumnHeader: some View {
        let ts = TextSize.from(textSizeRaw)
        let senderW = CompactListColumns.sender(compactSenderStored, textSize: ts)
        let dateW = CompactListColumns.date(compactDateStored, textSize: ts)
        return HStack(spacing: 6) {
            Text("From")
                .frame(width: senderW, alignment: .leading)
                .overlay(alignment: .trailing) {
                    PaneResizeHandle(.leadingWidth, value: senderWidthBinding,
                                     bounds: CompactListColumns.senderBounds)
                        .frame(width: 10)
                        .frame(maxHeight: .infinity)
                        .offset(x: 5)
                }
            Text("Subject")
            Spacer(minLength: 6)
            Text("Date")
                .frame(width: dateW, alignment: .trailing)
                .overlay(alignment: .leading) {
                    PaneResizeHandle(.width, value: dateWidthBinding,
                                     bounds: CompactListColumns.dateBounds)
                        .frame(width: 10)
                        .frame(maxHeight: .infinity)
                        .offset(x: -5)
                }
        }
        .font(Theme.listCaption(ts))
        .foregroundStyle(.secondary)
        // Match the row insets exactly (edge + unread-dot gutter) so the header
        // labels sit flush over their columns.
        .padding(.leading, Theme.listRowLeadingInset)
        .padding(.trailing, Theme.listRowTrailingInset)
        .frame(height: 20)
    }

    /// Handle bindings resolve the 0-sentinel to the live default, so a first
    /// drag anchors on the width that's actually on screen, and write back
    /// absolute widths.
    private var senderWidthBinding: Binding<Double> {
        Binding(get: { Double(CompactListColumns.sender(compactSenderStored,
                                                        textSize: TextSize.from(textSizeRaw))) },
                set: { compactSenderStored = $0 })
    }
    private var dateWidthBinding: Binding<Double> {
        Binding(get: { Double(CompactListColumns.date(compactDateStored,
                                                      textSize: TextSize.from(textSizeRaw))) },
                set: { compactDateStored = $0 })
    }

    /// Placeholder rows while a folder/search query loads — interaction never
    /// blocks (the sidebar/filters update instantly), only the results wait.
    /// Shown when the current mailbox has no messages to display. The most
    /// important case is a fresh account mid-initial-sync — explain it rather
    /// than render a blank pane the user can't make sense of.
    @ViewBuilder private var emptyState: some View {
        if syncEngine.status == .syncing, syncEngine.lastSyncDate == nil {
            // Claim "initial sync" ONLY before a sync has completed this launch.
            // This used to show for ANY empty view during ANY background sync —
            // an empty Spam folder read as the app eternally re-syncing.
            ContentUnavailableView {
                VStack(spacing: 14) {
                    // The brand bird, looping — a first sync can run for minutes, so
                    // give the wait some life instead of a static symbol.
                    VireoBirdMark(color: Theme.accent)
                        .frame(width: 104, height: 92)
                    Text("Performing initial sync")
                }
            } description: {
                SyncingEmptyDescription()
            }
        } else if !state.searchChips.isEmpty {
            // A structured search that matched nothing — offer the chip drops
            // that would rescue it, with live counts (ZeroResultsRescue).
            ZeroResultsRescue()
        } else if !state.listFilters.isEmpty {
            // The quick filters are sticky across views — switch to a view with
            // no unread and an unexplained empty pane reads as "didn't load".
            // Name the filter and offer the one-click out.
            VStack(spacing: 14) {
                NestEmptyState(message: "No matching messages",
                               detail: "Nothing in this view matches the \(filterNames) filter\(state.listFilters.count > 1 ? "s" : "").")
                TextPillButton(title: "Clear Filters", tint: Theme.accent) {
                    state.listFilters = []
                }
            }
        } else {
            NestEmptyState(message: "No messages")
        }
    }

    /// "Unread + Flagged" — the active quick filters, for the empty-state text.
    private var filterNames: String {
        ListFilter.allCases.filter { state.listFilters.contains($0) }
            .map(\.title).joined(separator: " + ")
    }

    private var skeletonList: some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(0..<14, id: \.self) { _ in SkeletonRow() }
            }
            .padding(.horizontal, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    /// Order threads by date per the current sort preference (client-side, since the
    /// whole result set is loaded — so a sort toggle never re-fetches/re-decodes 54k).
    private func sortedByDate(_ list: [ThreadSummary]) -> [ThreadSummary] {
        ReplyBump.sorted(list, newestFirst: state.sortNewestFirst)
    }

    // MARK: Gmail-style reply bump

    /// Newest sent-message time per thread, for the reply bump (see `bumped`).
    /// Refreshed by each full reload; empty outside inbox-flavored views.
    @State private var sentThreadDates: [String: Date] = [:]
    /// How far back the bump looks: newest N sent threads (~weeks of mail). One
    /// cheap capped summary query per reload; older replies just don't bump.
    private static let sentBumpLimit = 400

    /// notmuch dates a thread by its newest message MATCHING the query. Your own
    /// replies aren't tagged `inbox` (inbox = physically in an INBOX folder, so a
    /// cross-client archive still mirrors), which left a replied-to thread sorted
    /// at its newest *received* message — below notifications that arrived after
    /// you replied. Lift such threads to your reply's time, like Gmail does.
    private func bumped(_ t: ThreadSummary) -> ThreadSummary {
        // Two bump sources, same overlay: your own reply lifts a thread by its
        // sent date; a fired snooze/reminder lifts it by the wake time — but
        // only while it's still unread-since-wake (reading it lets the thread
        // settle back to its real chronological spot; dates are never changed).
        ReplyBump.bumped(t, sentDates: sentThreadDates, wakeDates: wakeDates)
    }

    /// Splice one re-fetched row in at `i`: bump it, and MOVE it if its date
    /// changed (a reply landing in a thread re-dates it; an in-place replace
    /// left it at its old position until the next full reload).
    private func replaceRow(at i: Int, with updated: ThreadSummary) {
        threads = ReplyBump.replacing(threads, at: i, with: bumped(updated),
                                      newestFirst: state.sortNewestFirst)
    }

    /// The standard result pipeline: reply/wake-bump each thread, then sort.
    private func prepared(_ list: [ThreadSummary]) -> [ThreadSummary] {
        sortedByDate(sentThreadDates.isEmpty && wakeDates.isEmpty ? list : list.map(bumped))
    }

    /// Load the sent-activity map when this view can use it (any query scoped to
    /// the inbox — see `ReplyBump.applies`: the plain inbox renders `tag:inbox`,
    /// but All Accounts/group Inboxes render `folder:"<acct>/INBOX"` unions, and
    /// the old `tag:inbox`-only guard silently disabled the bump there — the
    /// maintainer's default view; field case 2026-10-02).
    /// The LANE is the caller's: the full reload awaits this on its critical
    /// path (a user is waiting — interactive), the new-mail splice is a
    /// background tick (background).
    private func refreshSentDates(for query: String, lane: NotmuchClient.Lane) async {
        guard ReplyBump.applies(toQuery: query) else {
            if !sentThreadDates.isEmpty { sentThreadDates = [:] }
            return
        }
        let clause = state.sentFolderClause()
        guard !clause.isEmpty else { return }
        // A failed/cancelled query keeps the last-known map: an empty map would
        // un-bump every row the next splice/reconcile touches.
        guard let sent = try? await state.notmuch.search(.freeText("(\(clause))"),
                                                         limit: Self.sentBumpLimit,
                                                         lane: lane) else { return }
        sentThreadDates = Dictionary(sent.map { ($0.threadID, $0.date) },
                                     uniquingKeysWith: max)
    }

    private func reload() async {
        // notmuch search is millisecond-fast; the whole mailbox loads at once and the
        // fixed-row-height List virtualizes it. Show a skeleton only when the query
        // itself changes (folder switch / search), never on a sync/mark-read refresh.
        let query = state.effectiveQuery.string
        let queryChanged = query != loadedQuery
        // List window. A fresh folder/search starts capped again; "Load all" lifts it.
        if queryChanged { loadAll = false }
        let useAll = (!queryChanged && loadAll) || listLimitSetting <= 0
        let limit: Int? = useAll ? nil : listLimitSetting
        // Debounce same-query refreshes. Each triage (delete/archive/move/spam) bumps
        // inboxVersion → a re-query; deleting several in a row would otherwise run a full
        // re-search per click. The optimistic hide already updated the view, so coalesce
        // the bursts: a newer bump cancels this task (.task(id:)) before the search runs.
        // A query change (folder switch / search) is never debounced — it's immediate.
        if !queryChanged {
            try? await Task.sleep(nanoseconds: 250_000_000)
            if Task.isCancelled { return }
        }
        // Triage-only refresh (no new mail, no folder/search change): reconcile just the
        // threads triage touched — re-fetch each and splice — instead of re-querying the
        // whole mailbox. This is what makes triage O(touched) and "Load all" cheap.
        // Untracked changes leave `dirty` empty, so they fall through to the full re-query.
        // Triage FIRST, unconditionally — the user is waiting on it. Even when new
        // mail also arrived, the touched threads reconcile before the splice's
        // probe queries run (probes-before-triage made delete feel ~1s sluggish
        // under post-delete sync contention — the 2026-07-07 regression).
        if !queryChanged, !dirty.isEmpty {
            await reconcileDirty()
            if state.mailArrived == lastMailArrived { return }   // pure triage — done
        }
        // New-mail tick with a known DB revision: splice only the threads whose
        // messages actually changed since the last commit (a lastmod window)
        // instead of re-querying + rebuilding the whole list — this is what makes
        // an 8s index tick during a long download O(changed), not O(mailbox).
        // Falls back to the full path when the window is unknown (first load, DB
        // swap) or big (initial sync), where one re-query beats many splices.
        if !queryChanged, state.mailArrived != lastMailArrived,
           await spliceChangedThreads(query: query) == true {
            return
        }
        lastMailArrived = state.mailArrived
        dirty = []   // a full re-query supersedes any pending scoped work
        // Reply-bump data first — it's a fast capped query, and preparing rows
        // below needs it (a bump-less first paint would visibly re-order rows a
        // beat later when the full results land). INTERACTIVE lane, because
        // this await sits on the reload's critical path — the user is waiting
        // on the list. On the background lane it parked behind every
        // interactive call AND the assistant's long re-classification passes,
        // so each typing-pause reload queued behind the slowest background
        // query before painting anything (the 2026-07-12 "typing feels slow /
        // search never commits" priority inversion).
        await refreshSentDates(for: query, lane: .interactive)
        if Task.isCancelled { return }
        // Cache folder/account views (not per-keystroke searches) for instant switch-back.
        let cacheable = state.searchText.isEmpty
        if queryChanged {
            if cacheable, let cached = threadsByQuery[query] {
                threads = prepared(cached); recompute(); isLoading = false   // show last-known, refresh below
            } else {
                // First visit, no cache. Render a fast first page NOW instead of blocking on
                // the full whole-mailbox search; the complete list loads just below.
                let t0 = Date()
                let page = prepared((try? await state.notmuch.search(state.effectiveQuery, limit: Self.firstPageLimit, includeSnoozed: state.isExplicitSearch)) ?? [])
                if Task.isCancelled { return }
                DebugLog.info("reload: first page \(page.count) rows in \(Int(Date().timeIntervalSince(t0) * 1000))ms")
                if page.isEmpty { threads = []; recompute(); isLoading = true }   // nothing yet → skeleton
                else { threads = page; recompute(); isLoading = false }
            }
        }
        // Revision probe BEFORE the authoritative search (but after the fast first
        // paint, so keystroke searches don't pay for it): changes landing between
        // this probe and the commit fall inside the NEXT splice window — re-splicing
        // already-seen truth is a no-op, missing a window would strand a row.
        let revisionAtLoad = (try? await state.notmuch.databaseRevision()) ?? nil
        let tFull = Date()
        let fresh = prepared((try? await state.notmuch.search(state.effectiveQuery, limit: limit, includeSnoozed: state.isExplicitSearch)) ?? [])
        DebugLog.info("reload: list \(fresh.count) rows (limit=\(limit.map(String.init) ?? "all")) in \(Int(Date().timeIntervalSince(tFull) * 1000))ms (queryChanged=\(queryChanged))")
        // A newer query (a keystroke in the search field) or a sync bump may have
        // superseded us while the search ran. `.task(id:)` cancels us, but the await
        // above can still resolve afterward — committing here would overwrite the newer
        // results (e.g. the slow full-inbox query landing on top of fast search results,
        // leaving the inbox showing while the search box stays populated). Bail instead.
        if Task.isCancelled { return }
        // Same results as already shown (a version bump that changed nothing):
        // committing anyway would force a FULL table rebuild for a visually
        // identical list — most of the redraw flashing during background churn.
        // The result is still authoritative as of the probe, so advance the
        // splice window — and settle the cap flag (an uncapped "Load all" whose
        // results match the capped window must still stop the footer spinner) —
        // before bailing.
        if !queryChanged, fresh == threads {
            listIsCapped = limit.map { fresh.count >= $0 } ?? false
            indexRevision = revisionAtLoad
            return
        }
        threads = fresh
        // The window is capped iff this full search actually hit the limit (more exist).
        // Recorded here so later triage shrinking `threads` doesn't wrongly flip it.
        listIsCapped = limit.map { fresh.count >= $0 } ?? false
        // Keep optimistic hides ONLY for rows still present in the fresh results — i.e.
        // a delete/move whose tag hasn't committed yet. Clearing them all made a
        // multi-delete flicker (each message's reload cleared the veil before the
        // others were tagged, so they popped back in, then vanished again). On a query
        // change the veil is irrelevant, so drop it entirely.
        if queryChanged { optimisticallyHidden = [] }
        else { optimisticallyHidden = optimisticallyHidden.intersection(Set(fresh.map(\.id))) }
        // Optimistic reads: notmuch is now authoritative. Drop ids it confirms read (or
        // that left the view), keeping only rows STILL unread in the fresh data — i.e. a
        // read whose tag hasn't committed yet — so the dot never flickers back.
        // Guarded: assigning an unchanged set still publishes app-wide.
        if queryChanged {
            if !state.optimisticallyRead.isEmpty { state.optimisticallyRead = [] }
            // Flag overlay too: committed reloads are authoritative.
            if !state.optimisticFlagState.isEmpty { state.optimisticFlagState = [:] }
        } else {
            let pruned = state.optimisticallyRead.intersection(Set(fresh.filter(\.isUnread).map(\.id)))
            if pruned != state.optimisticallyRead { state.optimisticallyRead = pruned }
            // Flag overlay: drop entries the fresh truth now agrees with —
            // keep only writes still in flight (same rule as the read dots).
            let freshFlagged = Dictionary(fresh.map { ($0.topMessageID, $0.isFlagged) },
                                          uniquingKeysWith: { a, _ in a })
            let prunedFlags = state.optimisticFlagState.filter { id, on in freshFlagged[id] != on }
            if prunedFlags != state.optimisticFlagState { state.optimisticFlagState = prunedFlags }
        }
        recompute()
        rebuildVerdicts()   // new thread set → refresh badges (separate from recompute)
        // Re-fetch open threads' sub-message previews off the COMMITTED reload,
        // not just the new-mail tick: that tick can fire from a mid-sync index
        // pass, before a reply's file is in the index — the refetch then returns
        // the same stale list and nothing re-triggers when the row itself
        // catches up (seen live: a thread row showing "20" over children stuck
        // at 19). Whatever query produced these rows also sees their new mail.
        refreshExpandedPreviews()
        if cacheable { threadsByQuery[query] = fresh }
        loadedQuery = query
        indexRevision = revisionAtLoad   // arm the incremental splice from this commit
        isLoading = false
        state.dismissLaunchOverlayWhenReady()   // first full list commit → launch splash can go
        // On a query change (notably clearing the search), keep the selected thread
        // selected and scroll it into view so the user sees where it sits in the timeline.
        if queryChanged { revealSelectedThread() }
        state.prefetchThreads(Array(fresh.prefix(50)))   // warm the reader cache for the top only
        #if DEV_NO_WEBKIT
        DebugLog.log("list: \(threads.count) threads for query=\(query)")
        #endif
    }

    /// The DB revision the list last committed (full load or splice). nil until the
    /// first full commit, or when the probe fails — either way the next new-mail
    /// tick takes the full path and re-arms.
    @State private var indexRevision: NotmuchClient.DatabaseRevision? = nil
    /// Above this many changed threads, one full re-query (a single table rebuild)
    /// beats N scoped re-fetches — notably during the initial big download.
    private static let spliceLimit = 50

    /// Incremental new-mail path: resolve which threads changed since the last
    /// committed revision (lastmod window) and splice exactly those rows in/out.
    /// Returns nil to demand a full re-query (unknown/stale revision, probe
    /// failure, oversized window); true when the tick is fully handled. All the
    /// splice work is idempotent re-fetch-of-truth, so a cancelled pass simply
    /// leaves the window unadvanced and the superseding reload re-covers it.
    private func spliceChangedThreads(query: String) async -> Bool? {
        guard let last = indexRevision,
              let now = (try? await state.notmuch.databaseRevision()) ?? nil,
              now.uuid == last.uuid else { return nil }
        guard now.revision > last.revision else {   // quiet tick — nothing to do
            lastMailArrived = state.mailArrived
            return true
        }
        guard let changed = try? await state.notmuch.changedThreadIDs(
                  from: last.revision + 1, to: now.revision, limit: Self.spliceLimit + 1),
              changed.count <= Self.spliceLimit else { return nil }
        if Task.isCancelled { return true }   // a newer reload owns the retry

        // Threads still pending in `dirty` are the user's own triage, reconciled
        // (with the veil/read-overlay bookkeeping) by reload() BEFORE this runs —
        // don't fight the veil by re-splicing them here.
        let handled = Set(dirty.map(\.threadID))
        let pending = changed.filter { !handled.contains($0) }
        guard !pending.isEmpty else {
            indexRevision = now
            lastMailArrived = state.mailArrived
            return true
        }

        // Reply-bump data, same as the full path — a fresh reply must lift its
        // thread when the Sent copy is what changed. One cheap capped query,
        // paid only when there is actually something to splice. Background
        // lane: the splice is a new-mail tick, not something a user awaits.
        await refreshSentDates(for: query, lane: .background)

        let base = state.effectiveQuery
        var touched = 0
        let t0 = Date()
        for tid in pending {
            if Task.isCancelled { return true }
            let fresh = (try? await state.notmuch.search(base.and(.thread(tid)), limit: 1, lane: .background)) ?? []
            if let i = threads.firstIndex(where: { $0.threadID == tid }) {
                if let updated = fresh.first {
                    if bumped(updated) != threads[i] { replaceRow(at: i, with: updated); touched += 1 }
                } else {
                    threads.remove(at: i); touched += 1        // left this view
                }
            } else if let updated = fresh.first {
                threads = sortedByDate(threads + [bumped(updated)])   // new arrival
                touched += 1
            }
        }
        indexRevision = now
        lastMailArrived = state.mailArrived
        if touched > 0 {
            recompute()
            rebuildVerdicts()
            refreshExpandedPreviews()
        }
        DebugLog.info("splice: \(changed.count) changed thread(s), \(touched) row change(s) in \(Int(Date().timeIntervalSince(t0) * 1000))ms (rev \(last.revision + 1)..\(now.revision))")
        return true
    }

    /// Reconcile ONLY the threads triage touched: re-fetch each within the current query
    /// and splice the authoritative result into `threads` — replace it (its count / flags /
    /// unread changed) or remove it (it left this view). notmuch is single-writer, so this
    /// runs after the triage's tag commits (the reload it triggers fires post-write). On
    /// cancellation it leaves `dirty` intact so the next reload retries — re-fetch is
    /// idempotent, so re-splicing the same truth is a no-op.
    private func reconcileDirty() async {
        var seen = Set<String>()
        let targets = dirty.filter { seen.insert($0.threadID).inserted }   // unique threads
        let base = state.effectiveQuery
        var resolved = Set<String>()   // threadIDs fully settled → drop from dirty
        var unveil = Set<String>()     // thread ids confirmed gone → lift their veil
        var clearRead = Set<String>()  // thread ids notmuch confirms read → drop the read overlay
        let t0 = Date()
        for t in targets {
            if Task.isCancelled { break }   // dirty intact → next reload retries
            let fresh = (try? await state.notmuch.search(base.and(.thread(t.threadID)), limit: 1)) ?? []
            if let i = threads.firstIndex(where: { $0.threadID == t.threadID }) {
                if let updated = fresh.first {
                    replaceRow(at: i, with: updated)                      // still here → new count/flags/unread/date
                    if !updated.isUnread { clearRead.insert(t.id) }       // read committed → drop overlay
                    // A pending HIDE (trash/archive/move) that STILL matches the query means
                    // its tag hasn't committed yet — keep it veiled so it doesn't flicker
                    // back, and keep it dirty so a later reconcile removes it once the tag
                    // lands. A non-hidden change (flag/unread) is settled.
                    if !optimisticallyHidden.contains(t.id) { resolved.insert(t.threadID) }
                } else {
                    threads.remove(at: i)                                 // confirmed gone from this view
                    unveil.insert(t.id); clearRead.insert(t.id); resolved.insert(t.threadID)
                }
            } else {
                if let updated = fresh.first { threads = sortedByDate(threads + [bumped(updated)]) }   // re-entered (rare)
                unveil.insert(t.id); clearRead.insert(t.id); resolved.insert(t.threadID)
            }
        }
        if !clearRead.isEmpty { state.optimisticallyRead.subtract(clearRead) }   // read overlay reconciles per-row
        dirty.removeAll { resolved.contains($0.threadID) }
        if !unveil.isEmpty { optimisticallyHidden.subtract(unveil) }   // one mutation → one recompute via onChange
        else { recompute() }                                            // no veil change → reflect any thread updates
        DebugLog.info("reconcile: \(targets.count) thread(s), \(resolved.count) resolved in \(Int(Date().timeIntervalSince(t0) * 1000))ms")
    }

    /// Keep the selected thread visible across a query change: if it's in the new
    /// results, ask the list to scroll to it.
    private func revealSelectedThread() {
        guard let sel = selection.selectedMessageIDs.first,
              displayedThreads.contains(where: { $0.id == sel }) else { scrollTarget = nil; return }
        // Re-trigger even if the same row was the previous target.
        scrollTarget = nil
        DispatchQueue.main.async { scrollTarget = sel }
    }

    /// Expand/collapse a thread's inline message preview, loading it on first open.
    private func toggleExpand(_ thread: ThreadSummary) {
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
    /// otherwise cached in @State for the session).
    private func refreshExpandedPreviews() {
        for tid in expanded {
            guard let top = threads.first(where: { $0.threadID == tid })?.topMessageID else { continue }
            loadPreview(threadID: tid, top: top)
        }
    }

    /// Clear the unread dot on cached sub-rows whose thread the user just read.
    /// The overlay is keyed by ROW id (the thread's top message id); opening a
    /// thread reads the whole conversation, so every cached sub-message follows.
    private func syncPreviewReadState() {
        guard !state.optimisticallyRead.isEmpty else { return }
        for (tid, msgs) in previews where msgs.contains(where: \.isUnread) {
            guard let row = threads.first(where: { $0.threadID == tid }),
                  state.optimisticallyRead.contains(row.id) else { continue }
            previews[tid] = msgs.map { $0.markedRead() }
        }
    }

    private func loadPreview(threadID: String, top: String) {
        Task {
            let msgs = (try? await state.notmuch.showThread(messageID: top)) ?? []
            for m in msgs { state.snippetStore.note(messageID: m.id, body: m.body, isHTML: m.isHTML) }
            previews[threadID] = msgs.sorted { $0.date > $1.date }   // newest first
            // Expanding is reading intent: backfill summaries for the newest
            // few sub-messages that have none (paced; see AppState).
            assistant.summarizeExpandedThread(msgs)
        }
    }

    // MARK: - Triage actions

    private enum Action { case archive, trash, restore, restoreFromFallen, restoreFromFallenToOriginal, move(MailFolder), addToFolder(MailFolder), removeFromFolder(MailFolder), markSpam, notSpam, toggleFlag, toggleUnread, setUnread(Bool), reply, replyAll, forward, snooze(Date), remind(Date) }

    /// Run a triage verb on one or more threads (a single row, the whole
    /// selection, or a right-click target set). For actions that remove threads
    /// from the view (archive/trash), advance the selection past them first so
    /// triage keeps flowing.
    private func perform(_ action: Action, on targets: [ThreadSummary]) {
        guard !targets.isEmpty else { return }
        // Record the touched threads so the reload they trigger reconciles just these
        // (re-fetch + splice), instead of re-querying the whole mailbox. Reply/forward
        // don't change the list, so they don't dirty anything.
        switch action {
        case .reply, .replyAll, .forward: break
        default:                          dirty.append(contentsOf: targets)
        }
        switch action {
        case .archive:
            dismiss(targets)
            state.archive(targets)
        case .trash:
            dismiss(targets)
            state.trash(targets)
        case .restore:
            // Un-delete: the thread leaves the Trash view for the Inbox.
            dismiss(targets)
            state.restore(targets)
        case .restoreFromFallen:
            // Hardlink-back, not an IMAP move — see AppState.restoreFromFallen.
            dismiss(targets)
            state.restoreFromFallen(targets)
        case .restoreFromFallenToOriginal:
            dismiss(targets)
            state.restoreFromFallenToOriginal(targets)
        case .move(let folder):
            dismiss(targets)
            state.move(targets, to: folder)
        // Labels do NOT dismiss: the mail is still in this view — it just
        // gained (or lost) a label. Dismissing would be the same bug the
        // ListEventVeil fix exists to prevent, one layer up.
        case .addToFolder(let folder):
            state.addToFolder(targets, folder: folder)
        case .removeFromFolder(let folder):
            state.removeFromFolder(targets, folder: folder)
        case .markSpam:
            dismiss(targets)
            state.markSpam(targets)
        case .notSpam:
            // In a spam view (smart view or junk-role folder), not-spam moves it
            // out → hide it. In the inbox it's just dismissing the assistant's
            // flag — the message stays put.
            if state.isSpamContext(state.sidebarSelection) { dismiss(targets) }
            state.markNotSpam(targets)
        case .toggleFlag:
            // Stage the pop for rows being flagged ON — the star that appears
            // on the reload consumes it (IconPop; never fires on a mere
            // re-render or scroll-in) — and set the optimistic overlay so the
            // star shows NOW, not when the tag write clears the queue.
            pops.stageFlags(targets.filter { !$0.isFlagged }.map(\.id))
            for t in targets { state.optimisticFlagState[t.topMessageID] = !t.isFlagged }
            targets.forEach { state.toggleFlag($0) }
        case .toggleUnread:
            // One batched write, not N concurrent ones (which collide on notmuch's
            // single-writer lock and silently fail). The whole selection takes one
            // state: if any are unread, mark all read; otherwise mark all unread.
            // Reached only from label-less surfaces (the `u` key) since the menu
            // moved to explicit verbs — a label can't contradict what this does.
            state.setUnread(!targets.contains { $0.isUnread }, threads: targets)
        case .setUnread(let unread):
            // The explicit direction from the menu's paired verbs — same single
            // batched write, no vote.
            state.setUnread(unread, threads: targets)
        case .snooze(let date):
            // Leaves every view until the wake (like archive, but with a return
            // ticket) — hide optimistically like the other removals.
            dismiss(targets)
            state.snooze(targets, until: date)
        case .remind(let date):
            pops.stageReminders(targets.map(\.topMessageID))   // the bell appears — let it pop
            state.remind(targets, at: date)   // nothing moves; just the scheduled ping
        case .reply, .replyAll, .forward:
            if let t = targets.first { openReply(action, for: t) }   // only meaningful for one
        }
    }

    /// Right-click acts on the whole selection if the clicked row is part of it,
    /// otherwise just that row (standard macOS behaviour).
    private func contextTargets(_ thread: ThreadSummary) -> [ThreadSummary] {
        let sel = selection.selectedMessageIDs
        // Only a genuine multi-selection needs the O(n) gather over all threads; the
        // common case (single selection, or right-clicking a non-selected row) is just
        // this one row. The context menu is built eagerly per cell on every rebuild, so
        // this must stay cheap.
        guard sel.count > 1, sel.contains(thread.id) else { return [thread] }
        return threads.filter { sel.contains($0.id) }
    }

    @ViewBuilder private func contextMenu(for thread: ThreadSummary) -> some View {
        let targets = contextTargets(thread)
        let n = targets.count
        if n == 1, thread.isDraftOnly {
            draftOnlyContextMenu(for: thread)
        } else {
            standardContextMenu(for: thread, targets: targets, n: n)
        }
    }

    /// The menu for a lone unsent draft: thread triage (flag/snooze/archive/
    /// spam/trash) would act on the draft itself, so the surface collapses to
    /// the draft verbs — exactly the reader toolbar's (Edit / Open in New
    /// Window / Discard). Mixed threads keep `standardContextMenu` for their
    /// received mail.
    @ViewBuilder private func draftOnlyContextMenu(for thread: ThreadSummary) -> some View {
        Button { openDraftEditor(thread) } label: {
            Label("Edit Draft", systemImage: "square.and.pencil")
        }
        Button { openWindow(id: "message", value: MessageWindowRequest(messageID: thread.topMessageID)) } label: {
            Label("Open in New Window", systemImage: "macwindow.on.rectangle")
        }
        Divider()
        // Confirmed via the list's DraftDiscardConfirm dialog — never delete
        // without confirming.
        Button(role: .destructive) { draftToDiscard = .thread(thread) } label: {
            Label("Discard Draft…", systemImage: "trash")
        }
        Divider()
        // Inspection is exempt from the draft collapse (it inspects, it
        // doesn't triage) — see RawSourceView.
        Button {
            openWindow(id: "raw-source", value: RawSourceRequest(messageID: thread.topMessageID, subject: thread.subject))
        } label: {
            Label("View Raw Source", systemImage: "doc.plaintext")
        }
    }

    @ViewBuilder private func standardContextMenu(for thread: ThreadSummary,
                                                  targets: [ThreadSummary], n: Int) -> some View {
        // Labels come from the shared oracle (live state + one wording),
        // rebuilt fresh on right-click via the eager-menu rebuild seam.
        let actions = state.messageActions(for: thread, count: n)
        if actions.isFallen {
            fallenContextMenu(actions: actions, targets: targets)
        } else {
            standardContextMenuLive(for: thread, targets: targets, n: n, actions: actions)
        }
    }

    /// Fallen collapses the WHOLE context menu to Restore to Inbox +
    /// Delete Forever (owner ruling 2026-07-23) — every other verb assumes a
    /// live server copy. Mixed selections: gated by the CLICKED thread +
    /// view context, same precedent `isTrashed`/`spamAction` already use
    /// above (decide off the clicked row, apply to the whole `targets`) — safe
    /// here because `AppState.restoreFromFallen`/`deleteForeverFromFallen`
    /// already resolve to just the fallen-tagged message-ids WITHIN
    /// `targets` (Stage 3a's `thread:… and tag:vireo::fallen` selector), so
    /// an incidental non-fallen thread caught in a mixed selection is a
    /// no-op, never touched. (A mixed fallen/live selection is already an
    /// edge case in this app: fallen-tagged mail is excluded from every
    /// view except the Fallen nest itself, whose query is exactly
    /// `tag:vireo::fallen` — reachable only via a raw tag-naming search.)
    @ViewBuilder private func fallenContextMenu(actions: MessageActions, targets: [ThreadSummary]) -> some View {
        Button { perform(.restoreFromFallen, on: targets) } label: {
            Label(actions.restoreFallenLabel, systemImage: "arrow.uturn.backward")
        }
        Button { perform(.restoreFromFallenToOriginal, on: targets) } label: {
            Label(actions.restoreOriginalLabel, systemImage: "folder")
        }
        Button(role: .destructive) { deleteForeverTarget = .threads(targets) } label: {
            Label(actions.deleteForeverLabel, systemImage: "trash.slash")
        }
    }

    /// Change Flock — correct the assistant's mail-kind. Rows have only a
    /// display sender, so the "Always File …" rule resolves addresses lazily.
    /// A multi-select re-files EVERY selected message; "Always File …" then
    /// writes one rule per distinct sender in the selection. Shared by the
    /// single-select and multi-select mounts in `standardContextMenuLive`.
    @ViewBuilder private func changeFlockMenu(targets: [ThreadSummary], n: Int,
                                              actions: MessageActions) -> some View {
        if actions.showsChangeFlock {
            Menu {
                ChangeFlockItems(current: actions.currentKind,
                                 senderLabel: n > 1 ? "These Senders" : "This Sender") { kind, remember in
                    if remember {
                        Task {
                            for target in targets {
                                let addr = await state.senderAddress(ofMessageID: target.topMessageID)
                                state.setMessageKind(messageID: target.topMessageID, kind: kind, sender: addr, remember: true)
                            }
                        }
                    } else {
                        for target in targets {
                            state.setMessageKind(messageID: target.topMessageID, kind: kind, sender: nil, remember: false)
                        }
                    }
                }
            } label: {
                Label(actions.changeFlockLabel, systemImage: "square.grid.2x2")
            }
        }
    }

    @ViewBuilder private func standardContextMenuLive(for thread: ThreadSummary,
                                                       targets: [ThreadSummary], n: Int,
                                                       actions: MessageActions) -> some View {
        Button { perform(.toggleFlag, on: targets) } label: {
            Label(actions.flagToggle.label, systemImage: actions.flagToggle.systemImage)
        }
        .keyboardShortcut("s", modifiers: [])
        // Read state: a single row gets the live toggle; a multi-select gets
        // BOTH explicit verbs — the old single toggle labeled itself from the
        // clicked row while the batched action took its own any-unread vote,
        // so on a mixed selection the menu could say one thing and do the
        // other (field find 2026-08-03; the oracle decides, rule #6).
        if actions.showsBothReadActions {
            Button { perform(.setUnread(false), on: targets) } label: {
                Label(actions.markReadAction.label, systemImage: actions.markReadAction.systemImage)
            }
            Button { perform(.setUnread(true), on: targets) } label: {
                Label(actions.markUnreadAction.label, systemImage: actions.markUnreadAction.systemImage)
            }
        } else {
            Button { perform(.toggleUnread, on: targets) } label: {
                Label(actions.readToggle.label, systemImage: actions.readToggle.systemImage)
            }
            .keyboardShortcut("u", modifiers: [])
        }
        if n == 1 {
            Divider()
            Button { openWindow(id: "message", value: MessageWindowRequest(messageID: thread.topMessageID)) } label: {
                Label("Open in New Window", systemImage: "macwindow.on.rectangle")
            }
            // Export the thread's top message as a raw .eml (a copy of its
            // maildir file) — parity with File ▸ Save As….
            Button { state.exportMessage(messageID: thread.topMessageID, subject: thread.subject) } label: {
                Label("Save As…", systemImage: "square.and.arrow.down")
            }
            // Headers, body, MIME structure exactly as stored — see RawSourceView.
            Button {
                openWindow(id: "raw-source", value: RawSourceRequest(messageID: thread.topMessageID, subject: thread.subject))
            } label: {
                Label("View Raw Source", systemImage: "doc.plaintext")
            }
            // Datadog-style include/exclude: turn a property of THIS message into a
            // search chip. Sender address is resolved lazily (the row only has a
            // display string).
            Menu {
                Button { addSenderChip(thread, domain: false, negated: false) } label: {
                    Label("Mail from this Sender", systemImage: "person.crop.circle.badge.checkmark")
                }
                Button { addSenderChip(thread, domain: false, negated: true) } label: {
                    Label("Exclude this Sender", systemImage: "person.crop.circle.badge.minus")
                }
                Divider()
                Button { addSenderChip(thread, domain: true, negated: false) } label: {
                    Label("Mail from this Domain", systemImage: "at.circle")
                }
                Button { addSenderChip(thread, domain: true, negated: true) } label: {
                    Label("Exclude this Domain", systemImage: "at.circle.fill")
                }
            } label: {
                Label("Search", systemImage: "magnifyingglass")
            }
            // Screening correction loop — the row only has a display string, so
            // (like the Search items) the address resolves lazily on click and
            // no checkmark is shown; the reader's sender menu has the stateful
            // version.
            Menu {
                Button { setSenderOverride(.automated, for: thread) } label: {
                    Label("as Automated", systemImage: "gearshape.2")
                }
                Button { setSenderOverride(.person, for: thread) } label: {
                    Label("as a Person", systemImage: "person.fill.checkmark")
                }
                Divider()
                Button { setSenderOverride(nil, for: thread) } label: {
                    Label("Use Heuristics", systemImage: "wand.and.stars")
                }
            } label: {
                Label("Treat Sender", systemImage: "person.crop.circle.badge.questionmark")
            }
            // Change Flock — mounted here for single-select so it keeps its
            // spot beside Treat Sender; the multi-select mount is below,
            // OUTSIDE this n == 1 cluster (the 2026-08-21 miss: the block
            // lived only in here, so a multi-selection never reached it).
            changeFlockMenu(targets: targets, n: n, actions: actions)
            Divider()
            if thread.hasDraft {
                // The thread holds an unsent draft — offer the draft verbs
                // instead of reply verbs (which are meaningless on unsent
                // mail; on a mixed thread the reader toolbar still offers
                // them per received message). Discard confirms via the list's
                // DraftDiscardConfirm dialog.
                Button { openDraftEditor(thread) } label: {
                    Label("Edit Draft", systemImage: "square.and.pencil")
                }
                Button(role: .destructive) { draftToDiscard = .thread(thread) } label: {
                    Label("Discard Draft…", systemImage: "trash")
                }
            } else {
                Button { perform(.reply, on: targets) } label: { Label("Reply", systemImage: "arrowshape.turn.up.left") }
                    .keyboardShortcut("r", modifiers: [])
                Button { perform(.replyAll, on: targets) } label: { Label("Reply All", systemImage: "arrowshape.turn.up.left.2") }
                    .keyboardShortcut("a", modifiers: [])
                Button { perform(.forward, on: targets) } label: { Label("Forward", systemImage: "arrowshape.turn.up.right") }
                    .keyboardShortcut("f", modifiers: [])
            }
        }
        // Multi-select mount for Change Flock (single-select mounts inside the
        // n == 1 cluster above, beside Treat Sender).
        if n > 1 {
            changeFlockMenu(targets: targets, n: n, actions: actions)
        }
        Divider()
        if state.sidebarSelection == "snoozed" {
            // Already sleeping — the only time verb that makes sense is waking it.
            Button {
                targets.forEach { t in
                    if let pending = state.reminders.pending(forMessageID: t.topMessageID) {
                        state.cancelReminder(pending)
                    }
                }
                dismiss(targets)
            } label: {
                Label(n > 1 ? "Wake \(n) Now" : "Wake Now", systemImage: "sunrise")
            }
        } else {
            // Snooze = archive with a return ticket; Remind Me leaves it in place
            // and pings later. Both post a system notification at the chosen time.
            Menu {
                SnoozeMenuItems { date in perform(.snooze(date), on: targets) } custom: {
                    state.customSnoozeRequest = CustomSnoozeRequest(kind: .snooze) { date in
                        perform(.snooze(date), on: targets)
                    }
                }
            } label: {
                Label(n > 1 ? "Snooze \(n)" : "Snooze", systemImage: "clock")
            }
            Menu {
                SnoozeMenuItems { date in perform(.remind(date), on: targets) } custom: {
                    state.customSnoozeRequest = CustomSnoozeRequest(kind: .reminder) { date in
                        perform(.remind(date), on: targets)
                    }
                }
            } label: {
                Label("Remind Me", systemImage: "bell")
            }
            // Live pending reminders on the selection — right-click rebuilds the
            // row's menu (the eager-menu rule), so this reads current state.
            let withReminders = targets.compactMap { t in
                state.reminders.pending(forMessageID: t.topMessageID)
                    .flatMap { $0.kind == .reminder ? $0 : nil }
            }
            if !withReminders.isEmpty {
                Button(role: .destructive) {
                    withReminders.forEach { state.cancelReminder($0) }
                } label: {
                    Label(withReminders.count > 1 ? "Cancel \(withReminders.count) Reminders"
                                                  : "Cancel Reminder",
                          systemImage: "bell.slash")
                }
            }
        }
        Divider()
        Button { perform(.archive, on: targets) } label: { Label(actions.archiveLabel, systemImage: "archivebox") }
            .keyboardShortcut("e", modifiers: [])
        Menu {
            MoveToFolderItems(state: state) { folder in perform(.move(folder), on: targets) }
        } label: {
            Label(actions.moveLabel, systemImage: "folder")
        }
        // Applies AND removes, including across a multi-selection. The row
        // can't know which labels a message already carries (a ThreadSummary
        // has no filenames, and resolving them per row would put a second
        // notmuch query on the reload hot path), so nothing shows as checked
        // here — but either verb is safe to issue: TriageEngine resolves the
        // per-message reality, and a removal that would take the last copy
        // becomes a move to the archive instead.
        if actions.showsAddToFolder {
            Menu {
                AddToFolderItems(state: state,
                           accountMaildirs: folderAccounts(for: targets),
                           current: Set(actions.currentFolders)) { folder in
                    perform(.addToFolder(folder), on: targets)
                } onRemove: { folder in
                    perform(.removeFromFolder(folder), on: targets)
                }
            } label: {
                Label(actions.addToFolderLabel, systemImage: "tag")
            }
        }
        let spam = actions.spamAction
        if spam.isRescue {
            // In any spam view (smart view OR a junk-role folder) the only
            // meaningful move is rescuing it.
            Button { perform(.notSpam, on: targets) } label: {
                Label(spam.label, systemImage: spam.systemImage)
            }
            .keyboardShortcut("!", modifiers: [])
        } else {
            Button { perform(.markSpam, on: targets) } label: {
                Label(spam.label, systemImage: spam.systemImage)
            }
            .keyboardShortcut("!", modifiers: [])
            // The assistant flagged one of these (Flag?) or a heuristic layer
            // suspects one (Spam?) but it's still in the inbox — it's unsure,
            // so also offer to dismiss the suspicion as not spam.
            if targets.contains(where: { assistantVerdicts[$0.id]?.kind == .wouldFlag || $0.isSuspectedSpam }) {
                Button { perform(.notSpam, on: targets) } label: {
                    Label(n > 1 ? "Mark \(n) as not spam" : "Mark as not spam", systemImage: "checkmark.shield")
                }
            }
        }
        // isFallen never reaches here — `standardContextMenu` branches to
        // `fallenContextMenu` before this function is ever called.
        if actions.isTrashed {
            // In a Trash view the destructive slot flips to rescue: trashing
            // what's already trashed is meaningless — Restore un-deletes.
            Button { perform(.restore, on: targets) } label: {
                Label(actions.restoreLabel, systemImage: "arrow.uturn.backward")
            }
        } else {
            Button(role: .destructive) { perform(.trash, on: targets) } label: { Label(actions.trashLabel, systemImage: "trash") }
                .keyboardShortcut("#", modifiers: [])
        }
        // Manual "run on selection" (WORKFLOWS.md §3 "manual"): every eligible
        // workflow — including disabled ones, the "macro that never
        // auto-fires" pattern — runs its actions on the selection as-is; the
        // condition is never re-evaluated. Built fresh off `state.workflows`
        // each time the menu opens (the eager-menu-rebuild-on-right-click rule).
        let runnableWorkflows = AppState.eligibleForManualRun(state.workflows)
        if !runnableWorkflows.isEmpty {
            Menu {
                ForEach(runnableWorkflows) { workflow in
                    Button {
                        let ids = targets.map(\.threadID)
                        Task { await state.runWorkflowOnSelection(workflow, threadIDs: ids) }
                    } label: {
                        Text(workflow.name)
                    }
                    .help(workflow.summary)
                }
            } label: {
                Label("Run Workflow", systemImage: "bolt")
            }
        }
        // Unsubscribe — the ORACLE decides (known list sender, single
        // selection, not a spam context; `AppState.knownSubscription` is the
        // lookup it resolved), so this menu and every other surface agree.
        if actions.showsUnsubscribe, let sub = state.knownSubscription(for: thread) {
            Divider()
            Button { state.unsubscribe(sub) } label: {
                Label(actions.unsubscribeAction.label, systemImage: actions.unsubscribeAction.systemImage)
            }
        }
        // Report Spam — the tier below unsubscribe. The oracle allows it only on
        // a single-message thread, where `topMessageID` names the ONE message
        // whose headers get reported. This is the surface that matters: the Spam
        // folder is a LIST, and scoping the verb to the reader alone made it
        // invisible exactly where a user goes to act on junk (field find
        // 2026-08-02).
        if actions.showsReportAbuse {
            if !actions.showsUnsubscribe { Divider() }
            Button { state.reportAbuse(messageID: thread.topMessageID) } label: {
                Label(actions.reportAbuseAction.label,
                      systemImage: actions.reportAbuseAction.systemImage)
            }
            .disabled(!actions.reportAbuseEnabled)
        }
    }

    /// Turn this row's sender (or sender domain) into a search chip — the
    /// include/exclude affordance. The summary row has no structured address, so
    /// resolve it from the message file first; a failed lookup just does nothing.
    private func addSenderChip(_ thread: ThreadSummary, domain: Bool, negated: Bool) {
        Task {
            guard let addr = await state.senderAddress(ofMessageID: thread.topMessageID) else { return }
            let value = domain
                ? "*" + (addr.split(separator: "@").last.map(String.init) ?? addr)
                : addr
            state.addSearchChip(field: "from", value: value, negated: negated)
        }
    }

    /// Record a screening override for this row's sender. Same lazy address
    /// resolution as `addSenderChip`; a failed lookup just does nothing.
    private func setSenderOverride(_ verdict: SenderOverrideStore.Verdict?, for thread: ThreadSummary) {
        Task {
            guard let addr = await state.senderAddress(ofMessageID: thread.topMessageID) else { return }
            state.setSenderOverride(verdict, for: addr)
        }
    }

    /// Reply/forward need the parsed message; the list only holds a summary, so
    /// load the thread's top message on demand, then hand off to the composer.
    /// Resume the draft inside this thread in the composer (context-menu path).
    /// A session already open in its own window is FRONTED, not duplicated.
    private func openDraftEditor(_ thread: ThreadSummary) {
        Task {
            if let windowID = await state.editDraft(inThread: thread.topMessageID) {
                openWindow(id: "compose", value: windowID)
            }
        }
    }

    /// Right-click menu for an expanded thread's SUB-MESSAGE row — the shared
    /// message-scoped menu (the same object as a conversation block, at a
    /// different zoom level). Drafts collapse to the draft verbs; discard
    /// confirms via the list's DraftDiscardConfirm dialog. `state`/`openWindow`
    /// ride in explicitly: the hosted row tree carries no SwiftUI environment.
    @ViewBuilder private func childContextMenu(for m: ParsedMessage) -> some View {
        MessageMenuItems(state: state, openWindow: openWindow, message: m,
                         onDiscardDraft: { draftToDiscard = .message(m) },
                         onDeleteForever: { deleteForeverTarget = .messageIDs([m.id]) })
    }

    /// Delete / forward-delete on the selection. A LONE selected draft asks to
    /// discard it instead (unsent mail shouldn't silently land in Trash — and
    /// Discard also cleans up the server copy); everything else trashes as before.
    private func deleteKeyPressed() {
        let t = selectedThreads
        guard !t.isEmpty else { return }
        // Fallen: Delete Forever is destructive and menu-only (it always
        // confirms) — the bare key must not silently Trash vault-only mail,
        // which has no live copy for Trash to act on (owner ruling 2026-07-23).
        if state.sidebarSelection == "fallen" { return }
        if t.count == 1, let only = t.first, only.isDraftOnly {
            draftToDiscard = .thread(only)
            return
        }
        perform(.trash, on: t)
    }

    /// What a pending list Discard acts on: a whole draft thread row (menu /
    /// Delete key), or ONE sub-message of an expanded thread (child-row menu).
    private enum DraftDiscardTarget {
        case thread(ThreadSummary)
        case message(ParsedMessage)
    }

    /// What a pending Delete Forever acts on: a batched thread selection (the
    /// list's own selector, right-click on a Fallen row) or specific
    /// message-ids (the sub-message child-row menu, one zoom level down —
    /// same shape as `DraftDiscardTarget`).
    private enum FallenDeleteTarget {
        case threads([ThreadSummary])
        case messageIDs([String])
    }
    private func fallenDeleteTargetCount(_ target: FallenDeleteTarget) -> Int {
        switch target {
        case .threads(let t):    return t.count
        case .messageIDs(let i): return i.count
        }
    }
    /// Delete Forever, CONFIRMED: hide the row(s) now (thread targets only —
    /// a sub-message delete doesn't remove the parent row) and hand off to
    /// the engine.
    private func deleteForeverConfirmed(_ target: FallenDeleteTarget) {
        switch target {
        case .threads(let threads):
            dismiss(threads)
            dirty.append(contentsOf: threads)
            state.deleteForeverFromFallen(threads)
        case .messageIDs(let ids):
            state.deleteForeverFromFallen(messageIDs: ids)
        }
    }

    /// Discard a CONFIRMED draft: a draft-only thread leaves every view, so hide
    /// its row now (the triage convention); a mixed thread's row (or an expanded
    /// thread losing one sub-message) stays — only the draft disappears on the
    /// reindex. The deletion itself is always the composer's discard path.
    private func discardDraft(_ target: DraftDiscardTarget) {
        switch target {
        case .thread(let thread):
            dirty.append(thread)
            if thread.isDraftOnly { dismiss([thread]) }
            Task { await state.discardDraft(inThread: thread.topMessageID) }
        case .message(let m):
            state.discardDraftMessage(m)
        }
    }

    private func openReply(_ action: Action, for thread: ThreadSummary) {
        Task {
            // Target the latest message NOT sent by us, so the quote is the most recent
            // inbound reply — not the thread's root message (which `topMessageID` is).
            let msgs = (try? await state.notmuch.showThread(messageID: thread.topMessageID)) ?? []
            guard let m = state.replyTarget(in: msgs) else { return }
            switch action {
            case .reply:    state.reply(to: m, all: false)
            case .replyAll: state.reply(to: m, all: true)
            case .forward:  state.forward(m)
            default: break
            }
        }
    }

    /// Triage a set of rows out of the view *now*: move the selection past them and
    /// hide them immediately. The server move/tag runs in the background; the next
    /// reload (after it commits) clears the optimistic set, with notmuch authoritative.
    private func dismiss(_ targets: [ThreadSummary]) {
        advanceSelectionPast(targets)
        optimisticallyHidden.formUnion(targets.map(\.id))
        DebugLog.info("veil: hid \(targets.count) row(s)")   // keypress marker for latency triage
    }

    /// After archiving/trashing `targets`, select the nearest remaining thread so
    /// triage keeps flowing (rather than landing on an empty selection).
    private func advanceSelectionPast(_ targets: [ThreadSummary]) {
        let visible = displayedThreads
        let ids = Set(targets.map(\.id))
        guard let last = visible.lastIndex(where: { ids.contains($0.id) }) else { return }
        let next = visible[(last + 1)...].first { !ids.contains($0.id) }
            ?? visible[..<last].last { !ids.contains($0.id) }
        selection.selectedMessageIDs = next.map { [$0.id] } ?? []
    }

    /// Move the (collapsed) selection by `offset` from the last selected row (j/k).
    /// Unlike native arrow nav, a programmatic selection doesn't auto-scroll, so we
    /// nudge the list to the new row.
    private func moveSelection(by offset: Int) {
        let visible = displayedThreads
        guard !visible.isEmpty else { return }
        let targetID: String
        if let idx = visible.lastIndex(where: { selection.selectedMessageIDs.contains($0.id) }) {
            targetID = visible[min(max(idx + offset, 0), visible.count - 1)].id
        } else {
            targetID = visible[0].id
        }
        selection.selectedMessageIDs = [targetID]
        scrollTarget = nil
        DispatchQueue.main.async { scrollTarget = targetID }
    }

    private var selectedThreads: [ThreadSummary] {
        displayedThreads.filter { selection.selectedMessageIDs.contains($0.id) }
    }

    /// Single-key triage from the table (e/#/s/u/r/a/f), acting on the whole selection.
    /// Returns whether the key was consumed (j/k/arrows/delete/⌘A are handled in the
    /// table view itself). Never fires while the search field or composer has focus —
    /// the table only receives keys when it's first responder.
    private func handleTriageChar(_ ch: Character) -> Bool {
        let targets = selectedThreads
        guard !targets.isEmpty else { return false }
        // Fallen suppresses every one of these keys — vault-only mail has
        // no live server copy for any of them to act on (owner ruling
        // 2026-07-23). Restore/Delete Forever stay mouse-only (context
        // menu), matching this view's existing keyboard scope (Trash's own
        // Restore has no key either).
        if state.sidebarSelection == "fallen" { return false }
        switch ch {
        case "e": perform(.archive, on: targets);      return true
        case "#": perform(.trash, on: targets);        return true
        case "s": perform(.toggleFlag, on: targets);   return true
        case "u": perform(.toggleUnread, on: targets); return true
        case "r": perform(.reply, on: targets);        return true
        case "a": perform(.replyAll, on: targets);     return true
        case "f": perform(.forward, on: targets);      return true
        case "!":
            // Gmail's spam key, context-aware like the menu's spam slot: in a
            // spam view the meaningful verb is the rescue (the oracle
            // decides, so key and menu can never disagree).
            let spam = state.messageActions(for: targets[0], count: targets.count).spamAction
            perform(spam.isRescue ? .notSpam : .markSpam, on: targets)
            return true
        default:  return false
        }
    }
}

/// Bottom bar: a determinate sync bar (while pulling) over a row with the sync
/// status on the left and the message total on the right. Split out of
/// The orphaned-restore destination picker (BACKUPS.md §2.4, ruled
/// 2026-07-24): N fallen messages belong to accounts no longer in
/// Vireo — one button per configured account, Cancel leaves them safely in
/// Fallen. A confirmationDialog (not a custom sheet): the choice is a
/// short flat list of accounts made once, exactly the shape the system
/// control renders natively — and one decision AT RESTORE TIME was the
/// ruling, no persistent mapping to go stale. Its own ViewModifier so the
/// dialog gets its own node (ClearFallenConfirm's pattern; stacked
/// presenters on one node silently drop all but the last on macOS).
private struct FallenDestinationPicker: ViewModifier {
    @ObservedObject var state: AppState

    func body(content: Content) -> some View {
        content.confirmationDialog(
            title,
            isPresented: Binding(
                get: { state.fallenDestinationPrompt != nil },
                // The (.cancel) button and outside-dismiss both land here —
                // both mean "not now": rows stay parked for a later launch's
                // re-offer rather than being dropped. Explicit Cancel is the
                // drop; see the button below.
                set: { if !$0 { state.fallenDestinationPrompt = nil } }
            ),
            titleVisibility: .visible
        ) {
            ForEach(state.accounts) { account in
                Button(account.displayName.isEmpty ? account.address : account.displayName) {
                    state.retryOrphanedRestores(into: account)
                }
            }
            Button("Leave in Fallen", role: .cancel) { state.cancelOrphanedRestores() }
        } message: {
            Text("Their vault copies are intact. Pick an account to restore them into, or leave them in Fallen.")
        }
    }

    private var title: String {
        let n = state.fallenDestinationPrompt?.count ?? 0
        return n == 1
            ? "1 message belongs to an account that's no longer in Vireo."
            : "\(n) messages belong to accounts that are no longer in Vireo."
    }
}

/// The compact (bottom-layout) list's user-resizable column widths. Stored
/// absolute in UserDefaults; 0 = unset → the text-size-scaled default, so an
/// untouched layout still scales with Text Size. Dragging lives in the column
/// header; rows resolve through the same functions so header and cells align.
enum CompactListColumns {
    static let senderKey = "pmCompactSenderWidth"
    static let dateKey = "pmCompactDateWidth"
    static let senderBounds: ClosedRange<CGFloat> = 110...420
    static let dateBounds: ClosedRange<CGFloat> = 56...180
    static func sender(_ stored: Double, textSize ts: TextSize) -> CGFloat {
        let w = stored > 0 ? CGFloat(stored) : Theme.compactSenderWidth(ts)
        return min(max(w, senderBounds.lowerBound), senderBounds.upperBound)
    }
    static func date(_ stored: Double, textSize ts: TextSize) -> CGFloat {
        let w = stored > 0 ? CGFloat(stored) : ts.scaled(84)
        return min(max(w, dateBounds.lowerBound), dateBounds.upperBound)
    }
}

/// The bottom layout's footer relocation: the list publishes its footer inputs
/// up this preference and RootView.stackedDetail hosts the SyncFooter at the
/// WINDOW bottom (below the reader) — the status-bar position every
/// bottom-preview client uses. The closure is excluded from equality so
/// per-body closure identity never churns the ancestor.
struct ListFooterPreference: Equatable {
    var messageCount = 0
    var isCapped = false
    var isLoadingAll = false
    var onLoadAll: () -> Void = {}
    static func == (a: Self, b: Self) -> Bool {
        a.messageCount == b.messageCount && a.isCapped == b.isCapped
            && a.isLoadingAll == b.isLoadingAll
    }
    struct Key: PreferenceKey {
        static let defaultValue: ListFooterPreference? = nil
        static func reduce(value: inout ListFooterPreference?, nextValue: () -> ListFooterPreference?) {
            value = value ?? nextValue()
        }
    }
}

/// MessageListView so the high-frequency SyncActivity progress ticks (~100 per
/// big pull) re-render only this small view — the list body never reads them.
/// Internal (not private): RootView.stackedDetail re-hosts it at the window
/// bottom in the bottom reading-pane layout (see ListFooterPreference).
struct SyncFooter: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var syncEngine: SyncEngine
    @EnvironmentObject var syncActivity: SyncActivity
    let messageCount: Int
    let isCapped: Bool
    /// "Load all" was clicked and the uncapped reload hasn't committed yet — the
    /// pill's spot shows a spinner so the click visibly does something.
    let isLoadingAll: Bool
    @Binding var loadAll: Bool

    /// Only surface a numeric sync progress bar/count for a substantial pull. Routine
    /// background syncs — a spam/trash message or two arriving, a flag change — are just
    /// a quiet spinner, not a "Synced 1/1" flash the user doesn't care about.
    private static let syncProgressThreshold = 25

    /// The same idea for bulk Fallen restores (BACKUPS.md §2.4): a
    /// right-clicked three-message restore is over before the eye reaches the
    /// footer, so only a substantial job — the DR case this UI exists for —
    /// takes over the row.
    private static let restoreProgressThreshold = 25

    /// What the footer's status slot leads with. The slot holds exactly ONE
    /// thing: before 0.0.79 a background pass rendered *beside* the sync line,
    /// so an idle mailbox showed "Last synced 2 minutes ago" and a second
    /// spinner reading "Screening senders…" side by side — two status items
    /// competing in a caption-sized row.
    ///
    /// Precedence: a bulk restore is the longest, user-initiated job and always
    /// wins. An active sync outranks a background pass — the pass is the
    /// quieter, longer-running one and reads fine as "later". Otherwise a
    /// background pass REPLACES the sync line rather than crowding in beside it.
    /// Pure, so FooterStatusLeadTests can pin it.
    enum StatusLead: Equatable { case restore, loadingAll, backgroundWork, sync }

    nonisolated static func statusLead(restoring: Bool, loadingAll: Bool,
                                       syncing: Bool, backgroundWork: Bool) -> StatusLead {
        if restoring { return .restore }
        // User-initiated and immediate: they just clicked "Load all" and need
        // to see the click land.
        if loadingAll { return .loadingAll }
        if backgroundWork && !syncing { return .backgroundWork }
        return .sync
    }

    /// The footer's one spinner: a mini ProgressView and a line of text. Every
    /// transient state reuses it and only the words change.
    private func spinnerLine(_ text: String) -> some View {
        HStack(spacing: 5) {
            ProgressView().controlSize(.mini)
            Text(text)
        }
        .foregroundStyle(.secondary)
    }

    /// A bulk restore big enough to show, if one is running.
    private var activeRestore: SyncActivity.Restore? {
        guard let r = syncActivity.restore, r.total >= Self.restoreProgressThreshold else { return nil }
        return r
    }

    var body: some View {
        VStack(spacing: 5) {
            // A bulk restore owns the bar slot while it runs: it's the longer,
            // user-initiated job, and it's the one you'd quit the app over.
            if let r = activeRestore {
                ProgressView(value: Double(min(r.done, r.total)), total: Double(max(r.total, 1)))
                    .progressViewStyle(.linear)
            } else if syncEngine.status == .syncing, let p = syncActivity.progress, p.total >= Self.syncProgressThreshold {
                ProgressView(value: Double(min(p.done, p.total)), total: Double(p.total))
                    .progressViewStyle(.linear)
            }
            HStack(spacing: 8) {
                switch Self.statusLead(restoring: activeRestore != nil,
                                       loadingAll: isLoadingAll,
                                       syncing: syncEngine.status == .syncing,
                                       backgroundWork: syncActivity.backgroundWork != nil) {
                case .restore:
                    if let r = activeRestore { restoreStatusLine(r) }
                case .loadingAll:
                    spinnerLine("Loading all messages…")
                case .backgroundWork:
                    if let work = syncActivity.backgroundWork { spinnerLine(work) }
                case .sync:
                    syncStatusLine
                }
                Spacer(minLength: 8)
                // Hide the count while syncing or restoring — that line owns this
                // row then, and a partially-indexed count is misleading noise.
                if messageCount > 0, syncEngine.status != .syncing, activeRestore == nil {
                    Text("\(messageCount.formatted()) messages").monospacedDigit()
                }
                // Lift the newest-N cap for this view so the whole timeline is in context
                // (e.g. after clearing a search). Right-justified pill, only when capped.
                if isCapped, syncEngine.status != .syncing {
                    TextPillButton(title: "Load all", tint: Theme.accent, filled: true) { loadAll = true }
                }
            }
            .font(.caption2).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        // Taller by the sidebar's floating bottom inset so the top divider meets
        // the sidebar's Settings row (see Theme.sidebarBottomInset).
        .frame(height: Theme.bottomBarHeight + Theme.sidebarBottomInset)
    }

    /// "Restoring 12,340 of 100,000 · Stop" — a bulk Fallen restore in
    /// flight. Stop just ends the run; the work queue is durable, so stopping
    /// and quitting are the same thing and either resumes on next launch.
    @ViewBuilder private func restoreStatusLine(_ r: SyncActivity.Restore) -> some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.mini)
            Text("Restoring \(r.done.formatted()) of \(r.total.formatted())").monospacedDigit()
            TextPillButton(title: "Stop", tint: Theme.accent) { state.stopFallenRestore() }
        }
    }

    @ViewBuilder private var syncStatusLine: some View {
        switch syncEngine.status {
        case .syncing:
            // Numeric count only for substantial pulls; routine background syncs stay a
            // quiet spinner (no "Synced 1/1" for a stray spam/trash message).
            if let p = syncActivity.progress, p.total >= Self.syncProgressThreshold {
                Text("Synced \(p.done.formatted())/\(p.total.formatted())")
            } else {
                HStack(spacing: 6) { ProgressView().controlSize(.mini); Text("Syncing…") }
            }
        case .failed(let message):
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text("Sync failed: \(message)").lineLimit(1)
                TextPillButton(title: "Retry", tint: Theme.accent) { state.refreshMail() }
            }
            // The single caption line truncates real errors — the tooltip carries
            // the whole message.
            .help("Sync failed: \(message)")
        case .idle:
            if let last = syncEngine.lastSyncDate {
                // Re-render each minute so the relative time stays current.
                TimelineView(.periodic(from: .now, by: 60)) { _ in
                    HStack(spacing: 5) {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green.opacity(0.7))
                        Text(Self.syncedLabel(last))
                    }
                }
            }
        }
    }

    /// "Synchronized just now" right after a sync, then "Last synced 2 minutes ago".
    private static func syncedLabel(_ date: Date) -> String {
        let elapsed = Date().timeIntervalSince(date)
        guard elapsed >= 12 else { return "Synchronized just now" }
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .full
        return "Last synced " + f.localizedString(for: date, relativeTo: Date())
    }
}

/// The "Downloading messages…" line under the initial-sync empty state — its own
/// view so per-message progress ticks re-render just this Text, not the list body.
private struct SyncingEmptyDescription: View {
    @EnvironmentObject var syncActivity: SyncActivity
    var body: some View {
        if let p = syncActivity.progress, p.total > 0 {
            Text("Downloading messages… \(p.done.formatted()) of \(p.total.formatted()). They'll appear here as they're indexed.")
        } else {
            Text("Downloading messages. They'll appear here as they're indexed.")
        }
    }
}

/// A redacted placeholder shaped like a ThreadRow, shown while results load.
struct SkeletonRow: View {
    @State private var pulse = false
    var body: some View {
        HStack(spacing: 10) {
            Circle().fill(Color.secondary.opacity(0.12)).frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 6) {
                RoundedRectangle(cornerRadius: Theme.controlRadius).fill(Color.secondary.opacity(0.14)).frame(width: 150, height: 11)
                RoundedRectangle(cornerRadius: Theme.controlRadius).fill(Color.secondary.opacity(0.10)).frame(maxWidth: 240, minHeight: 10, maxHeight: 10)
            }
            Spacer()
        }
        .padding(.vertical, 9).padding(.horizontal, 6)
        .opacity(pulse ? 0.55 : 1)
        .animation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true), value: pulse)
        .onAppear { pulse = true }
    }
}

/// Refresh the verdict/summary badge map when thread expansion or the loaded
/// previews change — extracted so MessageListView's body chain stays inside
/// the type-checker's budget. (The Discard Draft confirmation is the shared
/// `UI/DraftDiscardConfirm` modifier, applied the same way for the same reason.)
/// Appearance ▸ preview-line prefs → refresh badges (kept out of the main
/// modifier chain: two more .onChange there sent the type-checker into the weeds).
private struct PreviewPrefRefresh: ViewModifier {
    let pref: String
    let chars: Int
    let badges: Bool
    let onPref: () -> Void
    let onChars: () -> Void
    func body(content: Content) -> some View {
        content
            .onChange(of: pref) { onPref() }
            .onChange(of: chars) { onChars() }
            .onChange(of: badges) { onPref() }   // show/hide badge pills → re-badge visible rows
    }
}

private struct ChildBadgeRefresh: ViewModifier {
    let expanded: Set<String>
    let previews: [String: [ParsedMessage]]
    let refresh: () -> Void
    func body(content: Content) -> some View {
        content
            .onChange(of: expanded) { refresh() }
            .onChange(of: previews) { refresh() }
    }
}

/// Reminder bell-overlay wiring (store change + first appearance) — extracted
/// for the same type-checker-budget reason as `ChildBadgeRefresh`. The Task
/// defers past objectWillChange so the closure reads the post-change items.
private struct ReminderOverlayWiring: ViewModifier {
    let store: ReminderStore
    let apply: (Set<String>, [String: Date]) -> Void
    func body(content: Content) -> some View {
        content
            .onReceive(store.objectWillChange) { Task { @MainActor in
                apply(store.reminderMessageIDs, store.recentWakes)
            } }
            .onAppear { apply(store.reminderMessageIDs, store.recentWakes) }
    }
}

/// Reports the message-list column's width (via a background GeometryReader, so
/// it never participates in the layout) — extracted as a ViewModifier for the
/// same type-checker-budget reason as `ChildBadgeRefresh`.
private struct ColumnWidthReader: ViewModifier {
    let onWidth: (CGFloat) -> Void
    func body(content: Content) -> some View {
        content.background(GeometryReader { geo in
            Color.clear
                .onAppear { onWidth(geo.size.width) }
                .onChange(of: geo.size.width) { _, width in onWidth(width) }
        })
    }
}

/// One message inside an expanded thread, rendered like a top-level row (sender,
/// date, unread dot, preview) but indented behind a thread arrow — so it reads as a
/// full email, not a sparse one-liner. Tapping jumps the reader's conversation to
/// that message. The subject shows ONLY when it differs materially from the
/// thread's (2026-10-02 — the parent row already states it; `ThreadSubject`).
/// Selection is drawn by the row view (`ListSelectionLevel`), not here.
struct ThreadChildRow: View {
    let message: ParsedMessage
    var focused: Bool = false
    /// The message's subject says something the thread's doesn't.
    var showsSubject: Bool = false
    /// This sub-message's own assistant verdict/summary (keyed by its id in the
    /// shared badge map — top-level rows key by thread top).
    var badge: AssistantBadge? = nil
    let onOpen: () -> Void

    @State private var hovering = false
    /// Text Size setting — same scaling as the parent ThreadRow.
    @AppStorage(TextSize.storageKey) private var textSizeRaw = TextSize.standard.rawValue
    private var textSize: TextSize { TextSize.from(textSizeRaw) }
    /// Bottom reading-pane layout — single-line child rows, mirroring ThreadRow.
    @AppStorage(ReadingPaneLayout.storageKey) private var readingPaneRaw = ReadingPaneLayout.right.rawValue
    private var compact: Bool { ReadingPaneLayout.from(readingPaneRaw) == .bottom }
    @AppStorage(CompactListColumns.senderKey) private var compactSenderStored = 0.0
    @AppStorage(CompactListColumns.dateKey) private var compactDateStored = 0.0
    /// Mirrors the parent row's sender emphasis in dark mode (see senderColor)
    /// AND its read/unread step-back (`ListRowUnreadStyle`, 0.0.76).
    @Environment(\.colorScheme) private var colorScheme
    /// Read/unread policy for THIS message (not the thread): an expanded
    /// thread bolds only its unread messages. `message` already carries the
    /// optimistic read overlay (`MessageListView.syncPreviewReadState`).
    private var unreadStyle: ListRowUnreadStyle { .policy(isUnread: message.isUnread) }
    private var senderColor: Color {
        let base: Color = colorScheme == .dark ? .white : .primary
        return base.opacity(unreadStyle.textOpacity)
    }

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 10) {
                // Indent + thread arrow marks this as a sub-message; the dot mirrors a
                // top-level row's unread indicator.
                Image(systemName: "arrow.turn.down.right")
                    .font(.callout)
                    .foregroundStyle(focused ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary))
                    .frame(width: 14)
                    .padding(.leading, 14)
                Circle()
                    .fill(unreadStyle.showsDot ? Theme.accent : .clear)
                    .frame(width: Theme.listRowDotWidth, height: Theme.listRowDotWidth)

                if compact {
                    // Bottom layout: one columns-style line, mirroring the
                    // parent row (the NSTableView height is uniform, so child
                    // rows must fit the same 30pt).
                    HStack(spacing: 6) {
                        Text(message.from.display)
                            .font(Theme.listSender(textSize, unread: message.isUnread))
                            .foregroundStyle(senderColor)
                            .lineLimit(1)
                            // −45: the arrow+dot indent, so child subjects align
                            // under the parent column (floor keeps it usable at
                            // the narrowest dragged width).
                            .frame(width: max(60, CompactListColumns.sender(compactSenderStored,
                                                                            textSize: textSize) - 45),
                                   alignment: .leading)
                        if message.isFlagged {
                            Image(systemName: "star.fill").font(.caption2).foregroundStyle(Theme.flag)
                        }
                        (
                            Text(showsSubject ? message.subject : "")
                                .font(Theme.listDetail(textSize))
                                .fontWeight(unreadStyle.subjectWeight)
                            + Text(compactPreviewTail)
                                .font(Theme.listSummary(textSize))
                        )
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        Spacer(minLength: 6)
                        if !message.attachments.isEmpty {
                            Image(systemName: "paperclip").font(.caption2).foregroundStyle(.secondary)
                        }
                        Text(message.date, format: .dateTime.month().day().hour().minute())
                            .font(Theme.listCaption(textSize)).foregroundStyle(.secondary)
                            .lineLimit(1)
                            .frame(width: CompactListColumns.date(compactDateStored, textSize: textSize),
                                   alignment: .trailing)
                    }
                } else {
                    VStack(alignment: .leading, spacing: 3) {
                        // Sender · (star, paperclip) · date. The markers moved up
                        // from the subject line, which now usually doesn't render.
                        HStack(spacing: 6) {
                            Text(message.from.display)
                                .font(Theme.listSender(textSize, unread: message.isUnread))
                                .foregroundStyle(senderColor)
                                .lineLimit(1)
                            if message.isFlagged {
                                Image(systemName: "star.fill").font(.caption2).foregroundStyle(Theme.flag)
                            }
                            if !message.attachments.isEmpty {
                                Image(systemName: "paperclip").font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 6)
                            Text(message.date, format: .dateTime.month().day().hour().minute())
                                .font(Theme.listCaption(textSize)).foregroundStyle(.secondary)
                        }
                        if showsSubject {
                            Text(message.subject)
                                .font(Theme.listDetail(textSize))
                                .fontWeight(unreadStyle.subjectWeight)
                                .foregroundStyle(.secondary).lineLimit(1)
                        }
                        // The sub-message's own preview line — reserves two lines
                        // like the parent row so expanded threads keep the same even
                        // rhythm regardless of how long each message's summary is.
                        Text(badge?.summary ?? "")
                            .font(Theme.listSummary(textSize))
                            .foregroundStyle(.secondary)
                            .lineLimit(2, reservesSpace: true)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            // Trailing inset MATCHES the parent row's, so an expanded thread's
            // dates and summaries line up on the right edge instead of the child
            // rows running further out. Vertical matches too (compact: same 2pt
            // token as the parent — the 30pt row can't afford card padding).
            .padding(.vertical, compact ? 2 : Theme.listRowVerticalPadding)
            .padding(.trailing, Theme.listRowTrailingInset)
            // Fill the CELL height (rows are taller when summaries are on) so the
            // hover background and hit target span the full row, per the list-row
            // standard — content-hugging chrome read as a floating chip.
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            // Hover only — the focused (active) and same-conversation states are
            // the row view's (BrandSelectionRowView / ListSelectionLevel), so the
            // two selection levels share one drawing path with the parent row.
            .background(
                RoundedRectangle(cornerRadius: Theme.controlRadius)
                    .fill(hovering ? Color.secondary.opacity(0.10) : .clear)
            )
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }

    /// Bottom-layout tail after the (optional) subject: the preview, joined by
    /// an em dash only when a subject precedes it.
    private var compactPreviewTail: String {
        let preview = badge?.summary ?? ""
        guard !preview.isEmpty else { return "" }
        return showsSubject ? "  \u{2014}  " + preview : preview
    }
}

/// The compact expanded-thread window's closing row: "Show all N messages"
/// (2026-10-02, `ExpandedThreadWindow`). A `HoverRow` — full-row hit target,
/// hover fill, pointing hand — with link-tinted text, indented to the child
/// rows' content column. The click itself is routed by the table
/// (`PMTableView.selectFromClick` → `onShowAll`), like a child row's; `onTap`
/// is the same action so the component's cursor contract engages.
struct ThreadShowAllRow: View {
    let total: Int
    let onTap: () -> Void

    var body: some View {
        HoverRow(onTap: onTap) {
            Text(ExpandedThreadWindow.showAllLabel(total: total))
                .font(.callout)
                .foregroundStyle(Theme.accent)
                // Fill the fixed-height cell so the hover fill spans the row,
                // not a chip floating in it (the list-row standard).
                .frame(maxHeight: .infinity)
                // Arrow column (14 + 14) + dot + the child rows' 10pt spacing,
                // less HoverRow's own 10pt inset — lands under the senders.
                .padding(.leading, 14 + 14 + Theme.listRowDotWidth + 10 + 10 - 10)
        }
        .padding(.trailing, Theme.listRowTrailingInset)
        .help("List every message in this conversation")
    }
}

/// One rendered row: a thread, or a sub-message inside an expanded thread.
private enum ThreadRowItem: Identifiable {
    case thread(ThreadSummary)
    /// `threadSubject` — the parent row's subject, so the child can drop a
    /// subject that only restates it (ThreadSubject.differsMaterially).
    case child(ParsedMessage, parentTop: String, threadSubject: String)
    /// The compact window's closing "Show all N messages" row.
    case showAll(threadID: String, parentTop: String, total: Int)
    var id: String {
        switch self {
        case .thread(let t):            return "t:" + t.id
        case .child(let m, _, _):       return "c:" + m.id
        case .showAll(let tid, _, _):   return "s:" + tid
        }
    }
    var isThread: Bool { if case .thread = self { return true }; return false }
}

/// The selectable thread list, backed by AppKit's `NSTableView`. SwiftUI's `List`
/// can't disable its automatic diffing, and `LazyVStack` never frees off-screen rows
/// — both melt down at tens of thousands of rows. `NSTableView` reuses a tiny pool of
/// row views (only the ~visible rows ever exist), uses a constant row height (no
/// measurement), and scrolls natively, so the full 56k mailbox is instant. Row CONTENT
/// is still our SwiftUI `ThreadRow`, hosted in each reused cell, so the look is identical.
/// (See kean.blog/post/not-list — same diagnosis and fix.)
private struct ThreadTableView: NSViewRepresentable {
    let threads: [ThreadSummary]
    let verdicts: [String: AssistantBadge]
    let read: Set<String>                  // optimistically-read thread ids → dot cleared per-row, no full reload
    let reminders: Set<String>             // topMessageIDs with a pending reminder → bell per-row (read-set pattern)
    let flags: [String: Bool]              // optimistic flag overlay (message-id keyed) → star per-row before the tag write lands
    let pops: PopLedger                    // flag/remind gesture pops — the row's icon consumes exactly once
    /// threadID → label leaf names (0.0.74). Resolved ONCE per reload by the
    /// list, not per row: the index is a dictionary lookup, but reading an
    /// ObservableObject inside every hosted cell would defeat the row's
    /// Equatable gate.
    let foldersByThread: [String: [String]]
    let version: Int                       // rebuild the flat model only when this changes
    let badgeVersion: Int                  // verdict badges changed → reload visible rows only, no rebuild
    let rowHeight: CGFloat
    let expanded: Set<String>
    let previews: [String: [ParsedMessage]]
    let showAllThreads: Set<String>        // threadIDs widened past the compact window
    let focusedID: String?
    @Binding var selection: Set<String>    // selected THREAD ids
    let scrollTargetID: String?
    let onToggleExpand: (ThreadSummary) -> Void
    let onSelectChild: (_ threadTop: String, _ messageID: String) -> Void
    let onShowAll: (_ threadID: String) -> Void   // "Show all N messages" row
    let onClearFocus: () -> Void           // clicking a thread row returns to its conversation
    let menu: (ThreadSummary) -> AnyView
    let childMenu: (ParsedMessage) -> AnyView   // expanded sub-row right-click (message-scoped)
    let onMove: (Int) -> Void              // j / k
    let onChar: (Character) -> Bool        // e/#/s/u/r/a/f/! → was it handled?
    let onDelete: () -> Void
    let onSelectAll: () -> Void
    let composeOpen: () -> Bool            // gate for the window-level key fallback

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let table = PMTableView()
        table.coord = context.coordinator
        table.headerView = nil
        table.backgroundColor = .clear
        table.style = .plain
        table.usesAutomaticRowHeights = false
        table.rowHeight = rowHeight
        context.coordinator.appliedRowHeight = rowHeight
        table.intercellSpacing = .zero
        table.selectionHighlightStyle = .regular
        table.allowsMultipleSelection = true
        table.allowsEmptySelection = true
        table.allowsColumnReordering = false
        table.allowsColumnResizing = false
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("main"))
        col.resizingMask = .autoresizingMask
        table.addTableColumn(col)
        table.dataSource = context.coordinator
        table.delegate = context.coordinator

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        context.coordinator.table = table
        context.coordinator.rebuild()
        // Take key focus once so arrow keys work without a click first (but never on
        // later updates — that would steal focus from the search field).
        DispatchQueue.main.async { [weak table] in
            guard let table, table.window?.firstResponder is NSText == false else { return }
            table.window?.makeFirstResponder(table)
        }
        // Persist the column width as the user drags the divider (after initial layout
        // settles, so a transient launch width never clobbers the saved value).
        let coordinator = context.coordinator
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak scroll] in
            if let scroll { coordinator.observeColumnWidth(scroll) }
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let c = context.coordinator
        c.parent = self
        // Row height only changes when the summaries toggle flips — reload all rows then.
        // Compare against our OWN last-applied value (not `t.rowHeight`, whose getter can
        // drift), so this can't fire a scroll-resetting reloadData on every click.
        if let t = c.table, c.appliedRowHeight != rowHeight {
            c.appliedRowHeight = rowHeight
            t.rowHeight = rowHeight
            t.reloadData()
        }
        // Adopt the new optimistic-read set, noting which rows' dot flipped so we can reload
        // just those. (A full rebuild below already renders the adopted set.)
        let flippedRead = c.read == read ? [] : c.read.symmetricDifference(read)
        c.read = read
        // Same single-row treatment for reminder bells (set/cancelled → one row).
        let flippedReminders = c.reminders == reminders ? [] : c.reminders.symmetricDifference(reminders)
        c.reminders = reminders
        // Optimistic flag stars: overlay is message-id keyed; map flips to the
        // thread rows whose star they drive. A tag write stuck behind heavy
        // background churn (the v4 re-screen's 50s queue, field find
        // 2026-08-04) no longer delays the star the user just clicked.
        var flippedFlagThreads: Set<String> = []
        if c.flags != flags {
            let changed = Set(c.flags.keys).symmetricDifference(flags.keys)
                .union(flags.keys.filter { c.flags[$0] != flags[$0] })
            flippedFlagThreads = Set(threads.filter { changed.contains($0.topMessageID) }.map(\.id))
            c.flags = flags
        }
        let badgeChanged = c.badgeVersion != badgeVersion
        c.badgeVersion = badgeVersion
        // Sub-message focus: the focused child row draws its own accent fill, but
        // a focus change hits none of the other reload triggers — re-render the
        // rows whose focus flipped or the selection highlight never shows.
        let focusFlipped: Set<String> = c.focusedID == focusedID
            ? [] : Set([c.focusedID, focusedID].compactMap { $0 })
        c.focusedID = focusedID
        // Rebuild on data/expansion changes AND when an expanded thread's previews finish
        // loading (async) — otherwise the just-expanded children never appear until some
        // later change forces a rebuild (the "click the caret 3 times" bug).
        if c.version != version || c.expanded != expanded || c.previews != previews
            || c.showAllThreads != showAllThreads {
            DebugLog.log("list: FULL rebuild — version \(c.version != version) expanded \(c.expanded != expanded) previews \(c.previews != previews)")
            c.version = version
            c.expanded = expanded
            c.previews = previews
            c.showAllThreads = showAllThreads
            c.rebuild()                               // full reload renders the new badges + read too
        } else if badgeChanged {
            c.reloadVisibleRows()                     // verdicts landed → refresh visible badges (and any visible read flip)
        } else if !flippedRead.isEmpty || !focusFlipped.isEmpty || !flippedReminders.isEmpty
                    || !flippedFlagThreads.isEmpty {
            c.reloadRows(forThreadIDs: flippedRead)   // opened-message dot → one row, not the whole list
            c.reloadRows(forMessageIDs: focusFlipped) // child focus highlight on/off
            c.reloadRows(forThreadIDs: flippedReminders)   // bell appeared/disappeared
            c.reloadRows(forThreadIDs: flippedFlagThreads) // star appeared/disappeared (optimistic)
        }
        c.applySelection(selection)
        // Two selection levels (ListSelectionLevel): a focus change moves the
        // "active" row between a parent and its child without touching the
        // table selection — re-decorate the visible row views.
        if !focusFlipped.isEmpty { c.refreshSelectionDecorations() }
        if let target = scrollTargetID {
            if target != c.lastScrollTarget { c.lastScrollTarget = target; c.scrollTo(id: target) }
        } else {
            c.lastScrollTarget = nil   // cleared → a later set to the same id scrolls again
        }
    }

    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var parent: ThreadTableView
        weak var table: NSTableView?
        var items: [ThreadRowItem] = []
        private var indexByID: [String: Int] = [:]
        var version = Int.min
        var badgeVersion = Int.min          // verdict badges; bumps reload visible rows only
        var focusedID: String?              // last-applied sub-message focus (flips reload its rows)
        var expanded: Set<String> = []
        var previews: [String: [ParsedMessage]] = [:]
        var showAllThreads: Set<String> = []
        var read: Set<String> = []          // optimistic-read overlay; flips reload single rows
        var reminders: Set<String> = []     // pending-reminder overlay; flips reload single rows
        var flags: [String: Bool] = [:]     // optimistic flag overlay; flips reload single rows
        var appliedRowHeight: CGFloat = -1  // last rowHeight we applied (compare vs this, NOT the
                                            // NSTableView getter, which can drift and re-fire reloadData every click)
        var lastScrollTarget: String?
        private var applyingSelection = false
        // True between a user's click/arrow changing the table selection and the deferred
        // write of that selection into `parent.selection`. While set, `applySelection`
        // must NOT push the (now-stale) `parent.selection` back onto the table — otherwise
        // a concurrent `updateNSView` (a sync tick, an assistant verdict) reverts the click
        // before the deferred write lands. THIS was "clicking the second message doesn't select it".
        private var pendingUserSelection = false
        private var widthObserver: NSObjectProtocol?
        private weak var contentPane: NSView?

        init(_ parent: ThreadTableView) { self.parent = parent }
        deinit { if let widthObserver { NotificationCenter.default.removeObserver(widthObserver) } }

        /// Watch the enclosing split-view column and persist its width as the user drags,
        /// so it survives relaunch (SwiftUI keeps re-applying the column's `ideal`, so we
        /// feed that `ideal` from this saved value — see VireoApp `pmContentColWidth`).
        func observeColumnWidth(_ scroll: NSView) {
            guard widthObserver == nil else { return }
            var node: NSView? = scroll
            while let cur = node {
                if let split = cur.superview as? NSSplitView {
                    contentPane = cur   // the column = the split's child our list lives in
                    widthObserver = NotificationCenter.default.addObserver(
                        forName: NSSplitView.didResizeSubviewsNotification, object: split, queue: .main
                    ) { [weak self] _ in self?.persistColumnWidth() }
                    return
                }
                node = cur.superview
            }
        }
        private func persistColumnWidth() {
            // Right layout only: in the bottom layout the list fills the detail
            // column, and the enclosing split this observer found is the
            // sidebar's — persisting THAT pane's width would pin the stored
            // list width at its 560 clamp for the next side-by-side session.
            guard ReadingPaneLayout.current == .right else { return }
            // Same gate as SplitColumnWidthPersister: the sidebar auto-collapse
            // animation hands the list transient widths that must not persist.
            guard !SplitWidthPersistenceGate.isSuppressed else { return }
            guard let w = contentPane?.frame.width, w > 100 else { return }
            // Clamp before persisting: during a transient layout overflow the pane can
            // briefly measure far wider than the column's real max, and saving THAT would
            // make the stored `ideal` exceed the window next launch (pushing the sidebar
            // off-canvas). Keep it within the column's [min, max] bounds.
            let clamped = min(max(Double(w), 240), 560)
            let prev = AppDefaults.store.double(forKey: "pmContentColWidth")
            if abs(prev - clamped) > 6 { AppDefaults.store.set(clamped, forKey: "pmContentColWidth") }
        }

        /// Flatten threads (+ expanded children) into the row model. O(threads), run
        /// only when the data or expansion changes — never on selection or scroll.
        func rebuild() {
            let t0 = Date()
            defer {   // latency triage: a slow full rebuild is a main-thread stall
                let ms = Int(Date().timeIntervalSince(t0) * 1000)
                if ms > 50 { DebugLog.info("list: rebuild \(items.count) row(s) took \(ms)ms") }
            }
            var out: [ThreadRowItem] = []
            out.reserveCapacity(parent.threads.count)
            for t in parent.threads {
                out.append(.thread(t))
                if parent.expanded.contains(t.threadID) {
                    // Compact window: newest few + "Show all N" (ExpandedThreadWindow).
                    let window = ExpandedThreadWindow.window(parent.previews[t.threadID] ?? [],
                                                             showingAll: parent.showAllThreads.contains(t.threadID))
                    for m in window.children {
                        out.append(.child(m, parentTop: t.topMessageID, threadSubject: t.subject))
                    }
                    if let total = window.showAllTotal {
                        out.append(.showAll(threadID: t.threadID, parentTop: t.topMessageID, total: total))
                    }
                }
            }
            items = out
            indexByID = [:]
            indexByID.reserveCapacity(out.count)
            for (i, item) in out.enumerated() { indexByID[item.id] = i }
            // Pin the scroll position across the full reload — reloadData can
            // shift the visible rect while re-hosted cells settle (the "view
            // jumps up, then back" flicker). Clamp in case the content shrank.
            let scroll = table?.enclosingScrollView
            let saved = scroll?.documentVisibleRect.origin
            table?.reloadData()
            if let scroll, let saved, saved.y > 0, let doc = scroll.documentView {
                let maxY = max(0, doc.frame.height - scroll.contentView.bounds.height)
                scroll.contentView.scroll(to: NSPoint(x: saved.x, y: min(saved.y, maxY)))
                scroll.reflectScrolledClipView(scroll.contentView)
            }
            applySelection(parent.selection)
            refreshSelectionDecorations()
        }

        func applySelection(_ ids: Set<String>) {
            // Don't fight an in-flight user selection (see pendingUserSelection): the table
            // already shows what the user picked; forcing the stale binding value back would
            // revert it.
            guard let table, !pendingUserSelection else { return }
            var rows = IndexSet()
            for id in ids { if let i = indexByID["t:" + id] { rows.insert(i) } }
            guard rows != table.selectedRowIndexes else { return }
            applyingSelection = true
            table.selectRowIndexes(rows, byExtendingSelection: false)
            applyingSelection = false
            refreshSelectionDecorations()
        }

        // MARK: Selection levels (ListSelectionLevel)

        /// The level one row draws at, from the table's LIVE selection (not the
        /// deferred binding — a click must re-decorate before it commits).
        func selectionLevel(forRow row: Int) -> ListSelectionLevel {
            guard let table, items.indices.contains(row) else { return .none }
            func threadSelected(_ top: String) -> Bool {
                indexByID["t:" + top].map(table.selectedRowIndexes.contains) ?? false
            }
            switch items[row] {
            case .thread(let t):
                return .threadRow(isSelected: table.selectedRowIndexes.contains(row),
                                  activeChildShown: activeChildShown(inThread: t.topMessageID))
            case .child(let m, let top, _):
                return .childRow(isFocused: m.id == parent.focusedID, threadSelected: threadSelected(top))
            case .showAll(_, let top, _):
                return .showAllRow(threadSelected: threadSelected(top))
            }
        }

        /// Whether the focused message is one of THIS thread's visible child rows.
        private func activeChildShown(inThread top: String) -> Bool {
            guard let fid = parent.focusedID, let i = indexByID["c:" + fid],
                  case .child(_, let childTop, _) = items[i] else { return false }
            return childTop == top
        }

        /// Push the current level onto every on-screen row view (off-screen
        /// rows get theirs in `didAdd` as they scroll in). O(visible).
        func refreshSelectionDecorations() {
            guard let table else { return }
            let r = table.rows(in: table.visibleRect)
            guard r.length > 0 else { return }
            for row in r.location..<(r.location + r.length) {
                (table.rowView(atRow: row, makeIfNecessary: false) as? BrandSelectionRowView)?
                    .level = selectionLevel(forRow: row)
            }
        }

        func tableView(_ tableView: NSTableView, didAdd rowView: NSTableRowView, forRow row: Int) {
            (rowView as? BrandSelectionRowView)?.level = selectionLevel(forRow: row)
        }

        /// Reload only the rows for these thread ids (e.g. an optimistic-read dot flip on
        /// open) — O(changed), not a whole-table reload. Index lookup is O(1) via indexByID.
        func reloadRows(forThreadIDs ids: Set<String>) {
            guard let table else { return }
            var rows = IndexSet()
            for id in ids { if let i = indexByID["t:" + id] { rows.insert(i) } }
            guard !rows.isEmpty else { return }
            table.reloadData(forRowIndexes: rows, columnIndexes: IndexSet(integer: 0))
        }

        /// Reload the row(s) showing these MESSAGE ids — child rows and, when the
        /// id is a thread top, the parent row too (focus can sit on either).
        func reloadRows(forMessageIDs ids: Set<String>) {
            guard let table, !ids.isEmpty else { return }
            var rows = IndexSet()
            for id in ids {
                if let i = indexByID["c:" + id] { rows.insert(i) }
                if let i = indexByID["t:" + id] { rows.insert(i) }
            }
            guard !rows.isEmpty else { return }
            table.reloadData(forRowIndexes: rows, columnIndexes: IndexSet(integer: 0))
        }

        /// Reload only the on-screen rows — used when verdict badges change. O(visible),
        /// so the assistant classifying 87k threads doesn't churn the whole table.
        func reloadVisibleRows() {
            guard let table else { return }
            let r = table.rows(in: table.visibleRect)
            guard r.length > 0 else { return }
            table.reloadData(forRowIndexes: IndexSet(integersIn: r.location..<(r.location + r.length)),
                             columnIndexes: IndexSet(integer: 0))
        }

        func scrollTo(id: String) {
            guard let table, let i = indexByID["t:" + id] ?? indexByID["c:" + id] else { return }
            table.scrollRowToVisible(i)
        }

        func item(at row: Int) -> ThreadRowItem? { items.indices.contains(row) ? items[row] : nil }

        // MARK: NSTableViewDataSource / Delegate
        func numberOfRows(in tableView: NSTableView) -> Int { items.count }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            let id = NSUserInterfaceItemIdentifier("pmcell")
            let cell = (tableView.makeView(withIdentifier: id, owner: self) as? HostingCell) ?? HostingCell(id: id)
            cell.configure(item: items[row], coordinator: self)
            return cell
        }

        /// Custom row view so the native selection highlight is the brand accent, not the
        /// user's macOS system accent (NSTableView's `.regular` style paints with the
        /// system color otherwise — which read as a different pink than the sidebar).
        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            let id = NSUserInterfaceItemIdentifier("pmrow")
            if let v = tableView.makeView(withIdentifier: id, owner: self) as? BrandSelectionRowView { return v }
            let v = BrandSelectionRowView()
            v.identifier = id
            return v
        }

        // Children aren't "selected" — clicking one focuses the sub-message instead
        // (handled in PMTableView.mouseDown); arrow nav then skips them.
        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
            items[row].isThread
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !applyingSelection, table != nil else { return }
            // Mark a user selection in flight so applySelection won't revert it from a
            // concurrent updateNSView before the deferred write below commits it.
            pendingUserSelection = true
            refreshSelectionDecorations()   // the conversation/active levels follow the click NOW
            // Defer the binding write OUT of this AppKit delegate callback. Writing
            // `parent.selection` mutates an @Published on AppState, and SwiftUI flushes
            // `updateNSView` SYNCHRONOUSLY in response — which calls reloadData/
            // selectRowIndexes, re-entering the table while we're still inside its own
            // selection delegate ("reentrant operation in its NSTableView delegate"
            // warning). That synchronous re-entry also re-fires the reader's
            // `.task(id:)` on every selection change — the reader-reload cycle behind
            // the "insane resources" report. Hopping to the next runloop tick lets this
            // callback return first; the row highlight is already drawn by AppKit, so
            // only the reader-pane load (already async) shifts by an imperceptible tick.
            // Re-read the live selection at flush time so rapid arrow-nav always lands
            // on the final row and stale indices (post-rebuild) are skipped.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.pendingUserSelection = false   // always clear, even if we bail below
                guard let table = self.table, !self.applyingSelection else { return }
                let ids = table.selectedRowIndexes.compactMap { i -> String? in
                    guard self.items.indices.contains(i), case .thread(let t) = self.items[i] else { return nil }
                    return t.id
                }
                let newSelection = Set(ids)
                if self.parent.selection != newSelection { self.parent.selection = newSelection }
            }
        }

        /// The SwiftUI content for one row, told whether it's drawn over an emphasized
        /// (key) selection so it can flip to white text for contrast.
        @ViewBuilder func content(for item: ThreadRowItem, emphasis: RowEmphasis) -> some View {
            switch item {
            case .thread(let t):
                ThreadRow(thread: read.contains(t.id) ? t.markedRead() : t,   // optimistic-read overlay, per row
                          isExpanded: parent.expanded.contains(t.threadID),
                          badge: parent.verdicts[t.id],
                          hasReminder: reminders.contains(t.topMessageID),
                          flagOverride: flags[t.topMessageID],
                          pops: parent.pops,
                          labels: parent.foldersByThread[t.threadID] ?? [],
                          emphasis: emphasis,
                          onToggleExpand: { self.parent.onToggleExpand(t) })
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .contextMenu { self.parent.menu(t) }
            case .child(let m, let top, let threadSubject):
                ThreadChildRow(message: m, focused: m.id == parent.focusedID,
                               showsSubject: ThreadSubject.differsMaterially(m.subject, from: threadSubject),
                               badge: parent.verdicts[m.id]) {
                    self.parent.onSelectChild(top, m.id)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                // Message-scoped menu (same as a conversation block) — rebuilt on
                // right-click like the thread rows (RowHostingView.onContextMenu).
                .contextMenu { self.parent.childMenu(m) }
            case .showAll(let threadID, _, let total):
                ThreadShowAllRow(total: total) { self.parent.onShowAll(threadID) }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }
        }
    }
}

/// A reusable table cell that hosts the SwiftUI row content. When the row's selection
/// emphasis changes, AppKit sets `backgroundStyle`, which we forward to the hosted view
/// so its text contrasts against the native selection fill.
/// Hosting view for message-list rows. A SwiftUI cell in an NSTableView otherwise
/// swallows the FIRST click just to take focus, so the row only selects on the second
/// ("two clicks to enter the list"). We force THIS view to be the hit target and select
/// the row ourselves on mouseDown — one click. Right-clicks aren't intercepted, so they
/// still reach NSHostingView → SwiftUI's `.contextMenu`.
private final class RowHostingView<Content: View>: NSHostingView<Content> {
    /// Rebuild this row's SwiftUI root just before its `.contextMenu` is presented, so the
    /// menu reflects the LIVE selection. The row's tree (and thus its eager context menu) is
    /// only built at `configure` time and deliberately NOT rebuilt on selection changes — so
    /// a menu baked when the row had a single/empty selection would otherwise act on just that
    /// one row even after the user multi-selects. Firing this on right-click re-reads the
    /// current selection right before AppKit reads the menu.
    var onContextMenu: (() -> Void)?
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let sv = superview else { return super.hitTest(point) }
        return bounds.contains(convert(point, from: sv)) ? self : nil
    }
    // A row's SwiftUI tree hovers via THIS view's tracking area, which fires even
    // when the compose panel covers the list — so hover-revealed triage buttons
    // pushed their hand cursor (and hover chrome animated) from UNDER the panel.
    // This nested hosting tree can't see the panel (it lives in the window's root
    // hosting view), so gate hover on the click oracle (`NSView.isPointerTarget`).
    // mouseExited stays ungated: it only clears hover state, and must still fire
    // when the panel slides over a hovered row.
    override func mouseEntered(with event: NSEvent) {
        guard isPointerTarget(at: event.locationInWindow) else { return }
        super.mouseEntered(with: event)
    }
    override func mouseMoved(with event: NSEvent) {
        guard isPointerTarget(at: event.locationInWindow) else { return }
        super.mouseMoved(with: event)
    }
    override func rightMouseDown(with event: NSEvent) {
        onContextMenu?()
        super.rightMouseDown(with: event)
    }
    // Control-click (and any path where AppKit queries the menu directly rather than through
    // rightMouseDown) also lands here; the rebuild is idempotent, so covering both is safe.
    override func menu(for event: NSEvent) -> NSMenu? {
        onContextMenu?()
        return super.menu(for: event)
    }
    override func mouseDown(with event: NSEvent) {
        var v: NSView? = superview
        while let cur = v {
            if let table = cur as? PMTableView {
                // Select the row ourselves (one-click), then — for thread rows — let SwiftUI
                // process the same event so in-row controls (the expand caret, hover triage
                // buttons) fire on this click instead of needing a second one. Child rows are
                // fully handled by selectFromClick, so we don't double-dispatch them.
                let handledChild = table.selectFromClick(on: self, event: event)
                if !handledChild { super.mouseDown(with: event) }
                return
            }
            v = cur.superview
        }
        super.mouseDown(with: event)
    }
}

private final class HostingCell: NSTableCellView {
    private let host = RowHostingView(rootView: AnyView(EmptyView()))
    private let emphasis = RowEmphasis()   // selection tint, updated WITHOUT rebuilding the row
    private var item: ThreadRowItem?
    private weak var coordinator: ThreadTableView.Coordinator?

    init(id: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        identifier = id
        host.translatesAutoresizingMaskIntoConstraints = false
        // Fixed-height, edge-pinned cell: the TABLE dictates row size
        // (usesAutomaticRowHeights = false + the constraints below), so the hosting
        // view must NOT drive its container's layout. With the default sizingOptions,
        // assigning `rootView` inside the table's `viewFor` delegate call requests a
        // re-tile of the table mid-callback — the "reentrant operation in its
        // NSTableView delegate" warning. Opting out stops that re-entry at the source.
        host.sizingOptions = []
        // Rebuild the row (and its eagerly-built context menu) against the live selection the
        // instant before a right-click opens it — see RowHostingView.onContextMenu.
        host.onContextMenu = { [weak self] in self?.refreshForContextMenu() }
        addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: leadingAnchor),
            host.trailingAnchor.constraint(equalTo: trailingAnchor),
            host.topAnchor.constraint(equalTo: topAnchor),
            host.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(item: ThreadRowItem, coordinator: ThreadTableView.Coordinator) {
        self.item = item
        self.coordinator = coordinator
        emphasis.on = (backgroundStyle == .emphasized)
        rebuildRoot()
    }
    private func rebuildRoot() {
        guard let item, let coordinator else { return }
        host.rootView = AnyView(coordinator.content(for: item, emphasis: emphasis))
    }
    /// Regenerate this row's SwiftUI tree so its `.contextMenu` re-reads the current
    /// selection (via `contextTargets`), then flush the update synchronously so the fresh
    /// menu is in place before AppKit presents it on this same right-click.
    func refreshForContextMenu() {
        rebuildRoot()
        host.layoutSubtreeIfNeeded()
    }
    // Selection changes only the row's text tint. Update the observed emphasis instead of
    // rebuilding the hosted SwiftUI tree — rebuilding here (which also rebuilt the eager
    // context menu) is what made selecting/arrowing through the list feel laggy.
    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { if backgroundStyle != oldValue { emphasis.on = (backgroundStyle == .emphasized) } }
    }
}

/// Per-cell selection tint, observed by `ThreadRow`. Toggling `on` re-tints the row's text
/// in place — no SwiftUI tree or context-menu rebuild (see HostingCell.backgroundStyle).
final class RowEmphasis: ObservableObject { @Published var on = false }

/// Draws the selected-row fill as a MUTED accent wash plus a solid accent bar on
/// the leading edge (0.0.76 — a solid accent fill dominated the window and fought
/// with every other pink control; see Theme's selection tokens). Full-width fill
/// (the table is `.plain`, intercellSpacing zero); the wash strengthens when the
/// table IS the key/first-responder view (`isEmphasized`) so a keyboard-focused
/// selection stays visually distinct from a selected-but-unfocused row — the edge
/// bar itself stays constant, it just means "selected".
///
/// Two levels (2026-10-02, `ListSelectionLevel`): the coordinator sets `level`
/// per row. `.active` is the treatment above; `.conversation` — the selected
/// thread's parent row while a child is active, and the children / "Show all"
/// row under a selected thread — is a subtle tint with no bar. Child rows
/// aren't table-selectable, so their level paints in `drawBackground`.
private final class BrandSelectionRowView: NSTableRowView {
    var level: ListSelectionLevel = .none {
        didSet { if level != oldValue { needsDisplay = true } }
    }

    override func drawBackground(in dirtyRect: NSRect) {
        super.drawBackground(in: dirtyRect)
        guard !isSelected else { return }   // drawSelection owns selected rows
        paint(level)
    }

    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none, isSelected else { return }
        // A selected thread row is never plain: if the coordinator hasn't
        // decorated it yet, it is the active row.
        paint(level == .none ? .active : level)
    }

    /// The shared selection drawing (`UI/SelectionLevelPaint.swift`) — the
    /// View panel's active rows paint through the same function.
    private func paint(_ level: ListSelectionLevel) {
        level.paint(in: bounds, emphasized: isEmphasized)
    }
}

/// Pure decision for the message list's window-level key fallback (the monitor in
/// `PMTableView.installFallbackMonitor`): should a keypress that did NOT land on the
/// table still drive triage/navigation? Keys are meant to work Gmail-style anywhere
/// in the main window — the catalog promised "R = Reply" but the reader pane
/// (a WKWebView) held focus after reading and every triage key just beeped
/// (owner report 2026-08-14). Kept pure and internal, mirroring
/// `ReaderView.deleteKeyAction`, so tests can pin the guard set.
enum ListKeyFallback {
    enum Decision: Equatable {
        case pass            // leave the event alone — normal dispatch owns it
        case move(Int)       // j/k → step the list selection
        case triage(Character)   // hand to handleTriageChar (may still decline)
    }

    /// `chars` is `charactersIgnoringModifiers` (shift is deliberately kept: "!" needs
    /// it, and ⇧R should still reply — chars are lowercased here so it does).
    static func decision(chars: String,
                         modifiers: NSEvent.ModifierFlags,
                         tableFocused: Bool,
                         typingActive: Bool,
                         composeOpen: Bool) -> Decision {
        // The focused table's own keyDown handles everything (incl. multi-select
        // semantics and the ⇧-click anchor); typing contexts keep their letters.
        guard !tableFocused, !typingActive, !composeOpen else { return .pass }
        guard modifiers.intersection([.command, .option, .control]).isEmpty else { return .pass }
        guard let raw = chars.first, let ch = raw.lowercased().first else { return .pass }
        switch ch {
        case "j": return .move(1)
        case "k": return .move(-1)
        // The triage set — must stay in lockstep with handleTriageChar's cases.
        case "e", "#", "s", "u", "r", "a", "f", "!": return .triage(ch)
        default: return .pass
        }
    }
}

/// NSTableView subclass: routes keyboard triage + child clicks to the coordinator.
private final class PMTableView: NSTableView {
    weak var coord: ThreadTableView.Coordinator?
    /// The ⇧-click anchor row — where a range selection grows FROM. Set by a plain
    /// or ⌘ click (and by keyboard single-selection); a ⇧-click reads it but leaves
    /// it put, so successive ⇧-clicks all range from the same point (select 1,
    /// ⇧-click 4 → 1–4, ⇧-click 5 → 1–5). `NSTableView.selectedRow` can't stand in
    /// for this — it's just the last-selected index, so it made every ⇧-click range
    /// from the previous ⇧-click instead of the anchor. See ListClickSelection.
    private var selectionAnchor: Int?
    /// Clamp the stored anchor to the live row set — a rebuild can shrink the list
    /// out from under a stale index.
    private var liveAnchor: Int? {
        guard let a = selectionAnchor, a >= 0, a < numberOfRows else { return nil }
        return a
    }
    /// The click `selectFromClick` already resolved. A row's hosting view selects
    /// through us and then hands the SAME event to SwiftUI so in-row controls fire;
    /// when SwiftUI doesn't consume it, NSResponder walks it back down the chain to
    /// our own `mouseDown`, where `super` would run NSTableView's NATIVE selection on
    /// that same click. Applied second, native wins — and for ⌘ it's an exact
    /// inversion (we add the row, AppKit toggles it right back off), which is why
    /// ⌘-click appeared to do nothing at all. For ⇧ it re-ranged from AppKit's own
    /// anchor, which our `selectRowIndexes` had just reset to the clicked row —
    /// the 1–4-then-4–5 behavior. One click, one handler.
    private var handledEventNumber: Int?
    override var acceptsFirstResponder: Bool { true }
    // Act on the very first click even when the table isn't yet first responder
    // (otherwise the first click after launch is swallowed just focusing the table,
    // and the row only selects on the second click).
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Window-level fallback so single-key triage works Gmail-style anywhere in the
    /// main window, not only with this table focused — after reading a message the
    /// reader (a WKWebView) holds first responder and R/E/#/… otherwise just beep.
    /// All policy lives in `ListKeyFallback.decision`; an undecided or declined key
    /// passes through untouched, so search fields, the composer, and the reader's
    /// own Esc/Delete monitors behave exactly as before.
    private var fallbackMonitor: Any?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            removeFallbackMonitor()
        } else {
            installFallbackMonitor()
        }
    }
    deinit { removeFallbackMonitor() }

    private func installFallbackMonitor() {
        guard fallbackMonitor == nil else { return }
        fallbackMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let window = self.window, event.window === window,
                  let coord = self.coord else { return event }
            switch ListKeyFallback.decision(chars: event.charactersIgnoringModifiers ?? "",
                                            modifiers: event.modifierFlags,
                                            tableFocused: window.firstResponder === self,
                                            typingActive: window.firstResponder is NSText,
                                            composeOpen: coord.parent.composeOpen()) {
            case .pass:            return event
            case .move(let step):  coord.parent.onMove(step); return nil
            case .triage(let ch):  return coord.parent.onChar(ch) ? nil : event
            }
        }
    }
    private func removeFallbackMonitor() {
        if let m = fallbackMonitor { NSEvent.removeMonitor(m); fallbackMonitor = nil }
    }

    override func keyDown(with event: NSEvent) {
        guard let coord else { return super.keyDown(with: event) }
        let cmd = event.modifierFlags.contains(.command)
        let chars = event.charactersIgnoringModifiers ?? ""
        if cmd, chars.lowercased() == "a" { coord.parent.onSelectAll(); return }
        if cmd { return super.keyDown(with: event) }
        switch Int(event.keyCode) {
        case 51, 117: coord.parent.onDelete(); return       // delete / forward-delete → trash
        default: break
        }
        // Lowercased so a shifted key still triages (⇧R must reply, not beep).
        if let ch = chars.first?.lowercased().first {
            switch ch {
            case "j": coord.parent.onMove(1);  return
            case "k": coord.parent.onMove(-1); return
            default: if coord.parent.onChar(ch) { return }   // e/#/s/u/r/a/f/!
            }
        }
        super.keyDown(with: event)   // arrows: native selection move + scroll
        // Arrowing to a row re-anchors, so a ⇧-click after keyboard navigation
        // ranges from where the user actually is.
        if selectedRowIndexes.count == 1 { selectionAnchor = selectedRow }
    }

    override func mouseDown(with event: NSEvent) {
        // Already resolved by selectFromClick on its way through the row's hosting
        // view — swallow it so native selection can't re-apply the same gesture
        // (see handledEventNumber). Clicks on empty space below the rows never went
        // through a row view, so they still fall through to AppKit as before.
        if let n = handledEventNumber, n == event.eventNumber { return }
        let p = convert(event.locationInWindow, from: nil)
        let r = row(at: p)
        if r >= 0, case .child(let m, let top, _)? = coord?.item(at: r) {
            coord?.parent.onSelectChild(top, m.id)   // open the sub-message; don't select
            return
        }
        if r >= 0, case .showAll(let tid, _, _)? = coord?.item(at: r) {
            coord?.parent.onShowAll(tid)             // widen the thread; don't select
            return
        }
        if r >= 0 { coord?.parent.onClearFocus() }   // thread-row click → back to its conversation
        super.mouseDown(with: event)
    }

    /// Called from a row's hosting view on the first mouseDown so a single click selects
    /// (the SwiftUI cell would otherwise eat the first click). Honors ⌘/⇧ and routes a
    /// sub-message row to the conversation instead of selecting it.
    /// Returns true if the click was a sub-message row (fully handled here — the caller
    /// must NOT also dispatch it to SwiftUI, or the child's open action would double-fire).
    @discardableResult
    func selectFromClick(on view: NSView, event: NSEvent) -> Bool {
        let r = row(for: view)
        guard r >= 0 else { return false }
        window?.makeFirstResponder(self)
        if case .child(let m, let top, _)? = coord?.item(at: r) {
            coord?.parent.onSelectChild(top, m.id)
            return true
        }
        if case .showAll(let tid, _, _)? = coord?.item(at: r) {
            coord?.parent.onShowAll(tid)
            return true
        }
        // Any click on a thread row shows its conversation — clear a sub-message focus
        // even when re-clicking the already-selected row (which fires no selection change,
        // so the selection binding wouldn't otherwise clear the focus).
        coord?.parent.onClearFocus()
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let command = mods.contains(.command), shift = mods.contains(.shift)
        // Swallow ⌘/⇧ clicks only — a plain click must reach AppKit, or its
        // mouse-tracking loop never starts and dragging across rows selects
        // nothing (owner report 2026-07-23). See ListClickSelection.claimsEvent.
        if ListClickSelection.claimsEvent(command: command, shift: shift) {
            handledEventNumber = event.eventNumber
        }
        let outcome = ListClickSelection.resolve(
            click: r,
            command: command,
            shift: shift,
            current: selectedRowIndexes,
            anchor: liveAnchor,
            // Keep expanded sub-message rows out of a ⇧-range: they aren't
            // selectable (tableView(_:shouldSelectRow:)), and asking AppKit to
            // select them silently drops the whole range.
            isSelectable: { [weak self] i in self?.coord?.item(at: i)?.isThread ?? false })
        selectionAnchor = outcome.anchor
        selectRowIndexes(outcome.selected, byExtendingSelection: false)
        return false
    }
}

/// Generic `NSTableView`-backed list — the shared component for the app's smaller
/// scrollable lists (the assistant activity log, subscriptions). Same engine as the
/// message list's `ThreadTableView`: reused row views, native scroll, rows rendered
/// FULL-WIDTH (edge-to-edge). Rows self-size to their hosted SwiftUI content (these
/// lists are small and variable-height), and rows aren't table-selectable — each row
/// owns its own clicks/hover, so buttons inside it work and the highlight is whatever
/// the SwiftUI row draws (full width, since the cell spans the column). Bump `version`
/// whenever the items' data changes so the table reloads. See DESIGN.md `## Tables`.
struct NativeList<Item: Identifiable, RowContent: View>: NSViewRepresentable {
    let items: [Item]
    let version: Int                       // bump when item data changes → reload
    var topToken: Int = 0                  // bump to scroll back to the top (newest)
    /// FIXED row height per list (the caller sets it — taller for activity, shorter for
    /// subscriptions), exactly like the message list's ThreadTableView. Fixed heights mean the
    /// table never measures or re-measures a row, so rows can't reflow/animate into place. Row
    /// content taller than this clips; shorter content top-aligns.
    let rowHeight: CGFloat
    let content: (Item) -> RowContent

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let table = NSTableView()
        table.headerView = nil
        table.backgroundColor = .clear
        table.style = .plain
        // FIXED row height (like the message list's ThreadTableView): the table never measures
        // a row, so nothing can re-measure/reflow/animate on layout or resize.
        table.usesAutomaticRowHeights = false
        table.rowHeight = rowHeight
        table.intercellSpacing = .zero
        table.selectionHighlightStyle = .none    // rows draw their own hover; no native selection
        table.allowsEmptySelection = true
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("main"))
        col.resizingMask = .autoresizingMask
        table.addTableColumn(col)
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay          // float the scrollbar; never steal layout width
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        context.coordinator.table = table
        context.coordinator.appliedRowHeight = rowHeight
        table.reloadData()
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let c = context.coordinator
        c.parent = self
        if let t = c.table, c.appliedRowHeight != rowHeight {   // a differently-sized caller reused the view
            c.appliedRowHeight = rowHeight; t.rowHeight = rowHeight
        }
        if c.version != version { c.version = version; c.table?.reloadData() }
        if c.topToken != topToken {
            c.topToken = topToken
            if !items.isEmpty { c.table?.scrollRowToVisible(0) }
        }
    }

    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var parent: NativeList
        weak var table: NSTableView?
        var version = Int.min
        var topToken = 0
        var appliedRowHeight: CGFloat = -1
        init(_ parent: NativeList) { self.parent = parent }
        func numberOfRows(in tableView: NSTableView) -> Int { parent.items.count }
        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            let id = NSUserInterfaceItemIdentifier("nlcell")
            let cell = (tableView.makeView(withIdentifier: id, owner: self) as? GenericHostingCell) ?? GenericHostingCell(id: id)
            // Top-align the row content in the fixed-height cell so shorter rows sit at the top
            // (not vertically centered) — reads like a normal list; taller content clips.
            cell.host.rootView = AnyView(parent.content(parent.items[row]).frame(maxHeight: .infinity, alignment: .top))
            return cell
        }
        // Not table-selectable — rows handle their own clicks so inner buttons work.
        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }
    }
}

/// A reusable self-sizing cell that hosts arbitrary SwiftUI content for `NativeList`.
final class GenericHostingCell: NSTableCellView {
    let host = NSHostingView(rootView: AnyView(EmptyView()))
    init(id: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        identifier = id
        host.translatesAutoresizingMaskIntoConstraints = false
        addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: leadingAnchor),
            host.trailingAnchor.constraint(equalTo: trailingAnchor),
            host.topAnchor.constraint(equalTo: topAnchor),
            host.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

struct ThreadRow: View, Equatable {
    let thread: ThreadSummary
    var isExpanded: Bool = false
    var badge: AssistantBadge? = nil       // assistant verdict, when enabled
    var hasReminder: Bool = false          // pending "Remind Me" → bell in the row
    /// Optimistic flag overlay for the row's star (message-id keyed upstream,
    /// resolved to this row's topMessageID): the star shows the instant the
    /// user acts, before the tag write commits — a write queued behind heavy
    /// background churn delayed the star ~50s (field find 2026-08-04).
    var flagOverride: Bool? = nil
    /// Gesture-pop ledger (flag micro-bounce): the star/bell consume their id
    /// when INSERTED by the gesture's reload. Reference type, deliberately
    /// outside the Equatable gate — it never drives a rebuild on its own.
    var pops: PopLedger? = nil
    /// Label leaf names to show before the subject (0.0.74), already resolved
    /// by the parent from `FolderMembershipIndex` + `FolderMembershipOverlay`. A plain value, NOT an
    /// observed index: the Equatable gate below is what keeps selecting and
    /// arrowing through the list from rebuilding every cell, and an observed
    /// object would rebuild them all whenever ANY thread's labels changed.
    var labels: [String] = []
    // Selection emphasis is OBSERVED (not a stored bool) so selecting a row re-tints just
    // the text in place — the cell never rebuilds its SwiftUI tree or context menu, which
    // is what made selecting/arrowing through the list feel laggy.
    @ObservedObject var emphasis: RowEmphasis
    var onToggleExpand: () -> Void = {}

    @State private var hovering = false
    /// Text Size setting: row typography scales with it (row HEIGHT scales in
    /// step via Theme.listRowHeight, so Large never clips). An @AppStorage
    /// change invalidates the hosted row directly — it bypasses the Equatable
    /// gate below, which only filters parent-pushed updates.
    @AppStorage(TextSize.storageKey) private var textSizeRaw = TextSize.standard.rawValue
    private var textSize: TextSize { TextSize.from(textSizeRaw) }
    /// Bottom reading-pane layout renders the row as ONE columns-style line
    /// (sender column | subject — snippet | marks | date) at compact height —
    /// the two-line card row reads as bloat at full window width. Same
    /// @AppStorage bypass of the Equatable gate as Text Size; the row HEIGHT
    /// switches in step via ThreadTableView's rowHeight input.
    @AppStorage(ReadingPaneLayout.storageKey) private var readingPaneRaw = ReadingPaneLayout.right.rawValue
    private var compact: Bool { ReadingPaneLayout.from(readingPaneRaw) == .bottom }
    /// Compact column widths (dragged in the list's column header) — rows
    /// resolve through the same CompactListColumns functions so cells align
    /// under the header labels.
    @AppStorage(CompactListColumns.senderKey) private var compactSenderStored = 0.0
    @AppStorage(CompactListColumns.dateKey) private var compactDateStored = 0.0
    /// Dark mode gives the sender a brighter-than-label white for row separation
    /// (see `senderColor`); light mode leaves it at the standard label color.
    @Environment(\.colorScheme) private var colorScheme

    // Equatable short-circuits re-render on unchanged data. Emphasis is observed separately,
    // so it never participates in identity here.
    static func == (a: ThreadRow, b: ThreadRow) -> Bool {
        a.thread == b.thread && a.isExpanded == b.isExpanded && a.badge == b.badge
            && a.hasReminder == b.hasReminder && a.flagOverride == b.flagOverride
            && a.labels == b.labels
    }

    // Text no longer switches to white on selection (0.0.76): the selected-row
    // fill is a muted accent wash now (BrandSelectionRowView), not an accent-FILLED
    // surface, so STYLEGUIDE's "white only on an accent fill" rule no longer
    // applies here. `selected` still gates the row's own hover fill below.
    // `secondary` is a deliberate primary-tint (darker than system `.secondary`)
    // so the date line stays comfortably readable rather than washed out;
    // `previewColor` is MORE muted still — the design pass found the preview line
    // competing with the subject for attention (STYLEGUIDE ▸ Rows, 0.0.76).
    private var selected: Bool { emphasis.on }
    private var primary: Color { .primary }
    private var secondary: Color { .primary.opacity(0.72) }
    private var previewColor: Color { .secondary }
    /// Read/unread visual policy (dot, sender/subject weight, text opacity) —
    /// pure logic in `ListRowUnreadStyle`, unit-tested there. `thread` is
    /// already the optimistic-read overlay's copy (`ThreadTableView` passes
    /// `markedRead()` for ids in `state.optimisticallyRead`).
    private var unreadStyle: ListRowUnreadStyle { .policy(isUnread: thread.isUnread) }
    /// The sender headline. Brighter than `.primary` (the ~85% label white) in
    /// dark mode, so the person's name is the most contrasty thing on the row and
    /// messages separate by eye. Light mode keeps the standard label color — pure
    /// black would be heavier than the design wants. Read threads step back a
    /// notch via `unreadStyle.textOpacity` so unread mail visually leads the list.
    private var senderColor: Color {
        let base: Color = colorScheme == .dark ? .white : .primary
        return base.opacity(unreadStyle.textOpacity)
    }
    /// The subject: full-strength unread, stepped back read — same policy as
    /// the sender, so the two move together (STYLEGUIDE ▸ Rows, 0.0.76).
    private var subjectColor: Color { primary.opacity(unreadStyle.textOpacity) }

    var body: some View {
        HStack(spacing: Theme.listRowDotGap) {
            // Leading unread dot in its own gutter (fixed-width, so text stays
            // aligned whether or not the dot is present). Sits close to the cell
            // edge with the real breathing room on its trailing side (the gap to
            // the text), so it reads as a row marker, not crammed against the text.
            Circle()
                .fill(unreadStyle.showsDot ? Theme.accent : .clear)
                .frame(width: Theme.listRowDotWidth, height: Theme.listRowDotWidth)

            if compact { compactLine } else { cardLines }
        }
        // Fill the FIXED row height. Card mode pins content to the top (the
        // preview line reserves two lines, so every row lands identically);
        // the compact single line centers instead. The fill still matters so
        // the hover/selection box spans the whole cell rather than hugging
        // the content (field report).
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: compact ? .leading : .top)
        // Compact top/bottom (Theme.listRowVerticalPadding — the space between
        // conversations), 12pt trailing; the leading side is wider to give the
        // unread dot a real gutter (edge padding here + the dot + the HStack
        // gap = listRowLeadingInset). The hover/selection fill is applied
        // outside this padding, so it still spans the whole cell. Compact rows
        // are 30pt tall — the card padding would crush the line, so they keep
        // a token 2pt and let the centered frame do the spacing.
        .padding(.vertical, compact ? 2 : Theme.listRowVerticalPadding)
        .padding(.leading, Theme.listRowEdgePadding)
        .padding(.trailing, Theme.listRowTrailingInset)
        .contentShape(Rectangle())
        // Background-only hover. The selected row's fill is drawn by the native
        // NSTableView selection beneath this, so suppress hover while selected.
        .background(
            RoundedRectangle(cornerRadius: Theme.controlRadius)
                .fill(!selected && hovering ? Color.secondary.opacity(0.10) : .clear)
        )
        .onHover { hovering = $0 }
    }

    /// The classic two-line card (RIGHT reading-pane layout): sender/date line,
    /// subject + marks line, and the always-reserved two-line preview.
    @ViewBuilder private var cardLines: some View {
        // spacing 3 (not 4): the sender is a point larger now, so tightening
        // the intra-row lines keeps the two-line summary inside the row while
        // the vertical padding stays compact.
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(thread.authors)
                    .font(Theme.listSender(textSize, unread: thread.isUnread))
                    .foregroundStyle(senderColor)
                    .lineLimit(1)
                Spacer(minLength: 6)
                Text(thread.dateRelativeDisplay)
                    .font(Theme.listCaption(textSize)).foregroundStyle(secondary)
            }
            HStack(spacing: 6) {
                flagBellGlyphs
                folderPills
                Text(thread.subject.isEmpty ? "(no subject)" : thread.subject)
                    .font(Theme.listBody(textSize))
                    .fontWeight(unreadStyle.subjectWeight)
                    .foregroundStyle(subjectColor)
                    .lineLimit(1)
                statusGlyphs
                threadCountCapsule
                if badge?.hasMark == true || thread.isSuspectedSpam {
                    Spacer(minLength: 6)
                }
                verdictMarks
            }
            // The preview line (AI summary or body snippet). ALWAYS rendered
            // and ALWAYS reserving two lines, even when it's one line or
            // empty: the row height is fixed for the two-line case, so a
            // one-line preview otherwise left a ragged gap under it that made
            // adjacent rows' spacing look uneven. Reserving the space pins
            // every row to the same shape (empty string still reserves it).
            // The Flock glyph leads the line when present — inlined into the text
            // run (one `Text`) so wrapping + `reservesSpace` pin the row height
            // exactly as before.
            (flockGlyphText + Text(badge?.summary ?? ""))
                .font(Theme.listSummary(textSize))
                .foregroundStyle(previewColor)
                .lineLimit(2, reservesSpace: true)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// The single columns-style line (BOTTOM reading-pane layout): a fixed
    /// sender column so subjects align down the full-width list, then
    /// subject — snippet in one truncating run, marks, and the date.
    @ViewBuilder private var compactLine: some View {
        HStack(spacing: 6) {
            Text(thread.authors)
                .font(Theme.listSender(textSize, unread: thread.isUnread))
                .foregroundStyle(senderColor)
                .lineLimit(1)
                .frame(width: CompactListColumns.sender(compactSenderStored, textSize: textSize),
                       alignment: .leading)
            flagBellGlyphs
            (
                Text(thread.subject.isEmpty ? "(no subject)" : thread.subject)
                    .font(Theme.listBody(textSize))
                    .fontWeight(unreadStyle.subjectWeight)
                + Text((badge?.summary ?? "").isEmpty ? "" : "  \u{2014}  ")
                    .font(Theme.listSummary(textSize)).foregroundStyle(previewColor)
                + flockGlyphText
                + Text(badge?.summary ?? "")
                    .font(Theme.listSummary(textSize)).foregroundStyle(previewColor)
            )
            .foregroundStyle(subjectColor)
            .lineLimit(1)
            .truncationMode(.tail)
            folderPills
            Spacer(minLength: 6)
            statusGlyphs
            threadCountCapsule
            verdictMarks
            Text(thread.dateRelativeDisplay)
                .font(Theme.listCaption(textSize)).foregroundStyle(secondary)
                .lineLimit(1)
                .frame(width: CompactListColumns.date(compactDateStored, textSize: textSize),
                       alignment: .trailing)
        }
    }

    /// The flag star + reminder bell (lead the subject in both layouts).
    @ViewBuilder private var flagBellGlyphs: some View {
        if flagOverride ?? thread.isFlagged {
            Image(systemName: "star.fill").font(.caption2).foregroundStyle(Theme.flag)
                .iconPop(consume: { [id = thread.id, pops] in pops?.consumeFlag(id) ?? false })
        }
        if hasReminder {
            Image(systemName: "bell.fill").font(.caption2)
                .foregroundStyle(Theme.accent)
                .help("Reminder set")
                .iconPop(consume: { [id = thread.topMessageID, pops] in pops?.consumeReminder(id) ?? false })
        }
    }

    /// Gmail-style label pills, LEADING the subject (0.0.74).
    ///
    /// COLOURED, from `NestStyle.palette` — the same appearance-aware palette
    /// Nests already use. Two grey treatments were tried first
    /// (`secondary.opacity`, then `.quaternary`) and both read as invisible
    /// against the dark row (owner, 2026-09-11): a 9pt capsule has too little
    /// area for a tint that subtle to register.
    ///
    /// This is not a new exception to DESIGN's one-accent rule — Nests, the
    /// other user-created organisational object, already carry per-object
    /// palette colours, and a label is the same kind of thing. The colour is
    /// derived from the label's PATH and is stable across launches, so nothing
    /// needs configuring and "Receipts" looks the same on every row.
    ///
    /// Leaf name only ("Clients", not "Work/Clients"); the full path is on
    /// hover.
    ///
    /// Capped at two with a "+N" overflow, single line, no wrap: the row height
    /// is FIXED (the whole reason the preview line reserves two lines), so a
    /// wrapping pill strip would break every row's shape.
    @ViewBuilder private var folderPills: some View {
        ForEach(labels.prefix(2), id: \.self) { name in
            let tint = NestStyle.stableColor(for: name)
            Text(name)
                .font(.system(size: 9, weight: .semibold))
                .lineLimit(1)
                .padding(.horizontal, 5).padding(.vertical, 1)
                // The selected fill is a muted wash now (0.0.76), not a solid
                // accent surface, so the pill's own tint stays legible as-is —
                // no more white-on-selected special case.
                .background(Capsule().fill(tint.opacity(0.22)))
                .foregroundStyle(tint)
        }
        if labels.count > 2 {
            Text("+\(labels.count - 2)")
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(Color.secondary)
                .help(labels.dropFirst(2).joined(separator: ", "))
        }
    }

    /// Calendar-part + attachment indicators (tag-driven, trail the subject).
    @ViewBuilder private var statusGlyphs: some View {
        if thread.hasEvent {
            // Calendar-part indicator (the `event` tag, written by the
            // post-index retag pass) — same treatment as the paperclip.
            Image(systemName: "calendar").font(.caption2).foregroundStyle(secondary)
                .help("Calendar event")
        }
        if thread.hasAttachment {
            Image(systemName: "paperclip").font(.caption2).foregroundStyle(secondary)
        }
    }

    /// Tappable message count: expands the thread to preview its messages.
    @ViewBuilder private var threadCountCapsule: some View {
        if thread.total > 1 {
            Button(action: onToggleExpand) {
                HStack(spacing: 2) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 7, weight: .bold))
                    Text("\(thread.total)").font(.caption2).monospacedDigit()
                }
                .padding(.horizontal, 5).padding(.vertical, 1)
                .background(isExpanded ? AnyShapeStyle(Theme.accent.opacity(0.25)) : AnyShapeStyle(.quaternary), in: Capsule())
            }
            .buttonStyle(.plain)
            .help(isExpanded ? "Collapse thread" : "Show \(thread.total) messages")
        }
    }

    /// The assistant's verdict pill + the heuristic "Spam?" chip. The chip is
    /// tag-driven — it shows with the assistant OFF, which is exactly when the
    /// deterministic layers are the only opinion. Same capsule language as
    /// AssistantPill's verdict pill; decorative — the answer verbs live in the
    /// context menu and the reader banner.
    @ViewBuilder private var verdictMarks: some View {
        if let badge, badge.hasMark {
            AssistantPill(badge: badge)
        }
        if thread.isSuspectedSpam {
            Text(SuspectedSpamWording.chip(serverFlagged: thread.isServerFlaggedSpam))
                .font(.system(size: 9, weight: .semibold))
                .padding(.horizontal, 5).padding(.vertical, 1)
                .background(Capsule().fill(Color.orange.opacity(0.18)))
                .foregroundStyle(.orange)
                .help(SuspectedSpamWording.chipHelp(serverFlagged: thread.isServerFlaggedSpam))
        }
    }

    /// The Flock glyph as a `Text` run, so both layouts can inline it into
    /// their preview text (one run keeps truncation/wrapping correct).
    /// Primary-tinted so the glyph reads against the secondary summary text
    /// (neutral, no per-kind color — DESIGN).
    private var flockGlyphText: Text {
        badge?.flockKind.map {
            Text(Image(systemName: $0.icon)).foregroundStyle(.primary) + Text("  ")
        } ?? Text("")
    }
}

// AssistantBadge + AssistantPill live in AssistantBadge.swift (this file was
// already far past the size rule; the badge is self-contained).

/// Reports this view's horizontal span in WINDOW coordinates (via NSView
/// conversion), updating on layout and window resize. Exists because the
/// window-toolbar strip hosts SwiftUI in a separate hierarchy: its GeometryReader
/// "global" space is NOT the content's, so cross-aligning the narrow-mode button
/// row with the search bar needs real AppKit frames from both sides.
private struct WindowXSpanReader: NSViewRepresentable {
    var onChange: (_ lo: CGFloat, _ hi: CGFloat) -> Void
    func makeNSView(context: Context) -> NSView {
        let v = Tracker(); v.onChange = onChange; return v
    }
    func updateNSView(_ nsView: NSView, context: Context) { (nsView as? Tracker)?.onChange = onChange }

    final class Tracker: NSView {
        var onChange: ((CGFloat, CGFloat) -> Void)?
        private var observers: [NSObjectProtocol] = []
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach { NotificationCenter.default.removeObserver($0) }
            observers = []
            guard let window else { return }
            report()
            observers.append(NotificationCenter.default.addObserver(
                forName: NSWindow.didResizeNotification, object: window, queue: .main
            ) { [weak self] _ in self?.report() })
            // Sidebar collapse/expand moves the columns WITHOUT a window resize,
            // and the titlebar-hosted tracker (the toolbar row) gets no layout
            // pass for it either — the compose row froze over the reader when
            // the sidebar closed (field report). The split view's own resize
            // notification covers every column move; scoped to our window.
            observers.append(NotificationCenter.default.addObserver(
                forName: NSSplitView.didResizeSubviewsNotification, object: nil, queue: .main
            ) { [weak self] note in
                guard let self, let split = note.object as? NSSplitView,
                      split.window === self.window else { return }
                self.report()
                // The toggle ANIMATES: these notifications fire per frame, so the
                // last report captures mid-flight geometry and the row lands one
                // toggle behind (field report). A trailing settle pass re-reads
                // the final positions after the animation is done.
                self.scheduleSettledReport()
            })
        }
        override func layout() {
            super.layout()
            report()   // ancestor moves (divider drags) reach us through layout
        }
        private var pendingSettle: DispatchWorkItem?
        private func scheduleSettledReport() {
            pendingSettle?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.report() }
            pendingSettle = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
        }
        private func report() {
            guard window != nil, bounds.width >= 0 else { return }
            let inWindow = convert(bounds, to: nil)
            let lo = inWindow.minX, hi = inWindow.maxX
            DispatchQueue.main.async { [weak self] in self?.onChange?(lo, hi) }   // out of the layout pass
        }
        deinit { observers.forEach { NotificationCenter.default.removeObserver($0) } }
    }
}
