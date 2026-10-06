import AppKit
import Foundation
import os

/// The watchdog's time source: nanoseconds on a monotonic clock that does NOT
/// advance while the Mac is asleep. Injectable so tests can simulate sleep
/// and long beats without waiting for either.
protocol WatchdogClock {
    func nowNanoseconds() -> UInt64
}

/// `DispatchTime` reads `mach_absolute_time`, which stops while the system
/// sleeps (unlike `mach_continuous_time` and wall-clock `Date`). Measuring
/// beats with it is what keeps a lid-close out of the stall numbers: before
/// GitLab #15 the watchdog used `Date()` deltas, so a Mac that slept
/// mid-heartbeat reported a 78-minute "stall" and polluted every average.
struct AwakeUptimeClock: WatchdogClock {
    func nowNanoseconds() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
}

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
///
/// Durations are AWAKE time (`AwakeUptimeClock`), and a beat that spans a
/// system sleep/wake notification is discarded outright — belt and braces
/// against dark-wake time a sleep-paused clock can still count.
enum MainThreadWatchdog {
    /// How often to heartbeat. Coarse on purpose — this is a tripwire, not a
    /// profiler; it costs one queue hop per interval.
    private static let interval: TimeInterval = 0.5
    /// A beat landing this late = a stall worth logging. Below this is normal
    /// scheduling jitter + legitimate small main-thread work.
    static let thresholdNanoseconds: UInt64 = 300_000_000
    /// Wait generously; the measurement is the actual delay, not the timeout.
    static let landingTimeout: DispatchTimeInterval = .seconds(10)

    private static var started = false
    private static let sleepEpoch = SleepEpoch()

    static func start() {
        guard !started else { return }
        started = true
        sleepEpoch.observeSystemSleep()
        let monitor = Monitor(
            clock: AwakeUptimeClock(),
            sleepEpoch: { sleepEpoch.value },
            hopToMain: { DispatchQueue.main.async(execute: $0) },
            onStall: { ms, lastOperation in
                DebugLog.warn("main thread: STALLED ~\(ms)ms (after: \(lastOperation))")
                // Serious stalls also reach GlitchTip for opted-in users —
                // the beta-fleet view of "where does the UI hang for people"
                // (rate-limited + thresholded in Telemetry.reportStall).
                DispatchQueue.main.async {
                    Telemetry.reportStall(milliseconds: ms, lastOperation: lastOperation)
                }
            },
            onSleepSpan: { ms in
                DebugLog.info("main thread: beat spanned system sleep (~\(ms)ms) — discarded, not a stall")
            },
            onLaunchBeat: { ms in
                DebugLog.info(LaunchLog.runLoopUp(atMs: LaunchLog.millisecondsSinceProcessStart(),
                                                  firstBeatMs: ms))
            })
        Thread.detachNewThread {
            Thread.current.name = "vireo.mainthread-watchdog"
            while true {
                monitor.beat()
                Thread.sleep(forTimeInterval: interval)
            }
        }
    }

    enum Verdict: Equatable {
        case onTime
        case stalled(milliseconds: Int)
        /// Late, but a sleep/wake happened while the beat was in flight.
        case spannedSleep(milliseconds: Int)
        /// The first beat of a monitor started before the main run loop ran
        /// (`onLaunchBeat`): it measured the cold start, not a stall.
        case launch(milliseconds: Int)
    }

    /// Pure: classify one beat from its clock readings and the sleep epoch
    /// (a counter bumped on every will-sleep / did-wake) at send and landing.
    static func verdict(sentAt: UInt64, landedAt: UInt64,
                        epochAtSend: Int, epochAtLanding: Int,
                        threshold: UInt64 = thresholdNanoseconds) -> Verdict {
        let elapsed = landedAt > sentAt ? landedAt - sentAt : 0
        guard elapsed > threshold else { return .onTime }
        let ms = Int(elapsed / 1_000_000)
        return epochAtSend == epochAtLanding ? .stalled(milliseconds: ms) : .spannedSleep(milliseconds: ms)
    }

