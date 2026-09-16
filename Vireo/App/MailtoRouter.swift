import Foundation

/// Where a `mailto:` link lands when Vireo is the system's default mail client.
///
/// This used to be a SwiftUI `.onOpenURL` on the main window's content, and it
/// cost a duplicate window on every link. A `WindowGroup` treats an incoming
/// URL as an *external event*: it opens a NEW instance of itself to deliver
/// the URL. The composer, though, hangs off the shared `AppState`, so the
/// window that was already open rendered the very same draft — one click,
/// two windows, the same compose pane expanded in both (reported 2026-09-16).
///
/// The duplicate WINDOW is fixed at the scene level — `handlesExternalEvents`
/// in `VireoApp`, which makes the window already on screen claim the event so
/// SwiftUI has no reason to build another. Taking the URL in AppKit's
/// `application(_:open:)` instead of `.onOpenURL` does NOT fix it on its own:
/// the scene opens the window whether or not anything consumes the URL
/// (verified against the dev build, 2026-09-16).
///
/// What this type fixes is the duplicate DRAFT. Both receivers are wired —
/// `.onOpenURL` and the app delegate — because which of them macOS calls has
/// moved between OS releases, and a link that reaches neither is a link the
/// user silently loses. Feeding both into one router that drops a repeat of
/// the same URL inside `duplicateWindow` makes that safe: one click is one
/// compose pane, whichever path fired (or both).
///
/// The pending buffer is a third, separate case: a cold launch FROM a mail
/// link delivers the URL before the SwiftUI scene has built an `AppState` to
/// hand it to. Links that arrive early are held and replayed, in order, the
/// moment a handler is installed. Not a singleton-only type — tests make their
/// own instance so they never race the app's.
@MainActor
final class MailtoRouter {
    /// The app's router. `VireoApp` installs the handler and feeds both receivers.
    static let shared = MailtoRouter()

    /// How long the same link is treated as a repeat of the one just routed.
    /// Long enough to cover two receivers firing for one click, short enough
    /// that a user deliberately clicking the same link again gets a draft.
    static let duplicateWindow: TimeInterval = 2

    /// Injectable clock — the de-duplication is time-based, and a test that
    /// slept for two seconds would be a test nobody runs.
    var now: () -> Date = Date.init

    private var pending: [URL] = []
    private var lastRouted: (url: String, at: Date)?

    /// Installed once the app has state to compose into. Setting a non-nil
    /// handler drains whatever arrived first, oldest link first.
    var handler: ((URL) -> Void)? {
        didSet {
            guard let handler, !pending.isEmpty else { return }
            let queued = pending
            pending = []
            queued.forEach(handler)
        }
    }

    /// Route one opened URL. Anything that isn't `mailto:` is dropped on the
    /// floor: Vireo registers no other scheme, and a URL arriving from
    /// LaunchServices is untrusted input — the composer is the only
    /// destination this app ever opens one into.
    func open(_ url: URL) {
        guard url.scheme?.lowercased() == "mailto" else { return }
        guard !isRepeat(of: url) else { return }
        lastRouted = (url.absoluteString, now())
        if let handler { handler(url) } else { pending.append(url) }
    }

    /// The same link again within `duplicateWindow` — the second receiver
    /// reporting the click the first one already routed.
    private func isRepeat(of url: URL) -> Bool {
        guard let last = lastRouted, last.url == url.absoluteString else { return false }
        return now().timeIntervalSince(last.at) < Self.duplicateWindow
    }

    /// Links held because they arrived before a handler existed. Test seam.
    var pendingCount: Int { pending.count }
}
