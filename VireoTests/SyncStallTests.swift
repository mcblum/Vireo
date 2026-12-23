import XCTest
@testable import Vireo

/// The stuck-sync net (2026-12-22): a pass that never returned held the serial
/// sync chain for 26 hours and nothing noticed. `SyncStallMonitor` holds the
/// rules as a pure value; `SyncEngine` consults it on every sync request and
/// publishes `isStalled` for the footer.
///
/// No clocks are read here: the monitor takes its times as arguments and the
/// engine is given a clock the test advances by hand, so nothing depends on
/// how fast the host is.
@MainActor
final class SyncStallTests: XCTestCase {

    private let threshold = SyncStallMonitor.threshold

    // MARK: - The monitor (pure)

    func test_noPassInFlight_neverStalls() {
        XCTAssertNil(SyncStallMonitor().stalledFor(now: 1_000_000))
        let ended = SyncStallMonitor().entering(.cascade, at: 0).finished()
        XCTAssertNil(ended.stalledFor(now: 1_000_000), "a finished pass leaves nothing to stall")
        XCTAssertNil(ended.stage)
    }

    func test_passInsideTheThreshold_isNotStalled() {
        let monitor = SyncStallMonitor().entering(.pulling, at: 100)
        XCTAssertNil(monitor.stalledFor(now: 100 + threshold - 1))
    }

    func test_silentPassAtTheThreshold_isStalled_andReportsHowLong() {
        let monitor = SyncStallMonitor().entering(.cascade, at: 100)
        XCTAssertEqual(monitor.stalledFor(now: 100 + threshold), threshold, "the boundary is inclusive")
        XCTAssertEqual(monitor.stalledFor(now: 100 + threshold * 3), threshold * 3)
        XCTAssertEqual(monitor.stage, .cascade, "the stuck stage is what the log names")
    }

    func test_enteringANewStage_restartsTheClock() {
        let monitor = SyncStallMonitor()
            .entering(.pulling, at: 0)
            .entering(.cascade, at: threshold)
        XCTAssertNil(monitor.stalledFor(now: threshold + 10))
        XCTAssertNotNil(monitor.stalledFor(now: threshold * 2))
    }

    func test_downloadProgress_keepsALongPullAlive() {
        // A first sync of a big mailbox runs for hours — it is not stuck while
        // mbsync keeps reporting messages.
        var monitor = SyncStallMonitor().entering(.pulling, at: 0)
        for tick in 1...10 {
            monitor = monitor.progressing(in: .pulling, at: Double(tick) * (threshold - 1))
            XCTAssertNil(monitor.stalledFor(now: Double(tick) * (threshold - 1) + 1))
        }
    }

    func test_progress_countsOnlyForTheStageThatIsRunning() {
        // mbsync's ticks hop to the main actor asynchronously: one landing
        // after the pass moved on (or ended) must change nothing.
        let inCascade = SyncStallMonitor().entering(.cascade, at: 0)
        XCTAssertEqual(inCascade.progressing(in: .pulling, at: 500), inCascade)
        let pulling = SyncStallMonitor().entering(.pulling, at: 0)
        XCTAssertEqual(pulling.progressing(in: .cascade, at: 500), pulling)
        let ended = SyncStallMonitor()
        XCTAssertEqual(ended.progressing(in: .pulling, at: 500), ended,
                       "a late tick must not arm an idle monitor")
        XCTAssertEqual(ended.progressing(in: .cascade, at: 500), ended)
    }

    /// Review finding (2026-12-23): the cascade is many reconcilers, some one
    /// IMAP session per account. Its total run time is not a stall — only the
    /// gap since its last finished step is.
    func test_cascadeProgress_keepsALongReconcileAlive() {
        var monitor = SyncStallMonitor().entering(.cascade, at: 0)
        for step in 1...10 {
            let now = Double(step) * (threshold - 1)
            monitor = monitor.progressing(in: .cascade, at: now)
            XCTAssertNil(monitor.stalledFor(now: now + 1), "ten near-threshold steps in a row are still progress")
        }
        let lastStep = 10 * (threshold - 1)
        XCTAssertNotNil(monitor.stalledFor(now: lastStep + threshold), "…until the steps stop coming")
    }

    // MARK: - The engine's wiring

    @MainActor private final class Clock { var now: TimeInterval = 1_000 }

