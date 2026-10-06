import XCTest
@testable import Vireo

/// GitLab #15: the watchdog used wall-clock `Date()` deltas, so a Mac that
/// slept mid-heartbeat reported a 78-minute "stall". Beats are now measured on
/// an awake-only clock and discarded when they straddle a sleep/wake. These
/// drive the production `Monitor.beat()` against a simulated Mac — no real
/// time passes, so they behave identically on a loaded host.
final class MainThreadWatchdogTests: XCTestCase {

    /// Models the two clocks a real Mac has: awake time (`mach_absolute_time`,
    /// paused in sleep — what `AwakeUptimeClock` reads) and wall time
    /// (`Date`, which keeps running). The watchdog may only see the first.
    private final class SimulatedMac: WatchdogClock {
        private(set) var awakeNanos: UInt64 = 5_000_000_000
        private(set) var wallNanos: UInt64 = 5_000_000_000
        private(set) var sleepEpoch = 0

        func nowNanoseconds() -> UInt64 { awakeNanos }

        /// The main thread is busy for `ms` of awake time.
        func busy(ms: UInt64) {
            awakeNanos += ms * 1_000_000
            wallNanos += ms * 1_000_000
        }

        /// The lid closes for `minutes`: wall time runs, awake time does not.
        /// `notified` = whether will-sleep / did-wake reached the app.
        func sleep(minutes: UInt64, notified: Bool = true) {
            if notified { sleepEpoch += 1 }
            wallNanos += minutes * 60 * 1_000_000_000
            if notified { sleepEpoch += 1 }
        }
    }

    private struct Reported: Equatable { let ms: Int; let operation: String }

    /// One beat whose trip to the main queue runs `whileInFlight` first.
    private func beat(on mac: SimulatedMac,
                      lastOperation: String = "sync",
                      whileInFlight: @escaping (SimulatedMac) -> Void)
    -> (MainThreadWatchdog.Verdict, [Reported], [Int]) {
        var stalls: [Reported] = []
        var sleepSpans: [Int] = []
        let monitor = MainThreadWatchdog.Monitor(
            clock: mac,
            sleepEpoch: { mac.sleepEpoch },
            hopToMain: { landed in whileInFlight(mac); landed() },
            lastOperation: { lastOperation },
            onStall: { stalls.append(Reported(ms: $0, operation: $1)) },
            onSleepSpan: { sleepSpans.append($0) })
        return (monitor.beat(), stalls, sleepSpans)
    }

    func testBeatSpanningSystemSleepIsNotReported() {
        let mac = SimulatedMac()
        let (verdict, stalls, _) = beat(on: mac) { mac in
            mac.busy(ms: 40)
            mac.sleep(minutes: 78)          // the 4,692,448 ms GlitchTip event
            mac.busy(ms: 40)
        }
        XCTAssertGreaterThan(mac.wallNanos - mac.awakeNanos, 4_000_000_000_000,
                             "precondition: wall time ran ~78 min ahead of awake time")
        XCTAssertEqual(verdict, .onTime)
        XCTAssertEqual(stalls, [])
    }

    func testSleepIsNotReportedEvenWhenTheNotificationsAreMissed() {
        // The awake clock alone must carry it: a beat that lands late only in
        // wall time is not a stall.
        let mac = SimulatedMac()
        let (verdict, stalls, _) = beat(on: mac) { $0.sleep(minutes: 78, notified: false) }
        XCTAssertEqual(verdict, .onTime)
        XCTAssertEqual(stalls, [])
    }

    func testLateBeatAcrossSleepWakeIsDiscardedNotReported() {
        // Awake time a sleep-paused clock still counts (a dark wake, the
        // wake path itself) must not read as a hang either.
        let mac = SimulatedMac()
        let (verdict, stalls, spans) = beat(on: mac) { mac in
            mac.sleep(minutes: 30)
            mac.busy(ms: 3_000)
        }
        XCTAssertEqual(verdict, .spannedSleep(milliseconds: 3_000))
        XCTAssertEqual(stalls, [])
        XCTAssertEqual(spans, [3_000])
    }

