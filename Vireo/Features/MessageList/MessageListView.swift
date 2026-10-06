import SwiftUI
import AppKit

/// The message-list column: the header (search, View chip, sync, compose), the table of
/// threads for the current query, and the footer. Rows carry hover-revealed triage actions
/// (archive / trash / flag / unread), and the list is keyboard-driven: j/k or arrows move
/// the selection, and e/#/u/s/r/a/f act on the focused thread (see
/// `ThreadListActions.handleTriageChar`).
///
/// **Split along observation boundaries (#29).** This view is the column SHELL. It observes
/// AppState (the scope, the header's filters/sort, the scheduled-nest swap, the L0
/// read/flag overlays it hands the table) and MailTicker (#13: a bump re-evaluates this
/// body so `.task(id: state.reloadKey)` fires) — nothing else. The list's data and its
/// reload pipeline live on `ThreadListModel`, which the table host (`ThreadListContent`)
/// observes; the per-click selection, the undo toast, sync status and assistant verdicts
/// are observed by the small views/modifiers that read them (`ThreadListTable`,
/// `UndoToastOverlay`, `ListSyncButton`, `VerdictRevisionDebounce`, `SelectionTickWatcher`).
/// So a list commit, a click, a verdict burst or a sync tick no longer re-runs this body.
struct MessageListView: View {
    @EnvironmentObject var state: AppState
    /// inboxVersion/mailArrived (#13): observed here so a bump re-evaluates this
    /// body — `.task(id: state.reloadKey)` reads the new version through AppState.
    @EnvironmentObject var mailTicker: MailTicker
    @Environment(\.openWindow) private var openWindow
    /// The list's data + reload pipeline, owned for this view's lifetime but NOT observed
    /// here: a `@StateObject` of the model would subscribe this body to every list commit.
    /// The owner never publishes; the subviews that draw the model observe it themselves.
    /// (Not `@State` either: its initial value is a fresh instance per init, so every
    /// RootView pass would compare this view unequal and re-run its body.)
    @StateObject private var owner = ThreadListModel.Owner()
    private var model: ThreadListModel { owner.model }
    @State private var draftToDiscard: ThreadListActions.DraftDiscardTarget?          // pending Discard Draft confirmation (menus / Delete key)
    @State private var deleteForeverTarget: ThreadListActions.FallenDeleteTarget?  // pending Delete Forever confirmation (Fallen)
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

    /// Appearance ▸ preview-line prefs. The badge pass reads them itself
    /// (`ThreadListModel.PreviewPrefs`); held here only so a change re-badges the rows
    /// (`PreviewPrefRefresh`).
    @AppStorage("pmListPreview") private var listPreviewPref = "summary"
    @AppStorage("pmListPreviewChars") private var listPreviewChars = 120
    /// Appearance ▸ show the assistant's verdict pills on list rows. Hiding
    /// keeps the summary/preview line — only the colored pill goes.
    @AppStorage("pmShowAssistantBadges") private var showAssistantBadges = true

    /// Triage verbs, menus and keyboard triage — references only, rebuilt per pass for free.
    private var actions: ThreadListActions {
        ThreadListActions(model: model, state: state, openWindow: openWindow,
                          draftToDiscard: $draftToDiscard, deleteForeverTarget: $deleteForeverTarget)
    }

