import SwiftUI
import AppKit

/// Global mute for the split-width persisters, used by the sidebar auto-collapse
/// (RootView.reconcileSidebarForWidth): the collapse/restore ANIMATION drags the
/// panes through transient widths that must not overwrite the user's dragged
/// values — they also feed the auto-collapse threshold, and persisting them made
/// the sidebar flap open/closed on every pixel of a window resize (2026-07-15).
enum SplitWidthPersistenceGate {
    nonisolated(unsafe) private static var suppressedUntil: Date = .distantPast
    /// Main-thread only (SwiftUI actions + main-queue notification handlers).
    static func suppress(for seconds: TimeInterval) {
        suppressedUntil = Date().addingTimeInterval(seconds)
    }
    static var isSuppressed: Bool { Date() < suppressedUntil }
}

/// Persists the width of the enclosing NSSplitView pane this view sits in, under `key`,
/// as the user drags the divider — so column widths survive relaunch (SwiftUI keeps
/// re-applying each column's `ideal`, so callers feed that `ideal` from the stored value;
/// this writes it back). Mirrors ThreadTableView's proven width observer:
/// installs AFTER the initial layout settles (so a transient launch width never clobbers
/// the saved value), writes to UserDefaults (never @State) so it can't mutate SwiftUI
/// state mid-layout, and debounces via a >6px delta guard.
struct SplitColumnWidthPersister: NSViewRepresentable {
    let key: String
    let range: ClosedRange<CGFloat>

    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        let c = context.coordinator
        // Delay past the first layout: at launch the pane briefly measures a transient
        // width, and observing immediately would persist THAT over the real saved value.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak v] in
            if let v { c.observe(v, key: key, range: range) }
        }
        return v
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        private var observer: NSObjectProtocol?
        private weak var pane: NSView?
        deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

        func observe(_ view: NSView, key: String, range: ClosedRange<CGFloat>) {
            guard observer == nil else { return }
            var node: NSView? = view
            while let cur = node {
                if let split = cur.superview as? NSSplitView {
                    pane = cur   // the column = the split's child our view lives in
                    observer = NotificationCenter.default.addObserver(
                        forName: NSSplitView.didResizeSubviewsNotification, object: split, queue: .main
                    ) { [weak self] _ in self?.persist(key: key, range: range) }
                    return
                }
                node = cur.superview
            }
        }
        private func persist(key: String, range: ClosedRange<CGFloat>) {
            guard !SplitWidthPersistenceGate.isSuppressed else { return }
            guard let w = pane?.frame.width, w > 60 else { return }
            let clamped = Double(min(max(w, range.lowerBound), range.upperBound))
            let prev = UserDefaults.standard.double(forKey: key)
            if abs(prev - clamped) > 6 { UserDefaults.standard.set(clamped, forKey: key) }
        }
    }
}
