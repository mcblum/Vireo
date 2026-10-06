import SwiftUI
import AppKit

/// A reusable table cell that hosts the SwiftUI row content. When the row's selection
/// emphasis changes, AppKit sets `backgroundStyle`, which we forward to the hosted view
/// so its text contrasts against the native selection fill.
/// Hosting view for message-list rows. A SwiftUI cell in an NSTableView otherwise
/// swallows the FIRST click just to take focus, so the row only selects on the second
/// ("two clicks to enter the list"). We force THIS view to be the hit target and select
/// the row ourselves on mouseDown — one click. Right-clicks aren't intercepted, so they
/// still reach NSHostingView → SwiftUI's `.contextMenu`.
final class RowHostingView<Content: View>: NSHostingView<Content> {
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

final class HostingCell: NSTableCellView {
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
final class BrandSelectionRowView: NSTableRowView {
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
final class PMTableView: NSTableView {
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
