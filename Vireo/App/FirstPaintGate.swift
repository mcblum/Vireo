import Foundation

/// Holds launch work that the first paint does not need until the first page
/// of the message list is on screen (GitLab #24).
///
/// Measured 2026-10-06 on a synthetic 24-account store: the sync kick-off
/// (24 mbsync channels + `notmuch new`), 24 IMAP IDLE connections, the MCP
/// listener bind, the contacts warm start (a 2.5 MB cache decode, a 21k-row
/// merge and its publish) and the label-index pass all started in
/// `AppState.init` or RootView's first `.task` — inside the window where
/// SwiftUI builds the window and the list renders its first page — and their
/// main-actor continuations queued behind / interleaved with that render.
/// None of them changes what the first page shows, so they wait here, in the
/// order they were registered, until the gate opens.
///
/// The owner process opens it once the frame holding the first list page has
/// been committed (`openAfterNextFrame`), or on the launch overlay's fallbacks
/// (no accounts; the hard timeout) — every path that dismisses the splash.
/// Every other process (the XCTest host, a scaffold) starts with it open, so
/// a test's `AppState()` behaves exactly as before: work runs at once.
@MainActor
final class FirstPaintGate {
    private(set) var isOpen: Bool
    private var pending: [() -> Void] = []
    /// Told how many held items the gate released, when it opens.
    var onOpen: ((Int) -> Void)?
    private var opening = false

    init(isOpen: Bool) {
        self.isOpen = isOpen
    }

    /// The gate for this process: closed only where a first paint exists to
    /// protect (`LaunchPlan.defersLaunchWork`).
    static func forCurrentLaunch() -> FirstPaintGate {
        FirstPaintGate(isOpen: !LaunchPlan.current.defersLaunchWork)
    }

    /// Run `work` now if the first page is already on screen, else when it is.
    func whenOpen(_ work: @escaping () -> Void) {
        guard !isOpen else { work(); return }
        pending.append(work)
    }

    /// Open the gate and run everything held, in registration order. Idempotent.
    func open() {
        guard !isOpen else { return }
        isOpen = true
        let held = pending
        pending = []
        onOpen?(held.count)
        held.forEach { $0() }
    }

    /// Number of held items — for the launch log line and tests.
    var pendingCount: Int { pending.count }

    // MARK: - Waiting for the frame

    /// The longest the gate waits for a run-loop turn to finish after the
    /// first list commit. The frame normally commits within one turn; this
    /// only matters if the main thread never goes idle (back-to-back work).
    nonisolated static let frameCommitFallback: TimeInterval = 1.0

    /// Open once the current run-loop turn has COMMITTED its frame — the turn
    /// in which the first page's rows were handed to AppKit. Core Animation
    /// commits in a `beforeWaiting` observer at order 2,000,000; ours runs
    /// right after it in the same phase, so by the time held work starts the
    /// first page has been sent to the render server. A one-shot timer opens
    /// the gate anyway if the main thread never goes idle.
    func openAfterNextFrame() {
        guard !isOpen, !opening else { return }
        opening = true
        let observer = CFRunLoopObserverCreateWithHandler(
            nil, CFRunLoopActivity.beforeWaiting.rawValue, false, Self.afterCoreAnimationCommitOrder
        ) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.open() }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.frameCommitFallback) { [weak self] in
            if let observer { CFRunLoopObserverInvalidate(observer) }
            MainActor.assumeIsolated { self?.open() }
        }
    }

    /// `kCATransactionCommitOrder`-ish: Core Animation's implicit-transaction
    /// commit observer runs at 2,000,000.
    private nonisolated static let afterCoreAnimationCommitOrder: CFIndex = 2_000_001
}
