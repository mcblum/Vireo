import XCTest
@testable import Vireo

/// A second Vireo on one mail store is the documented corruption case
/// (ARCHITECTURE.md ▸ One process per mail store). Field log 2026-10-05: a
/// launch logged "refusing to run" and then started telemetry and the MCP
/// listener anyway, because the refusal came after AppState was built. These
/// pin the gate that now decides first, and the launch-line pid format.
final class LaunchPlanTests: XCTestCase {

    // MARK: - Decision table

    func test_decide_lockAcquired_notTestHost_isOwner_startsEverything() {
        let plan = LaunchPlan.decide(lockAcquired: true, isTestHost: false)
        XCTAssertEqual(plan.role, .owner)
        XCTAssertTrue(plan.runsApp)
        XCTAssertTrue(plan.startsTelemetry)
        XCTAssertTrue(plan.startsWatchdog)
        XCTAssertTrue(plan.startsMCPListener)
        XCTAssertTrue(plan.startsBackgroundWork)
        XCTAssertTrue(plan.defersLaunchWork)
    }

    func test_decide_lockRefused_notTestHost_isRefused_startsNothing() {
        let plan = LaunchPlan.decide(lockAcquired: false, isTestHost: false)
        XCTAssertEqual(plan.role, .refused)
        XCTAssertFalse(plan.runsApp)
        XCTAssertFalse(plan.startsTelemetry)
        XCTAssertFalse(plan.startsWatchdog)
        XCTAssertFalse(plan.startsMCPListener)
        XCTAssertFalse(plan.startsBackgroundWork)
        XCTAssertFalse(plan.defersLaunchWork)
    }

    /// The test host must run (or `xcodebuild test` dies whenever the real
    /// app is open) — but as a scaffold, whatever the lock said.
    func test_decide_testHost_runsAppWithoutSideEffects_eitherLockOutcome() {
        for lock in [true, false] {
            let plan = LaunchPlan.decide(lockAcquired: lock, isTestHost: true)
            XCTAssertEqual(plan.role, .testHost, "lock=\(lock)")
            XCTAssertTrue(plan.runsApp, "lock=\(lock)")
            XCTAssertTrue(plan.startsWatchdog, "lock=\(lock)")
            XCTAssertFalse(plan.startsTelemetry, "lock=\(lock)")
            XCTAssertFalse(plan.startsMCPListener, "lock=\(lock)")
            XCTAssertFalse(plan.startsBackgroundWork, "lock=\(lock)")
            // No first paint to protect: a test's AppState() runs its launch work at once.
            XCTAssertFalse(plan.defersLaunchWork, "lock=\(lock)")
        }
    }

    /// Code that somehow runs before the launcher must fail safe.
    func test_defaultPlan_startsNothing() {
        let fallback = LaunchPlan(role: .refused, lockAcquired: false)
        XCTAssertFalse(fallback.runsApp)
        XCTAssertFalse(fallback.startsMCPListener)
        XCTAssertFalse(fallback.startsBackgroundWork)
    }

    /// The live wiring: this test bundle is hosted by the real app, which went
    /// through `VireoLauncher.main` — so the process plan must say test host.
    func test_hostProcess_ranTheLauncher_asTestHost() {
        XCTAssertTrue(LaunchPlan.isTestHostProcess)
        XCTAssertEqual(LaunchPlan.current.role, .testHost)
    }

    // MARK: - Sequence

    private final class Recorder {
        var calls: [String] = []
        var logs: [(String, Bool)] = []

        var steps: LaunchSequence.Steps {
            LaunchSequence.Steps(
                log: { [unowned self] in self.logs.append(($0, $1)) },
                refuse: { [unowned self] in self.calls.append("refuse") },
                enforceOverlayScrollers: { [unowned self] in self.calls.append("scrollers") },
                startTelemetry: { [unowned self] in self.calls.append("telemetry") },
                startWatchdog: { [unowned self] in self.calls.append("watchdog") },
                runApp: { [unowned self] in self.calls.append("app") })
        }
    }

