import Foundation

/// The last line of defense for the app's #1 recurring regression class: work
/// blocking the main thread. Rules and lanes prevent the known sources
/// (ARCHITECTURE.md), but a rule can't catch code nobody thought to lane —
/// this catches EVERYTHING, by construction: a background thread heartbeats
/// the main queue, and any beat that lands late means the main thread was
/// busy that whole time. Stalls log to the diagnostics log (DebugLog.url) with their duration:
///
///     main thread: STALLED ~412ms
///
/// If a user says "the UI hiccups", grep that first — it is the ground truth
/// for whether the main thread was actually blocked, and when.
enum MainThreadWatchdog {
    /// How often to heartbeat. Coarse on purpose — this is a tripwire, not a
    /// profiler; it costs one queue hop per interval.
    private static let interval: TimeInterval = 0.5
    /// A beat landing this late = a stall worth logging. Below this is normal
    /// scheduling jitter + legitimate small main-thread work.
    private static let threshold: TimeInterval = 0.3

    private static var started = false

    static func start() {
        guard !started else { return }
        started = true
        Thread.detachNewThread {
            Thread.current.name = "vireo.mainthread-watchdog"
            while true {
                let sent = Date()
                let landed = DispatchSemaphore(value: 0)
                DispatchQueue.main.async { landed.signal() }
                // Wait generously; the measurement is the actual delay, not the timeout.
                _ = landed.wait(timeout: .now() + 10)
                let delay = Date().timeIntervalSince(sent)
                if delay > threshold {
                    let ms = Int(delay * 1000)
                    DebugLog.warn("main thread: STALLED ~\(ms)ms")
                    // Serious stalls also reach GlitchTip for opted-in users —
                    // the beta-fleet view of "where does the UI hang for people"
                    // (rate-limited + thresholded in Telemetry.reportStall).
                    DispatchQueue.main.async { Telemetry.reportStall(milliseconds: ms) }
                }
                Thread.sleep(forTimeInterval: interval)
            }
        }
    }
}