    var body: some View {
        // The Scheduled nest lists DRAFT records (ScheduledSendEngine), not
        // notmuch messages — the search bar/filters don't apply, so the whole
        // column swaps (0.0.55). It carries the SAME trailing hairline +
        // width floor as the standard column (the system split divider is
        // hidden; each branch must draw its own right edge).
        if state.sidebarSelection == .scheduled {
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

    /// Every state renders a preview line now (AI summary when available, else the
    /// body-snippet fallback — see `ThreadListModel.bodyPreviewMode`), so every row gets
    /// the tall layout. The old `llm.isConfigured && llm.summaries` condition left
    /// body-preview rows 56pt with no room for their snippet. Bottom reading-pane layout
    /// swaps to the single-line columns-style row (ThreadRow.compactLine) at compact
    /// height — the two-line card reads as bloat at full width.
    private var rowHeight: CGFloat {
        ReadingPaneLayout.from(readingPaneRaw) == .bottom
            ? Theme.compactListRowHeight(textSize: TextSize.from(textSizeRaw))
            : Theme.listRowHeight(withSummary: true,
                                  textSize: TextSize.from(textSizeRaw))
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
                ListCompactColumnHeader()
                Divider()
            }
            // Skeleton / empty state / table — observes the model, not this shell.
            ThreadListContent(model: model,
                              read: state.optimisticallyRead,
                              flags: state.optimisticFlagState,
                              rowHeight: rowHeight,
                              emptyScope: .init(hasSearchChips: !state.searchChips.isEmpty,
                                                listFilters: state.listFilters),
                              actions: actions)
            // Footer: sync status (left) + message count (right). Top stays reserved
            // for newest mail. Bottom layout relocates it to the WINDOW bottom
            // (below the reader) — the status-bar position every bottom-preview
            // client uses; the inputs travel up the ListFooterPreference and
            // RootView.stackedDetail hosts the same SyncFooter there.
            if !compact {
                Divider()
                ThreadListFooter(model: model)
            }
        }
        .background(ThreadListFooterPreferenceEmitter(model: model, compact: compact))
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
        // Transient "· Undo" toast (+ failure notice) — UndoToastOverlay observes
        // UndoModel itself. Undo also clears the optimistic-hide set so a just-undone
        // row reappears immediately, even if its triage reload hadn't committed yet.
        .modifier(UndoToastOverlay(onUndo: { [model, state] in model.optimisticallyHidden = []; state.undo() }))
        .task(id: state.reloadKey) { model.attach(to: state); await model.reload() }
        // Recompute the cached view ONLY when an input changes (never on selection).
        .onChange(of: state.sortNewestFirst) { model.resort() }
        .onChange(of: state.listFilters) { model.recompute(); model.refreshVerdictsForNewRows() }   // filter chips → re-narrow (+ badges for the new subset)
        .modifier(PreviewPrefRefresh(pref: listPreviewPref, chars: listPreviewChars,
                                     badges: showAssistantBadges,
                                     onPref: model.rebuildVerdicts, onChars: model.rebuildVerdicts))
        // Snippets back the preview line in EVERY mode now (as the body-preview
        // source, or as the fallback for un-summarized rows), so a batch landing
        // always re-renders — the old bodyPreviewMode gate left summary-mode rows
        // blank until some unrelated rebuild happened to run.
        .onReceive(state.snippetStore.$revision) { [model] _ in model.rebuildVerdicts() }
        // (Child badges/summaries keying off expanded threads' previews refresh in
        // ThreadListModel — `expanded`/`previews` didSet — since the model owns both.)
        // "Discard Draft…" (context menu / Delete key) confirmation.
        .modifier(DraftDiscardConfirm(item: $draftToDiscard, discard: actions.discardDraft))
        // "Delete Forever…" (Fallen's escape hatch, both zoom levels).
        .modifier(FallenDeleteForeverConfirm(item: $deleteForeverTarget,
                                                count: ThreadListActions.fallenDeleteTargetCount,
                                                deleteForever: actions.deleteForeverConfirmed))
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
            ListSyncButton(syncEngine: state.syncEngine, state: state)
            ListComposeButton(state: state)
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
        .onReceive(state.senderRules.objectWillChange) { [model] in Task { @MainActor in model.rebuildVerdicts() } }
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
            apply: { [model, state] ids, wakes in
                model.attach(to: state)   // may fire before the outer onAppear
                model.applyReminders(ids, wakes: wakes)
            }))
        // (Triage hide/restore recomputes in ThreadListModel — the veil's didSet.)
        // Undo lifts the veil for its messages — a FAST undo (before the delete's
        // reconcile settles the row) otherwise leaves the id veiled forever: the
        // restored message matches every fresh query, so the prune keeps the veil
        // and the row never comes back ("undo didn't work"). Every other event
        // veils the rows it took out of this view (ThreadListModel.applyMailEvent).
        .onReceive(state.mailEvents) { [model] event in model.applyMailEvent(event) }
        // optimistic-read dot now flows via ThreadTableView's `read` overlay (reloads the
        // single touched row), so no whole-list recompute here.
        // Verdict changes refresh the inline pills, debounced per burst
        // (VerdictRevisionDebounce observes LLMActivityLog itself).
        .modifier(VerdictRevisionDebounce(settle: model.rebuildVerdicts))
        .onChange(of: mailTicker.inboxVersion) { model.refreshExpandedPreviews() }    // new mail → refresh open threads
        // Reading a thread marks the whole conversation read, but the expanded
        // sub-rows render from previews captured at expand time — their pink
        // dots survived the click (reads don't re-query by design, so nothing
        // refetched). Mirror the optimistic read overlay onto the cache.
        .onChange(of: state.optimisticallyRead) { model.syncPreviewReadState(state.optimisticallyRead) }
        // Assistant "open" → scroll to it; reader triage → advance past the open thread.
        .modifier(SelectionTickWatcher(reveal: model.revealSelectedThread,
                                       advance: { [model] id in model.advancePast(threadID: id) }))
        // Measure the COLUMN (not the window — the sidebar/reader widths are
        // independent) to drive the compact header. A ViewModifier, not inline
        // onChange — the body chain is at the type-checker's limit (SidebarView lesson).
        .modifier(ColumnWidthReader(onWidth: updateCompactColumn))
        .frame(minWidth: WindowFloors.list)
        .onAppear { model.attach(to: state) }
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
                ListSyncButton(syncEngine: state.syncEngine, state: state)
                ListComposeButton(state: state)
            }
            .padding(.horizontal, 12)
            .frame(height: Theme.toolbarHeight)   // matches the reader toolbar → dividers align
        }
    }

    /// The View chip (`ListViewMenuChip`) — filters/sort as values from this body.
    private var viewMenu: some View {
        ListViewMenuChip(filters: state.listFilters, newestFirst: state.sortNewestFirst,
                         compactTitle: isCompactColumn && !isTwoRowColumn, state: state)
    }
}

/// The shell has NO inputs — everything it draws comes from its dynamic properties
/// (AppState, MailTicker, its own state, `@AppStorage`), which invalidate it themselves.
/// Its stored wrappers still compare unequal on every RootView pass (`@AppStorage` and
/// `@StateObject` hold fresh references per init), which re-ran this body for nothing
/// ("@self changed") on every RootView update. Equal by definition stops that.
extension MessageListView: Equatable {
    nonisolated static func == (lhs: MessageListView, rhs: MessageListView) -> Bool { true }
}
