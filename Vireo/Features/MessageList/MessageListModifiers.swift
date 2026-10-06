import SwiftUI
import AppKit

/// The orphaned-restore destination picker (BACKUPS.md §2.4, ruled
/// 2026-07-24): N fallen messages belong to accounts no longer in
/// Vireo — one button per configured account, Cancel leaves them safely in
/// Fallen. A confirmationDialog (not a custom sheet): the choice is a
/// short flat list of accounts made once, exactly the shape the system
/// control renders natively — and one decision AT RESTORE TIME was the
/// ruling, no persistent mapping to go stale. Its own ViewModifier so the
/// dialog gets its own node (ClearFallenConfirm's pattern; stacked
/// presenters on one node silently drop all but the last on macOS).
struct FallenDestinationPicker: ViewModifier {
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

/// Appearance ▸ preview-line prefs → refresh badges (kept out of the main
/// modifier chain: two more .onChange there sent the type-checker into the weeds).
struct PreviewPrefRefresh: ViewModifier {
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

/// Reminder bell-overlay wiring (store change + first appearance) — extracted
/// for the same type-checker-budget reason as `ChildBadgeRefresh`. The Task
/// defers past objectWillChange so the closure reads the post-change items.
struct ReminderOverlayWiring: ViewModifier {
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
struct ColumnWidthReader: ViewModifier {
    let onWidth: (CGFloat) -> Void
    func body(content: Content) -> some View {
        content.background(GeometryReader { geo in
            Color.clear
                .onAppear { onWidth(geo.size.width) }
                .onChange(of: geo.size.width) { _, width in onWidth(width) }
        })
    }
}

/// Reports this view's horizontal span in WINDOW coordinates (via NSView
/// conversion), updating on layout and window resize. Exists because the
/// window-toolbar strip hosts SwiftUI in a separate hierarchy: its GeometryReader
/// "global" space is NOT the content's, so cross-aligning the narrow-mode button
/// row with the search bar needs real AppKit frames from both sides.
struct WindowXSpanReader: NSViewRepresentable {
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

// MARK: - Observation-boundary modifiers (#29)
//
// Each of these OBSERVES an engine the column shell used to hold as an
// `@EnvironmentObject`, and applies the shell's old modifiers at the same spot in
// the chain. A ViewModifier's own observation re-runs only ITS body: `content` (the
// column) is not re-evaluated, so an undo toast, an assistant verdict burst or a
// selection tick no longer re-renders the list column.

/// Transient "· Undo" toast for the last reversible triage action, with the failure notice
/// stacked ABOVE it when both are live (rare — e.g. a bulk gesture where one op applied and one
/// couldn't). Undo also clears the optimistic-hide set so a just-undone row reappears
/// immediately, even if its triage reload hadn't committed yet (`onUndo`).
struct UndoToastOverlay: ViewModifier {
    @EnvironmentObject var undoModel: UndoModel   // undo stack/toast — observed here, not by the column
    let onUndo: () -> Void

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .bottom) {
                VStack(spacing: 8) {
                    if let n = undoModel.notice {
                        NoticeToast(notice: n,
                                    onDismiss: { if undoModel.notice?.id == n.id { undoModel.notice = nil } })
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                    if let op = undoModel.toast {
                        UndoToast(operation: op,
                                  onUndo: onUndo,
                                  onDismiss: { if undoModel.toast?.id == op.id { undoModel.toast = nil } })
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
                .padding(.bottom, Theme.bottomBarHeight + Theme.sidebarBottomInset + 10)
            }
            .animation(.spring(response: 0.32, dampingFraction: 0.86), value: undoModel.toast?.id)
            .animation(.spring(response: 0.32, dampingFraction: 0.86), value: undoModel.notice?.id)
    }
}

/// Verdict changes refresh the inline pills, but `revision` bumps on EVERY verdict
/// — during a sync the assistant classifies many messages in a burst, and each
/// bump would otherwise drive a full list recompute + table reload. Debounce so
/// the badges settle once per burst instead of churning the table.
struct VerdictRevisionDebounce: ViewModifier {
    @EnvironmentObject var activity: LLMActivityLog   // assistant verdicts — observed here, not by the column
    let settle: () -> Void

    func body(content: Content) -> some View {
        content.task(id: activity.revision) {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            settle()   // badges only → reload visible rows, not a full list rebuild
        }
    }
}

/// The selection's one-shot ticks: Assistant "open" → scroll to it, and the reader
/// triaging the open message → advance past it like triaging from the list.
struct SelectionTickWatcher: ViewModifier {
    @EnvironmentObject var selection: SelectionModel   // per-click churn — observed here, not by the column
    let reveal: () -> Void
    let advance: (_ pastThreadID: String?) -> Void

    func body(content: Content) -> some View {
        content
            .onChange(of: selection.revealTick) { reveal() }   // Assistant "open" → scroll to it
            // Reader triaged the open message → advance selection to the next one (+ hide it),
            // exactly like triaging from the list, so it flows to the next message.
            .onChange(of: selection.advanceTick) { advance(selection.advancePastThreadID) }
    }
}