    /// The refused process reaches NOTHING but the refusal: no app (so no
    /// AppState → no MCP listener, sync, IDLE, timers, workflows, notmuch),
    /// no telemetry, no watchdog, not even the defaults write.
    func test_refusedSequence_onlyRefuses_andLogsAWarningWithThePID() {
        let r = Recorder()
        LaunchSequence.run(.decide(lockAcquired: false, isTestHost: false), steps: r.steps)
        XCTAssertEqual(r.calls, ["refuse"])
        XCTAssertEqual(r.logs.count, 1)
        XCTAssertEqual(r.logs.first?.1, true, "the refusal is a warning")
        XCTAssertEqual(r.logs.first?.0, LaunchLog.refused())
    }

    /// Telemetry before the app (so a crash in AppState.init is caught).
    func test_ownerSequence_startsTelemetryAndWatchdog_beforeTheApp() {
        let r = Recorder()
        LaunchSequence.run(.decide(lockAcquired: true, isTestHost: false), steps: r.steps)
        XCTAssertEqual(r.calls, ["scrollers", "telemetry", "watchdog", "app"])
        XCTAssertTrue(r.logs.isEmpty, "the owner's launch line is written once the app finishes launching")
    }

    func test_testHostSequence_skipsTelemetry_andSaysSo() {
        let r = Recorder()
        LaunchSequence.run(.decide(lockAcquired: false, isTestHost: true), steps: r.steps)
        XCTAssertEqual(r.calls, ["scrollers", "watchdog", "app"])
        XCTAssertEqual(r.logs.map(\.0), [LaunchLog.testHost(lockAcquired: false)])
        XCTAssertEqual(r.logs.first?.1, false)
    }

    // MARK: - The hosted AppState honours the plan

    /// The 2026-10-05 symptom itself: a config with MCP enabled must not bind
    /// a listener in a process whose plan says no. Isolated by the test
    /// observer's scratch profile; a port nobody uses, so a regression can't
    /// collide with the developer's running app.
    @MainActor
    func test_appState_inTestHost_doesNotBindMCP_evenWhenConfigEnablesIt() {
        XCTAssertFalse(LaunchPlan.current.startsMCPListener)
        var cfg = MailConfig(servers: [], accounts: [])
        cfg.mcp = MCPConfig(enabled: true, port: 58_765)
        ConfigFile.save(cfg)

        let state = AppState()
        defer { state.mcpServer.stop() }

        XCTAssertTrue(state.mcpConfig.enabled, "the scratch config was loaded")
        XCTAssertFalse(state.mcpServer.isRunning)
    }

    // MARK: - PID in the launch lines

    func test_launchLines_carryThePID_inOneFormat() {
        XCTAssertEqual(LaunchLog.pidTag(7425), "[pid 7425]")
        XCTAssertEqual(LaunchLog.refused(pid: 812),
                       "[pid 812] launch: another Vireo owns this mail store — refusing to run")
        XCTAssertEqual(LaunchLog.launched(version: "0.0.87", pid: 7425),
                       "[pid 7425] Vireo 0.0.87 launched")
        XCTAssertEqual(LaunchLog.yielded(to: 7425, pid: 812),
                       "[pid 812] launch: yielded to the running Vireo [pid 7425]")
        XCTAssertEqual(LaunchLog.testHost(lockAcquired: false, pid: 9),
                       "[pid 9] launch: test host beside a running Vireo — no sync, MCP or telemetry")
        XCTAssertEqual(LaunchLog.testHost(lockAcquired: true, pid: 9),
                       "[pid 9] launch: test host — no sync, MCP or telemetry")
    }

    func test_launchLines_defaultToThisProcessPID() {
        let tag = "[pid \(ProcessInfo.processInfo.processIdentifier)]"
        XCTAssertTrue(LaunchLog.refused().hasPrefix(tag))
        XCTAssertTrue(LaunchLog.launched(version: "x").hasPrefix(tag))
    }
}
