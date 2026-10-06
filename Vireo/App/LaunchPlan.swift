import Foundation

/// What this process may start, decided ONCE from the SingleInstanceLock
/// outcome before anything with a side effect runs (see `VireoLauncher`).
///
/// Two Vireo processes on one mail store corrupt it (ARCHITECTURE.md ▸ One
/// process per mail store). The refusal used to happen in
/// `applicationDidFinishLaunching` — AFTER `VireoApp.init` had already started
/// telemetry and built an `AppState`, whose init loads and re-saves config,
/// touches the notmuch index and binds the MCP listener. Field log 2026-10-05:
/// "refusing to run", then "mcp: listening on 127.0.0.1:8765" from the same
/// launch. Every start-up with a side effect now asks this plan first, and a
/// refused process never builds the app at all.
///
/// Pure value; `LaunchPlanTests` pins the decision table.
struct LaunchPlan: Equatable {
    enum Role: Equatable {
        /// Owns the mail store: the real app, everything runs.
        case owner
        /// XCTest's host process (`xcodebuild test` launches the app to host
        /// the bundle). It must run so the tests can — even beside a running
        /// Vireo, which is why it is exempt from the refusal — but it is a
        /// scaffold: it must not sync, bind the user's MCP port, or report
        /// crashes from test runs. Its app state is a scratch profile the
        /// launcher installs before anything reads it (`TestHostIsolation`),
        /// or the harness's `VIREO_DATA_DIR`.
        case testHost
        /// Another Vireo owns the store: explain, quit, start nothing.
        case refused
    }

    let role: Role
    /// The test host's lock outcome — only reported in the launch log line.
    let lockAcquired: Bool

    static func decide(lockAcquired: Bool, isTestHost: Bool) -> LaunchPlan {
        if isTestHost { return LaunchPlan(role: .testHost, lockAcquired: lockAcquired) }
        return LaunchPlan(role: lockAcquired ? .owner : .refused, lockAcquired: lockAcquired)
    }

    /// Build the SwiftUI app at all (scenes, AppState, app delegate, Sparkle).
    var runsApp: Bool { role != .refused }
    /// Crash/error reporting (Telemetry.startIfEnabled).
    var startsTelemetry: Bool { role == .owner }
    /// The main-thread stall tripwire — log-only, so the test host keeps it.
    var startsWatchdog: Bool { role != .refused }
    /// The launch-time MCP listener kick (AppState.loadConfig).
    var startsMCPListener: Bool { role == .owner }
    /// Sync, IMAP IDLE, the Dock badge, draft/reminder/workflow timers —
    /// everything `AppState.startAutoSync` arms.
    var startsBackgroundWork: Bool { role == .owner }
    /// Hold launch work the first paint doesn't need (sync, IDLE, MCP bind,
    /// contacts warm start, label index) until the first list page is on
    /// screen (`FirstPaintGate`, #24). Only the owner has a first paint to
    /// protect; everywhere else the work runs at once, as it always did.
    var defersLaunchWork: Bool { role == .owner }

    /// The plan this process is running under. Set by `VireoLauncher` before
    /// anything else; defaults to the start-nothing plan so code that somehow
    /// runs before the launcher fails safe rather than syncing.
    static var current = LaunchPlan(role: .refused, lockAcquired: false)

    static var isTestHostProcess: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }
}

/// Launch-phase log lines. Every one carries the process id, because the
/// lines that matter here come from TWO processes interleaving in one log
/// (the owner and the copy it refuses) — without a pid there is no telling
/// which process said what.
enum LaunchLog {
    static var currentPID: Int32 { ProcessInfo.processInfo.processIdentifier }

    static func pidTag(_ pid: Int32) -> String { "[pid \(pid)]" }

    static func refused(pid: Int32 = currentPID) -> String {
        "\(pidTag(pid)) launch: another Vireo owns this mail store — refusing to run"
    }

    static func yielded(to owner: Int32, pid: Int32 = currentPID) -> String {
        "\(pidTag(pid)) launch: yielded to the running Vireo \(pidTag(owner))"
    }

    static func testHost(lockAcquired: Bool, pid: Int32 = currentPID) -> String {
        let beside = lockAcquired ? "" : " beside a running Vireo"
        return "\(pidTag(pid)) launch: test host\(beside) — no sync, MCP or telemetry"
    }

    static func launched(version: String, pid: Int32 = currentPID) -> String {
        "\(pidTag(pid)) Vireo \(version) launched"
    }

    /// The main run loop serviced its queue for the first time — the cold
    /// start (dyld, app + AppState init, the window and the first SwiftUI
    /// render), which the stall watchdog's first beat used to report as a
    /// `STALLED` line (#24).
    static func runLoopUp(atMs: Int?, firstBeatMs: Int, pid: Int32 = currentPID) -> String {
        let at = atMs.map { " at \($0)ms" } ?? ""
        return "\(pidTag(pid)) launch: run loop up\(at) (main thread busy ~\(firstBeatMs)ms before it)"
    }

    /// The frame holding the first list page was committed; the work held
    /// for it (`FirstPaintGate`) starts now.
    static func firstPaint(atMs: Int?, heldTasks: Int, pid: Int32 = currentPID) -> String {
        let at = atMs.map { " at \($0)ms" } ?? ""
        return "\(pidTag(pid)) launch: first page on screen\(at) — starting \(heldTasks) held launch task(s)"
    }

    /// Milliseconds since this process started (kernel start time), or nil
    /// if the kernel won't say. Launch lines only.
    static func millisecondsSinceProcessStart() -> Int? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, currentPID]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0 else { return nil }
        let start = info.kp_proc.p_un.__p_starttime
        let started = Double(start.tv_sec) + Double(start.tv_usec) / 1_000_000
        return Int((Date().timeIntervalSince1970 - started) * 1000)
    }
}
