import SwiftUI
import AppKit

/// Restores/saves the window frame and the split-view divider positions across
/// launches (SwiftUI's NavigationSplitView/inspector don't autosave dragged column
/// widths on their own). Window frame uses NSWindow's autosave; each AppKit
/// NSSplitView under the window gets a stable autosaveName keyed by its position.
/// Also the authoritative enforcement point for `WindowFloors` (the SwiftUI
/// `.frame(minWidth:)` is only a hint on the content).
struct WindowStatePersistence: NSViewRepresentable {
    let name: String
    /// Namespaces the SPLIT autosave names (not the window frame's) by the
    /// reading-pane layout: the split hierarchy differs per layout, and the
    /// positional paths would otherwise restore one layout's divider positions
    /// onto the other's splits.
    let splitNamespace: String
    /// Frame and divider autosave write AppKit's REAL defaults domain
    /// (`NSWindow Frame …`, `NSSplitView Subview Frames …`), which
    /// `AppDefaults.store` cannot redirect — so the XCTest host neither restores
    /// nor overwrites the developer's window layout (TestHostIsolation).
    private var autosaves: Bool { !TestHostIsolation.isActive }
    func makeNSView(context: Context) -> NSView { let v = NSView(); apply(from: v); return v }
    func updateNSView(_ nsView: NSView, context: Context) { apply(from: nsView) }

    private func apply(from view: NSView) {
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            if autosaves {
                if window.frameAutosaveName != name { window.setFrameAutosaveName(name) }
            } else if !window.frameAutosaveName.isEmpty {
                window.setFrameAutosaveName("")   // not even SwiftUI's own frame key
            }
            // Recover a window that frame restoration left positioned off every screen.
            if !NSScreen.screens.contains(where: { $0.frame.intersects(window.frame) }) { window.center() }
            enforceMinimumSize(window)
            configureSplitViews(window.contentView, path: "root")
        }
    }
    /// The window floor: below it the sidebar/list minimums no longer fit alongside a
    /// usable reader. Idempotent; also grows a frame that autosave restored from a build
    /// with a smaller floor. (No inspector-driven cap or flip: the assistant panel lives
    /// inside the detail column now — it never grows the window.)
    private func enforceMinimumSize(_ window: NSWindow) {
        let floor = NSSize(width: WindowFloors.windowMinWidth, height: WindowFloors.windowMinHeight)
        if window.contentMinSize != floor { window.contentMinSize = floor }
        let content = window.contentRect(forFrameRect: window.frame).size
        if content.width < floor.width || content.height < floor.height {
            window.setContentSize(NSSize(width: max(content.width, floor.width),
                                         height: max(content.height, floor.height)))
        }
    }
    private func configureSplitViews(_ view: NSView?, path: String) {
        guard let view else { return }
        if let split = view as? NSSplitView {
            if autosaves, (split.autosaveName ?? "").isEmpty {
                split.autosaveName = "\(name).\(splitNamespace).\(path)"   // stable per hierarchy position + layout
            }
            if let controller = split.delegate as? NSSplitViewController {
                configureColumns(controller)
            }
        }
        // Hide the hairline NavigationSplitView paints between the message list and the
        // reader — a discrete NSSplitDividerView leaf. Zeroing its alpha is a safe leaf
        // tweak (re-classing the split view corrupts its KVO); we draw our own matching
        // line in SwiftUI (see MessageListView's trailing separator).
        if NSStringFromClass(type(of: view)) == "NSSplitDividerView" { view.alphaValue = 0 }
        for (i, sub) in view.subviews.enumerated() { configureSplitViews(sub, path: "\(path).\(i)") }
    }

    /// Pin the sidebar/list column minimums and raise their holding priority so the
    /// DETAIL column is the one that gives on a window resize — the assistant panel lives
    /// inside the detail as the reader's sibling, so this keeps the sidebar and list from
    /// collapsing while the reader (and, when open, the panel) absorb the change. Only the
    /// INNER split carries reliable `.sidebar`/`.contentList` behaviors; the container
    /// splits are left alone (their detail item is the natural flex column).
    private func configureColumns(_ controller: NSSplitViewController) {
        for item in controller.splitViewItems {
            switch item.behavior {
            case .sidebar:
                if item.holdingPriority.rawValue < 261 { item.holdingPriority = .init(261) }
                if item.minimumThickness < WindowFloors.sidebar { item.minimumThickness = WindowFloors.sidebar }
            case .contentList:
                if item.holdingPriority.rawValue < 260 { item.holdingPriority = .init(260) }
                if item.minimumThickness < WindowFloors.list { item.minimumThickness = WindowFloors.list }
            default:
                // The DETAIL item (the reader). It needs a floor of its own: the raised
                // sidebar/list holding priorities make it the column that yields on a
                // window resize, and with no minimum it yielded PAST usable — the list
                // kept its dragged width while the reader was shoved off the window's
                // right edge. With the floor, hitting it forces the list back toward
                // ITS minimum instead. The window floor (880 = 180+320+380) guarantees
                // all three minimums always fit side by side. Guarded to the inner
                // split (the one carrying .contentList) — container splits' detail
                // item wraps the whole inner split and must stay the natural flex.
                guard controller.splitViewItems.contains(where: { $0.behavior == .contentList }) else { break }
                if item.minimumThickness < WindowFloors.readerRoom { item.minimumThickness = WindowFloors.readerRoom }
            }
        }
    }
}

/// Reports the window's content size via the NSWindow resize notification, so the
/// inspector's max (and the bottom layout's list-height clamp) can scale with the
/// window WITHOUT a GeometryReader in the layout tree (which mutated @State
/// mid-layout and jolted the split view on every reader load). Fires only on real
/// window resizes; the callback is dispatched async so it never mutates SwiftUI
/// state inside a layout pass.
struct WindowSizeReader: NSViewRepresentable {
    var onChange: (CGSize) -> Void
    func makeNSView(context: Context) -> NSView {
        let v = Tracker(); v.onChange = onChange; return v
    }
    func updateNSView(_ nsView: NSView, context: Context) { (nsView as? Tracker)?.onChange = onChange }

    final class Tracker: NSView {
        var onChange: ((CGSize) -> Void)?
        private var observer: NSObjectProtocol?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let observer { NotificationCenter.default.removeObserver(observer); self.observer = nil }
            guard let window else { return }
            report(window)
            observer = NotificationCenter.default.addObserver(
                forName: NSWindow.didResizeNotification, object: window, queue: .main
            ) { [weak self] _ in self?.report(window) }
        }
        private func report(_ window: NSWindow) {
            let s = window.contentLayoutRect.size
            guard s.width > 1 else { return }
            DispatchQueue.main.async { [weak self] in self?.onChange?(s) }   // out of the layout pass
        }
        deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }
    }
}
