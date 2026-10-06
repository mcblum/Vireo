import XCTest
@testable import Vireo

/// The harness itself: it must SEE a main-thread block, and must NOT count
/// work the operation awaits off the main actor. Both directions are robust
/// to a loaded machine (load can only lengthen the first, and the second
/// has a wide margin), but they are still timing tests, so they live in this
/// non-gating tier with the rest.
@MainActor
final class PerfBudgetHarnessTests: XCTestCase {

    private static let blockMs = 150

    func test_harness_seesADeliberateMainThreadBlock() async {
        let report = await MainThreadBudget.measure {
            Thread.sleep(forTimeInterval: Double(Self.blockMs) / 1000)
        }
        print("[perf] harness self-check (main blocked \(Self.blockMs) ms): \(report)")
        XCTAssertGreaterThanOrEqual(report.longestBlockMs, Self.blockMs - 20)
    }

    func test_harness_ignoresWorkAwaitedOffMain() async {
        let report = await MainThreadBudget.measure {
            await Task.detached { Thread.sleep(forTimeInterval: Double(Self.blockMs) / 1000) }.value
        }
        print("[perf] harness self-check (\(Self.blockMs) ms awaited off main): \(report)")
        XCTAssertGreaterThanOrEqual(report.wallMs, Self.blockMs - 20)
        XCTAssertLessThan(report.longestBlockMs, Self.blockMs / 2,
                          "time spent awaiting another executor is not a main-thread block")
    }
}