    /// The watchdog's wait, released by hand: `tick()` lets every parked
    /// wait return, and `untilParked(n)` suspends until the watchdog has come
    /// back to wait for the n-th time — i.e. until the check after the
    /// (n−1)-th tick has run. No sleeps anywhere.
    @MainActor private final class ManualWait {
        private var parkedWaits: [CheckedContinuation<Void, Never>] = []
        private var arrivalWatchers: [CheckedContinuation<Void, Never>] = []
        private(set) var arrivals = 0

        func wait() async {
            arrivals += 1
            let watchers = arrivalWatchers
            arrivalWatchers = []
            watchers.forEach { $0.resume() }
            await withCheckedContinuation { parkedWaits.append($0) }
        }

        func tick() {
            let parked = parkedWaits
            parkedWaits = []
            parked.forEach { $0.resume() }
        }

        func untilParked(_ count: Int) async {
            while arrivals < count {
                await withCheckedContinuation { arrivalWatchers.append($0) }
            }
        }
    }

    private static func engine(_ clock: Clock, wait: ManualWait? = nil) -> SyncEngine {
        // Without a ManualWait the watchdog parks on one that is never
        // ticked: those tests drive `checkForStall` themselves.
        let wait = wait ?? ManualWait()
        return SyncEngine(runner: MbsyncRunner(), hooks: .init(
            configuration: { ([], []) },     // empty config → a queued pass is a no-op
            prepareCredentials: { _, _ in },
            vaultPass: { _ in },
            indexNewMail: { },
            afterSync: { _, _ in }),
            uptime: { clock.now },
            stallCheckWait: { _ in await wait.wait() })
    }

    /// Review finding (2026-12-23): with the 120-minute sync interval and
    /// IDLE off, sync requests are two hours apart — a check that only ran on
    /// requests could sit on a stuck pass for most of that. The pass's own
    /// watchdog must flag it with NO request arriving at all.
    func test_engine_watchdogFlagsAStuckPass_withNoSyncRequestAtAll() async {
        let clock = Clock()
        let wait = ManualWait()
        let engine = Self.engine(clock, wait: wait)
        engine.beginPass()
        await wait.untilParked(1)                      // the watchdog is waiting out its first interval

        clock.now += SyncStallMonitor.checkInterval    // one interval in: slow, not stuck
        wait.tick()
        await wait.untilParked(2)
        XCTAssertFalse(engine.isStalled)

        clock.now += threshold                         // …and then nothing, past the threshold
        wait.tick()
        await wait.untilParked(3)
        XCTAssertTrue(engine.isStalled, "the watchdog alone must notice — no sync(), no doorbell")

        engine.endPass()
        XCTAssertFalse(engine.isStalled)
        wait.tick()                                    // let the cancelled watchdog task finish
    }

    /// The engine half of the same finding: a cascade that keeps finishing
    /// steps stays clear far past the threshold; the warning comes only once
    /// a full threshold passes with no step finishing.
    func test_engine_cascadeThatKeepsFinishingSteps_staysClear_untilTheyStop() {
        let clock = Clock()
        let engine = Self.engine(clock)
        engine.enterStage(.cascade)
        for _ in 1...6 {                               // ~2 hours of cascade, a step each ~20 minutes
            clock.now += threshold - 1
            engine.checkForStall()
            XCTAssertFalse(engine.isStalled)
            engine.noteCascadeProgress()               // a reconciler (or one account's batch) finished
        }
        clock.now += threshold - 1
        engine.checkForStall()
        XCTAssertFalse(engine.isStalled, "still inside the threshold since the last finished step")
        clock.now += 1
        engine.checkForStall()
        XCTAssertTrue(engine.isStalled, "a full threshold with no step finishing is a stall")
        engine.noteCascadeProgress()
        XCTAssertFalse(engine.isStalled, "…and a step finishing after all clears it")
    }

    // MARK: - Signs of life from inside one long step