    func testGenuineLongBeatIsStillReportedWithItsOperation() {
        let mac = SimulatedMac()
        let (verdict, stalls, _) = beat(on: mac, lastOperation: "list") { $0.busy(ms: 2_500) }
        XCTAssertEqual(verdict, .stalled(milliseconds: 2_500))
        XCTAssertEqual(stalls, [Reported(ms: 2_500, operation: "list")])
    }

    /// #24: the launcher starts the watchdog before the main run loop
    /// exists, so its first beat can only land when the run loop first
    /// drains — it times the cold start (no window to be unresponsive in),
    /// which read as `STALLED ~800–2000ms` on every launch. With a launch
    /// handler, that first beat goes there, never to the stall path; every
    /// later beat is judged as before.
    func testFirstBeatOfALaunchMonitorIsLaunchTime_notAStall() {
        let mac = SimulatedMac()
        var stalls: [Reported] = []
        var launches: [Int] = []
        var inFlight: (SimulatedMac) -> Void = { $0.busy(ms: 1_993) }
        let monitor = MainThreadWatchdog.Monitor(
            clock: mac,
            sleepEpoch: { mac.sleepEpoch },
            hopToMain: { landed in inFlight(mac); landed() },
            lastOperation: { "other" },
            onStall: { stalls.append(Reported(ms: $0, operation: $1)) },
            onLaunchBeat: { launches.append($0) })

        XCTAssertEqual(monitor.beat(), .launch(milliseconds: 1_993))
        XCTAssertEqual(launches, [1_993])
        XCTAssertEqual(stalls, [])

        inFlight = { $0.busy(ms: 742) }
        XCTAssertEqual(monitor.beat(), .stalled(milliseconds: 742))
        XCTAssertEqual(stalls, [Reported(ms: 742, operation: "other")])
        XCTAssertEqual(launches, [1_993], "only the first beat is launch time")
    }

    /// Without a launch handler (the perf harness, every existing caller)
    /// the first beat is an ordinary beat.
    func testFirstBeatWithoutALaunchHandlerIsAnOrdinaryBeat() {
        let mac = SimulatedMac()
        let (verdict, stalls, _) = beat(on: mac, lastOperation: "list") { $0.busy(ms: 900) }
        XCTAssertEqual(verdict, .stalled(milliseconds: 900))
        XCTAssertEqual(stalls, [Reported(ms: 900, operation: "list")])
    }

    func testOnTimeBeatReportsNothing() {
        let mac = SimulatedMac()
        let (verdict, stalls, spans) = beat(on: mac) { $0.busy(ms: 120) }
        XCTAssertEqual(verdict, .onTime)
        XCTAssertEqual(stalls, [])
        XCTAssertEqual(spans, [])
    }

    func testVerdictThresholdAndClockSafety() {
        let t0: UInt64 = 1_000_000_000
        let threshold = MainThreadWatchdog.thresholdNanoseconds
        XCTAssertEqual(MainThreadWatchdog.verdict(sentAt: t0, landedAt: t0 + threshold,
                                                  epochAtSend: 0, epochAtLanding: 0), .onTime)
        XCTAssertEqual(MainThreadWatchdog.verdict(sentAt: t0, landedAt: t0 + 412_000_000,
                                                  epochAtSend: 0, epochAtLanding: 0),
                       .stalled(milliseconds: 412))
        // A landing reading behind the send can't underflow into a huge stall.
        XCTAssertEqual(MainThreadWatchdog.verdict(sentAt: t0, landedAt: t0 - 1,
                                                  epochAtSend: 0, epochAtLanding: 0), .onTime)
    }

    func testProductionClockIsTheSleepPausedUptimeClock() {
        // DispatchTime's uptime nanoseconds = mach_absolute_time, which stops
        // in sleep. Pin the reading source so nobody swaps it for Date or
        // mach_continuous_time without this failing.
        let before = DispatchTime.now().uptimeNanoseconds
        let reading = AwakeUptimeClock().nowNanoseconds()
        let after = DispatchTime.now().uptimeNanoseconds
        XCTAssertTrue((before...after).contains(reading))
    }
}
