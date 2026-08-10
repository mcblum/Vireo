import XCTest
@testable import Vireo

/// The SQLite correction store: the replace-per-(sender, subject) rule, the
/// 200-newest cap, persistence across reopen, the legacy config.json import,
/// and clear. Every store opens in its own temp directory — no support-dir
/// contact, no shared state between tests.
final class CorrectionStoreTests: XCTestCase {

    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("correction-store-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func correction(sender: String = "a@x.com", subject: String = "Hi",
                            isSpam: Bool = true, reason: String? = nil,
                            date: Date = Date(timeIntervalSince1970: 1_000)) -> AssistantCorrection {
        AssistantCorrection(sender: sender, domain: "x.com", isSpam: isSpam,
                            subject: subject, reason: reason, date: date)
    }

    func testRecordAndReadBack() {
        let store = CorrectionStore(directory: dir)
        store.record(correction(reason: "own infra"))
        let all = store.all()
        XCTAssertEqual(all.count, 1)
        XCTAssertEqual(all.first?.sender, "a@x.com")
        XCTAssertEqual(all.first?.reason, "own infra")
        XCTAssertEqual(all.first?.isSpam, true)
        XCTAssertEqual(store.count, 1)
    }

    func testRecorrectionReplacesInsteadOfContradicting() {
        let store = CorrectionStore(directory: dir)
        store.record(correction(isSpam: true))
        store.record(correction(isSpam: false, date: Date(timeIntervalSince1970: 2_000)))
        let all = store.all()
        XCTAssertEqual(all.count, 1)
        XCTAssertEqual(all.first?.isSpam, false)
    }

    func testCapKeepsTheNewestTwoHundred() {
        let store = CorrectionStore(directory: dir)
        for i in 0..<230 {
            store.record(correction(sender: "s\(i)@x.com", subject: "m\(i)",
                                    date: Date(timeIntervalSince1970: Double(i))))
        }
        let all = store.all()
        XCTAssertEqual(all.count, 200)
        // The oldest 30 fell off; the newest survived.
        XCTAssertFalse(all.contains { $0.sender == "s0@x.com" })
        XCTAssertTrue(all.contains { $0.sender == "s229@x.com" })
    }

    func testPersistsAcrossReopen() {
        CorrectionStore(directory: dir).record(correction())
        let reopened = CorrectionStore(directory: dir)
        XCTAssertEqual(reopened.all().count, 1)
    }

    func testLegacyImportCarriesBothShapes() {
        let store = CorrectionStore(directory: dir)
        store.importLegacy(free: ["never flag my own domain", ""],
                           structured: [correction()])
        XCTAssertEqual(store.freeTexts(), ["never flag my own domain"])   // empties dropped
        XCTAssertEqual(store.all().count, 1)
        XCTAssertEqual(store.count, 2)
        // Re-import (the crash-between-import-and-config-zero case) dedupes
        // structured rulings via the replace rule.
        store.importLegacy(free: [], structured: [correction()])
        XCTAssertEqual(store.all().count, 1)
    }

    func testClearEmptiesBothTables() {
        let store = CorrectionStore(directory: dir)
        store.importLegacy(free: ["x"], structured: [correction()])
        store.clear()
        XCTAssertEqual(store.count, 0)
        XCTAssertTrue(store.all().isEmpty)
        XCTAssertTrue(store.freeTexts().isEmpty)
    }
}