    /// Review finding (2026-12-23, round 3): ONE account's batch is a server
    /// search per message, and finishes no step until the account is done.
    /// While the server keeps answering, the pass's own watchdog must stay
    /// quiet far past the threshold — and speak up once the answers stop.
    func test_engine_oneLongBatchThatKeepsGettingReplies_staysClear_untilTheyStop() async {
        let clock = Clock()
        let wait = ManualWait()
        let engine = Self.engine(clock, wait: wait)
        engine.beginPass()
        engine.enterStage(.cascade)                    // no step finishes from here on
        await wait.untilParked(1)

        var parked = 1
        let intervals = Int(threshold / SyncStallMonitor.checkInterval) * 3   // three thresholds' worth
        for _ in 1...intervals {
            clock.now += SyncStallMonitor.checkInterval
            engine.heartbeat.beat()                    // the server answered another search
            wait.tick()
            parked += 1
            await wait.untilParked(parked)
            XCTAssertFalse(engine.isStalled, "a batch the server is still answering is not stuck")
        }

        clock.now += threshold - 1                     // the answers stop…
        wait.tick()
        parked += 1
        await wait.untilParked(parked)
        XCTAssertFalse(engine.isStalled, "…still inside the threshold since the last one")

        clock.now += 1
        wait.tick()
        parked += 1
        await wait.untilParked(parked)
        XCTAssertTrue(engine.isStalled, "a full threshold with no reply and no step is a stall")

        engine.heartbeat.beat()                        // the server answers after all
        wait.tick()
        parked += 1
        await wait.untilParked(parked)
        XCTAssertFalse(engine.isStalled, "…and the next check clears the warning")

        engine.endPass()
        wait.tick()                                    // let the cancelled watchdog task finish
    }

    func test_engine_pulsesFromOutsideTheRunningStage_creditNothing() {
        let clock = Clock()
        let engine = Self.engine(clock)
        engine.heartbeat.beat()                        // between passes: nobody to credit
        engine.checkForStall()
        XCTAssertFalse(engine.isStalled)

        engine.enterStage(.indexing)
        engine.heartbeat.beat()                        // a pulse during the index…
        engine.enterStage(.cascade)                    // …says nothing about the cascade
        clock.now += threshold
        engine.checkForStall()
        XCTAssertTrue(engine.isStalled, "a silent cascade is stuck whatever the stage before it did")
    }

    /// The wire between the two halves: the engine binds its heartbeat around
    /// the pass, so a leaf the pass awaits reaches it with no plumbing — and
    /// the same leaf called outside a pass reaches nothing.
    func test_engine_bindsItsHeartbeatAroundThePass() async {
        let wait = ManualWait()
        let engine = SyncEngine(runner: MbsyncRunner(), hooks: .init(
            configuration: { SyncLiveness.pulse(); return ([], []) },   // stands in for any awaited leaf
            prepareCredentials: { _, _ in },
            vaultPass: { _ in },
            indexNewMail: { },
            afterSync: { _, _ in }),
            stallCheckWait: { _ in await wait.wait() })
        SyncLiveness.pulse()
        XCTAssertEqual(engine.heartbeat.beats, 0, "outside a pass a pulse goes nowhere")
        _ = await engine.sync().value
        let fullPass = engine.heartbeat
        XCTAssertEqual(fullPass.beats, 1, "inside a pass it reaches the engine")
        let account = Account(displayName: "a", address: "a@b.c", username: "a@b.c",
                              server: "S", maildir: "m", keychainService: "k")
        _ = await engine.syncScoped(account: account).value
        XCTAssertFalse(engine.heartbeat === fullPass, "every pass gets a heartbeat of its own")
        XCTAssertEqual(engine.heartbeat.beats, 1, "…and a scoped pass is bound the same way")
        XCTAssertEqual(fullPass.beats, 1, "…without touching the finished pass's count")
    }

    /// What the two passes of the test below saw, written from inside them.
    @MainActor private final class RetainedPulseProbe {
        var engine: SyncEngine?
        var passesStarted = 0
        var retained: SyncHeartbeat?        // what work outliving pass 1 holds on to
        var boundInSecondPass: SyncHeartbeat?
        var stalledInsideThreshold: Bool?
        var stalledAtThresholdDespiteRetainedPulse: Bool?
        var stalledAfterOwnPulse: Bool?
    }