    /// One heartbeat's worth of logic, with every dependency injected — the
    /// production loop above and the tests drive the same code.
    final class Monitor {
        private let clock: WatchdogClock
        private let sleepEpoch: () -> Int
        private let hopToMain: (@escaping () -> Void) -> Void
        private let lastOperation: () -> String
        private let onStall: (Int, String) -> Void
        private let onSleepSpan: (Int) -> Void
        /// Set when the monitor starts before the main run loop exists (the
        /// launcher starts it ahead of the SwiftUI app). Its FIRST beat can
        /// only land once the run loop first services the main queue, so it
        /// times the whole cold start — dyld, app and AppState init, window
        /// creation, the first render — with no window to be unresponsive in.
        /// Until #24 that read as `main thread: STALLED ~800–2000ms` on every
        /// launch and reached stall telemetry; it is reported here instead.
        private let onLaunchBeat: ((Int) -> Void)?
        private var launchBeatPending: Bool
        /// What counts as a stall. Production uses the 300ms tripwire; the
        /// perf suite's main-thread budget harness passes 0 to hear every beat.
        private let threshold: UInt64

        init(clock: WatchdogClock,
             sleepEpoch: @escaping () -> Int,
             hopToMain: @escaping (@escaping () -> Void) -> Void,
             lastOperation: @escaping () -> String = { StallAttribution.lastOperation },
             onStall: @escaping (_ milliseconds: Int, _ lastOperation: String) -> Void,
             onSleepSpan: @escaping (_ milliseconds: Int) -> Void = { _ in },
             onLaunchBeat: ((_ milliseconds: Int) -> Void)? = nil,
             threshold: UInt64 = MainThreadWatchdog.thresholdNanoseconds) {
            self.clock = clock
            self.sleepEpoch = sleepEpoch
            self.hopToMain = hopToMain
            self.lastOperation = lastOperation
            self.onStall = onStall
            self.onSleepSpan = onSleepSpan
            self.onLaunchBeat = onLaunchBeat
            self.launchBeatPending = onLaunchBeat != nil
            self.threshold = threshold
        }

        /// Send one beat to the main queue, block until it lands (or the
        /// timeout), and report what it measured.
        @discardableResult
        func beat() -> Verdict {
            let epochAtSend = sleepEpoch()
            let sentAt = clock.nowNanoseconds()
            let landed = DispatchSemaphore(value: 0)
            hopToMain { landed.signal() }
            _ = landed.wait(timeout: .now() + MainThreadWatchdog.landingTimeout)
            let landedAt = clock.nowNanoseconds()
            if launchBeatPending, let onLaunchBeat {
                launchBeatPending = false
                let ms = Int((landedAt > sentAt ? landedAt - sentAt : 0) / 1_000_000)
                onLaunchBeat(ms)
                return .launch(milliseconds: ms)
            }
            // Snapshot BEFORE onStall logs its own line: the tag names what
            // the app was doing, not the watchdog noticing.
            let operation = lastOperation()
            let result = MainThreadWatchdog.verdict(sentAt: sentAt, landedAt: landedAt,
                                                    epochAtSend: epochAtSend,
                                                    epochAtLanding: sleepEpoch(),
                                                    threshold: threshold)
            switch result {
            case .onTime, .launch: break
            case .stalled(let ms): onStall(ms, operation)
            case .spannedSleep(let ms): onSleepSpan(ms)
            }
            return result
        }
    }

    /// Counts system will-sleep / did-wake notifications. A beat whose epoch
    /// moved while in flight straddled a sleep and is never a stall.
    final class SleepEpoch {
        private let count = OSAllocatedUnfairLock<Int>(initialState: 0)
        private var observers: [NSObjectProtocol] = []

        var value: Int { count.withLock { $0 } }

        func bump() { count.withLock { $0 += 1 } }

        func observeSystemSleep() {
            let center = NSWorkspace.shared.notificationCenter
            for name in [NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification] {
                observers.append(center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                    self?.bump()
                })
            }
        }
    }
}
