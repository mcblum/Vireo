import Foundation
import os
import XCTest
@testable import Vireo

/// The main-thread budget harness (#16): run an operation in-process while
/// the production stall detector — `MainThreadWatchdog.Monitor`, the same
/// object behind `main thread: STALLED ~Nms` — heartbeats the main queue from
/// a background thread, and report the LONGEST stretch the main thread was
/// blocked.
///
/// That number is what a user feels and what the field telemetry counts, so
/// it is the right budget for "does this path stall": an operation that
/// awaits work on other actors spends those awaits with the main queue free,
/// and only its main-actor segments register. Wall time is reported too.
///
/// Mechanics: beats every `beatInterval` with the Monitor's threshold at 0,
/// so every beat reports how late it landed. A beat sent while main is busy
/// lands when main frees up, so the measured block can under-read a real one
/// by at most one beat interval (and 1 ms of truncation) — never over-read.
@MainActor
enum MainThreadBudget {

    struct Report: CustomStringConvertible {
        let longestBlockMs: Int
        let wallMs: Int
        let beats: Int
        var description: String { "wall \(wallMs) ms, longest main-thread block \(longestBlockMs) ms (\(beats) beats)" }
    }

    /// Thread-safe running maximum + beat count, written by the heartbeat thread.
    private final class Recorder: @unchecked Sendable {
        private let state = OSAllocatedUnfairLock(initialState: (max: 0, beats: 0, stop: false))
        func record(_ ms: Int) { state.withLock { $0.max = Swift.max($0.max, ms) } }
        func beat() { state.withLock { $0.beats += 1 } }
        var snapshot: (max: Int, beats: Int) { state.withLock { ($0.max, $0.beats) } }
        var shouldStop: Bool { state.withLock { $0.stop } }
        func stop() { state.withLock { $0.stop = true } }
        func reset() { state.withLock { $0.max = 0; $0.beats = 0 } }
    }

    /// Settle time after the operation: lets the last in-flight beat land.
    private static let settle: Duration = .milliseconds(15)

    /// The hosted app is still finishing launch work on main when the first
    /// test of a run starts (seen: a ~150 ms block ~200 ms in), and that
    /// would be charged to the operation. Before the clock starts, wait
    /// (bounded) for consecutive quiet windows with no block over `quietMs`
    /// — several on the first measurement of the process, one after that.
    private static let quietMs = 10
    private static let quietWindow: Duration = .milliseconds(100)
    private static let quietTimeout: Duration = .seconds(8)
    private static var hostSettled = false

    private static func waitForQuietMain(_ recorder: Recorder) async {
        let needed = hostSettled ? 1 : 10
        hostSettled = true
        let clock = ContinuousClock()
        let deadline = clock.now + quietTimeout
        var quiet = 0
        repeat {
            recorder.reset()
            try? await Task.sleep(for: quietWindow)
            let (longest, beats) = recorder.snapshot
            quiet = beats > 0 && longest <= quietMs ? quiet + 1 : 0
            if quiet >= needed { return }
        } while clock.now < deadline
    }

    static func measure(beatInterval: TimeInterval = 0.002,
                        _ operation: @MainActor () async throws -> Void) async rethrows -> Report {
        let recorder = Recorder()
        let monitor = MainThreadWatchdog.Monitor(
            clock: AwakeUptimeClock(),
            sleepEpoch: { 0 },
            hopToMain: { DispatchQueue.main.async(execute: $0) },
            lastOperation: { "" },
            onStall: { ms, _ in recorder.record(ms) },
            threshold: 0)
        let exitSignal = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(initialState: nil)
        let thread = Thread {
            while !recorder.shouldStop {
                monitor.beat()
                recorder.beat()
                Thread.sleep(forTimeInterval: beatInterval)
            }
            exitSignal.withLock { $0 }?.resume()
        }
        thread.name = "vireo.perf-budget-heartbeat"
        thread.start()
        await waitForQuietMain(recorder)
        recorder.reset()   // only blocks that overlap the operation count
        let clock = ContinuousClock()
        let start = clock.now
        try await operation()
        let wall = clock.now - start
        try? await Task.sleep(for: settle)
        let (longest, beats) = recorder.snapshot
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            exitSignal.withLock { $0 = done }
            recorder.stop()
        }
        return Report(longestBlockMs: longest, wallMs: wall.milliseconds, beats: beats)
    }
}

/// One perf test's budget, stated in ONE constant per test with a comment
/// giving the measured baseline, the date, and the factor applied. Budgets
/// are deliberately generous (baseline × ~3): this tier is non-gating, and
/// it exists to catch a path getting several times worse — not 10% noise.
struct PerfBudget {
    let mainThreadMs: Int
    let wallMs: Int?
}

extension XCTestCase {
    func assertWithinBudget(_ report: MainThreadBudget.Report, _ label: String, _ budget: PerfBudget,
                            file: StaticString = #filePath, line: UInt = #line) {
        assertWithinBudget(report, label, mainThreadMs: budget.mainThreadMs, wallMs: budget.wallMs,
                           file: file, line: line)
    }

    /// Print the perf line (grep `[perf]` in the test log) and fail when the
    /// main thread was blocked longer than `mainThreadMs`, or the whole
    /// operation took longer than `wallMs`.
    func assertWithinBudget(_ report: MainThreadBudget.Report, _ label: String,
                            mainThreadMs: Int, wallMs: Int? = nil,
                            file: StaticString = #filePath, line: UInt = #line) {
        let wallBudget = wallMs.map { ", wall budget \($0) ms" } ?? ""
        print("[perf] \(label): \(report) — main-thread budget \(mainThreadMs) ms\(wallBudget)")
        XCTAssertGreaterThan(report.beats, 0, "\(label): the heartbeat never ran", file: file, line: line)
        XCTAssertLessThanOrEqual(report.longestBlockMs, mainThreadMs,
                                 "\(label): main thread blocked \(report.longestBlockMs) ms "
                                 + "(budget \(mainThreadMs) ms)", file: file, line: line)
        if let wallMs {
            XCTAssertLessThanOrEqual(report.wallMs, wallMs,
                                     "\(label): took \(report.wallMs) ms (budget \(wallMs) ms)",
                                     file: file, line: line)
        }
    }

    /// Median wall time of `iterations` runs of a synchronous block, in ms —
    /// the explicit-timing companion to `measure(metrics:)` for paths whose
    /// budget must be ASSERTED (XCTest baselines live in the local xcresult,
    /// not in the repo, so they cannot gate on another machine).
    func medianMs(iterations: Int = 5, _ block: () throws -> Void) rethrows -> Int {
        let clock = ContinuousClock()
        var samples: [Duration] = []
        for _ in 0..<iterations {
            let start = clock.now
            try block()
            samples.append(clock.now - start)
        }
        return samples.sorted()[samples.count / 2].milliseconds
    }
}

extension Duration {
    var milliseconds: Int {
        Int(components.seconds) * 1000 + Int(components.attoseconds / 1_000_000_000_000_000)
    }
}