    /// Review finding 6 (2026-12-23): the cascade starts work it does not
    /// wait for (the subscription reconcile), and an unstructured task keeps
    /// the task-local it was born with. Its replies, arriving after its pass
    /// has returned, must not reset the NEXT pass's stall clock or clear that
    /// pass's warning — only the next pass's own work may.
    ///
    /// Driven from inside the second pass (its configuration hook runs on the
    /// main actor with that pass's heartbeat bound), so the pass is genuinely
    /// in flight while the clock is advanced by hand. Nothing waits.
    func test_engine_pulseRetainedFromAFinishedPass_cannotVouchForTheNextOne() async {
        let clock = Clock()
        let wait = ManualWait()
        let probe = RetainedPulseProbe()
        let threshold = self.threshold
        let engine = SyncEngine(runner: MbsyncRunner(), hooks: .init(
            configuration: {
                probe.passesStarted += 1
                if probe.passesStarted == 1 {
                    probe.retained = SyncLiveness.heartbeat       // fire-and-forget work keeps this
                } else if let engine = probe.engine, let retained = probe.retained {
                    probe.boundInSecondPass = SyncLiveness.heartbeat
                    engine.enterStage(.cascade)                   // the second pass goes quiet here
                    clock.now += threshold - 1
                    retained.beat()                               // the first pass's leftover gets a reply
                    engine.checkForStall()
                    probe.stalledInsideThreshold = engine.isStalled
                    clock.now += 1
                    retained.beat()
                    engine.checkForStall()
                    probe.stalledAtThresholdDespiteRetainedPulse = engine.isStalled
                    retained.beat()                               // …nor may it clear the warning
                    engine.checkForStall()
                    let stillStalled = engine.isStalled
                    SyncLiveness.pulse()                          // the second pass's OWN work answers
                    engine.checkForStall()
                    probe.stalledAfterOwnPulse = stillStalled ? engine.isStalled : nil
                    engine.endPass()
                }
                return ([], [])
            },
            prepareCredentials: { _, _ in },
            vaultPass: { _ in },
            indexNewMail: { },
            afterSync: { _, _ in }),
            uptime: { clock.now },
            stallCheckWait: { _ in await wait.wait() })
        probe.engine = engine

        _ = await engine.sync().value
        _ = await engine.sync().value

        XCTAssertEqual(probe.passesStarted, 2)
        XCTAssertNotNil(probe.retained)
        XCTAssertNotNil(probe.boundInSecondPass)
        XCTAssertFalse(probe.retained === probe.boundInSecondPass, "the second pass has its own heartbeat")
        XCTAssertTrue(engine.heartbeat === probe.boundInSecondPass, "…and it is the one the engine reads")
        XCTAssertEqual(probe.stalledInsideThreshold, false)
        XCTAssertEqual(probe.stalledAtThresholdDespiteRetainedPulse, true,
                       "a reply to work the FIRST pass left running must not reset the second pass's clock")
        XCTAssertEqual(probe.stalledAfterOwnPulse, false,
                       "the leftover could not clear the warning; the pass's own work can")
        XCTAssertFalse(engine.isStalled)
    }

    func test_engine_flagsAStuckPass_onTheNextSyncRequest() async {
        let clock = Clock()
        let engine = Self.engine(clock)
        engine.enterStage(.cascade)                    // a pass is in its post-sync cascade…
        clock.now += threshold - 1
        let early = engine.sync()                      // …a timer fire inside the threshold
        XCTAssertFalse(engine.isStalled)
        clock.now += 1
        let late = engine.syncScoped(account: Account(displayName: "a", address: "a@b.c", username: "a@b.c",
                                                      server: "S", maildir: "m", keychainService: "k"))
        XCTAssertTrue(engine.isStalled, "a doorbell arriving behind a silent pass must notice it")
        _ = await early.value
        _ = await late.value
    }

    func test_engine_clearsTheFlag_whenThePassMovesOrEnds() {
        let clock = Clock()
        let engine = Self.engine(clock)
        engine.enterStage(.pulling)
        clock.now += threshold
        engine.checkForStall()
        XCTAssertTrue(engine.isStalled)
        engine.noteSyncProgress()                      // mbsync reports a message
        XCTAssertFalse(engine.isStalled, "progress means it was slow, not stuck")

        clock.now += threshold
        engine.checkForStall()
        XCTAssertTrue(engine.isStalled)
        engine.enterStage(.indexing)
        XCTAssertFalse(engine.isStalled, "reaching the next stage clears it")

        clock.now += threshold
        engine.checkForStall()
        XCTAssertTrue(engine.isStalled)
        engine.endPass()
        XCTAssertFalse(engine.isStalled, "…and so does the pass ending")
    }

    func test_engine_idleBetweenPasses_neverStalls_evenAfterALateProgressTick() {
        let clock = Clock()
        let engine = Self.engine(clock)
        engine.enterStage(.pulling)
        engine.endPass()
        engine.noteSyncProgress()                      // the tick that hopped actors too late
        clock.now += threshold * 10                    // a long quiet gap before the next timer fire
        engine.checkForStall()
        XCTAssertFalse(engine.isStalled, "no pass in flight = nothing to be stuck")
    }

    func test_engine_noOpPasses_leaveItHealthy() async {
        let clock = Clock()
        let engine = Self.engine(clock)
        _ = await engine.sync().value
        clock.now += threshold * 2
        _ = await engine.sync().value
        XCTAssertFalse(engine.isStalled)
    }
}
