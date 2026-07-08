import XCTest
@testable import Vireo

/// The admission-control actor behind NotmuchClient's lanes: background work
/// must park while interactive work is in flight, and proceed when idle.
final class InteractiveGateTests: XCTestCase {

    private actor OrderBox {
        private(set) var values: [String] = []
        func append(_ s: String) { values.append(s) }
    }

    func test_backgroundParksUntilInteractiveFinishes() async {
        let gate = InteractiveGate()
        let order = OrderBox()
        await gate.beginInteractive()

        let background = Task {
            await gate.waitUntilInteractiveIdle()
            await order.append("background")
        }
        // Give the background task time to park — it must NOT run yet.
        try? await Task.sleep(nanoseconds: 100_000_000)
        await order.append("interactive-done")
        await gate.endInteractive()
        await background.value

        let seq = await order.values
        XCTAssertEqual(seq, ["interactive-done", "background"])
    }

    func test_backgroundProceedsImmediatelyWhenIdle() async {
        let gate = InteractiveGate()
        // Must not hang: no interactive work in flight.
        await gate.waitUntilInteractiveIdle()
        let parked = await gate.parkedCount
        XCTAssertEqual(parked, 0)
    }

    func test_reentersParkWhileInteractiveStillRunning() async {
        let gate = InteractiveGate()
        await gate.beginInteractive()
        await gate.beginInteractive()      // two interactive calls in flight
        let background = Task { await gate.waitUntilInteractiveIdle() }
        try? await Task.sleep(nanoseconds: 50_000_000)
        await gate.endInteractive()        // one still running — stay parked
        try? await Task.sleep(nanoseconds: 50_000_000)
        let stillInFlight = await gate.inFlightCount
        XCTAssertEqual(stillInFlight, 1)
        await gate.endInteractive()        // now idle — background releases
        await background.value
    }
}
