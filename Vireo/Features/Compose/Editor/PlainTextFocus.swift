import AppKit
import Combine

/// Whether a rich-text editor (`PMDropTextView`) is the key window's first
/// responder — the enablement of Edit ▸ Paste without Formatting / Remove
/// Formatting (#10).
///
/// Those menu items send their actions down the responder chain, so they work
/// in EVERY editor built on `PMDropTextView`: the composer (panel and pop-out)
/// and the Settings signature and template editors. SwiftUI `Commands` can't
/// read the responder chain, and gating them on "a draft is open" left them
/// greyed out in Settings while the same text view's right-click items worked.
/// This tracker re-reads the key window's first responder whenever focus or
/// key status can have moved, and publishes only on change.
@MainActor
final class PlainTextFocus: ObservableObject {
    static let shared = PlainTextFocus()

    @Published private(set) var isEditorFocused = false

    /// The responder to judge — the key window's first responder in
    /// production; a seam so tests never depend on real window state.
    private let currentResponder: @MainActor () -> NSResponder?
    private var observers: [NSObjectProtocol] = []

    init(currentResponder: @escaping @MainActor () -> NSResponder? = { NSApp.keyWindow?.firstResponder },
         observeWindows: Bool = true) {
        self.currentResponder = currentResponder
        guard observeWindows else { return }
        let center = NotificationCenter.default
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            })
        }
    }

    /// The decision, pure: only our rich-text editor takes these verbs.
    static func isPlainTextEditor(_ responder: NSResponder?) -> Bool {
        responder is PMDropTextView
    }

    func refresh() {
        let focused = Self.isPlainTextEditor(currentResponder())
        if focused != isEditorFocused { isEditorFocused = focused }
    }

    /// Called from `PMDropTextView`'s focus overrides. Deferred one turn: the
    /// window updates `firstResponder` only AFTER become/resign returns.
    func refreshSoon() {
        DispatchQueue.main.async { [weak self] in self?.refresh() }
    }
}
