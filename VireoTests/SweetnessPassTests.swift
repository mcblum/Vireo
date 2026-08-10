import XCTest
import SwiftUI
@testable import Vireo

/// The 0.0.57 sweetness pass's logic seams. The motion itself is dogfooded
/// (taste-critical); what's pinned here is the interaction-gating machinery —
/// the part that must never let a re-render replay a gesture's animation —
/// and the booking toast's lifecycle.
@MainActor
final class SweetnessPassTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("sweetness-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        BundledTools.supportDirectoryOverride = tempRoot
        // Existing-install shape — a bare AppState must never load real config.
        try Data(#"{"servers": [], "accounts": []}"#.utf8)
            .write(to: tempRoot.appendingPathComponent("config.json"))
    }

    override func tearDownWithError() throws {
        BundledTools.supportDirectoryOverride = nil
        try? FileManager.default.removeItem(at: tempRoot)
    }

    // MARK: - PopLedger (the interaction gate)

    func test_popLedger_consumesExactlyOnce() {
        let ledger = PopLedger()
        ledger.stageFlags(["t1", "t2"])
        XCTAssertTrue(ledger.consumeFlag("t1"), "a staged id pops once")
        XCTAssertFalse(ledger.consumeFlag("t1"),
                       "a second rebuild of the same row must NOT pop again")
        XCTAssertFalse(ledger.consumeFlag("t3"), "an unstaged id never pops")
        XCTAssertTrue(ledger.consumeFlag("t2"))
    }

    func test_popLedger_flagAndReminderAreSeparate() {
        let ledger = PopLedger()
        ledger.stageFlags(["x"])
        XCTAssertFalse(ledger.consumeReminder("x"),
                       "flagging a row must not make its bell pop")
        XCTAssertTrue(ledger.consumeFlag("x"))
    }

    func test_popLedger_stagedIDsExpire() async throws {
        let ledger = PopLedger()
        ledger.stageFlags(["late"], ttl: 0.3)   // injectable TTL — production default is 5s
        try await Task.sleep(for: .seconds(0.8))
        XCTAssertFalse(ledger.consumeFlag("late"),
                       "an off-screen flag must not pop on an unrelated scroll minutes later")
    }

    // MARK: - CheckmarkDraw geometry

    func test_checkShape_isOneStrokeInsideItsRect() {
        let rect = CGRect(x: 0, y: 0, width: 100, height: 100)
        let path = CheckmarkDraw.CheckShape().path(in: rect)
        XCTAssertFalse(path.isEmpty)
        XCTAssertTrue(rect.insetBy(dx: -1, dy: -1).contains(path.boundingRect),
                      "the glyph never draws outside its frame")
        // Trim at 0 draws nothing — the un-drawn state is truly empty.
        XCTAssertTrue(path.trimmedPath(from: 0, to: 0).isEmpty)
    }

    // MARK: - Send Later booking toast lifecycle

    func test_scheduleSend_showsBookingToast_thenAutoDismisses() async throws {
        let state = AppState()
        let draft = ComposeDraft()
        let fire = Date().addingTimeInterval(3600)

        state.scheduleSend(draft, at: fire)

        XCTAssertEqual(state.scheduledToast?.fireDate, fire,
                       "booking is the composer's only confirmation — the toast must show")
        try await Task.sleep(for: .seconds(3))
        XCTAssertNil(state.scheduledToast, "the ceremony auto-dismisses (~2.5s)")
    }

    func test_scheduleSend_freshBookingReplacesLingeringToast() async throws {
        let state = AppState()
        let first = Date().addingTimeInterval(3600)
        let second = Date().addingTimeInterval(7200)

        // Stagger so the FIRST booking's dismiss deadline (t≈2.5s) lands while
        // the SECOND's toast is up but before the second's own deadline
        // (t≈4.0s) — probing at t≈3.2s proves the id check kept the old task
        // from tearing down the newer toast.
        state.scheduleSend(ComposeDraft(), at: first)
        try await Task.sleep(for: .seconds(1.5))
        state.scheduleSend(ComposeDraft(), at: second)
        XCTAssertEqual(state.scheduledToast?.fireDate, second)
        try await Task.sleep(for: .seconds(1.7))
        XCTAssertEqual(state.scheduledToast?.fireDate, second,
                       "an old dismiss task must not tear down a newer booking's toast")
    }
}
