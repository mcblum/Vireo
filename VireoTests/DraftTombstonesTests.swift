import XCTest
@testable import Vireo

/// The discarded-drafts ledger (DraftTombstones): a discard must survive a
/// failed server delete — the tombstone persists across relaunch, guards
/// re-saves, and only the age-out backstop (or an explicit remove after a
/// clean reconcile pass) retires it. Hermetic via `supportDirectoryOverride`.
final class DraftTombstonesTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("draft-tombstones-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        BundledTools.supportDirectoryOverride = tempRoot
    }

    override func tearDownWithError() throws {
        BundledTools.supportDirectoryOverride = nil
        try? FileManager.default.removeItem(at: tempRoot)
    }

    func testAddThenContains() {
        let store = DraftTombstones()
        XCTAssertFalse(store.contains("draft-A@vireo.local"))
        store.add(messageID: "draft-A@vireo.local", accountAddress: "matt@example.com")
        XCTAssertTrue(store.contains("draft-A@vireo.local"))
        XCTAssertFalse(store.contains("draft-B@vireo.local"))
    }

    func testEntriesCarryTheAccount() {
        let store = DraftTombstones()
        store.add(messageID: "draft-A@vireo.local", accountAddress: "matt@example.com")
        store.add(messageID: "foreign-original@gmail.com", accountAddress: nil)
        let entries = store.all()
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries.first { $0.messageID == "draft-A@vireo.local" }?.accountAddress,
                       "matt@example.com")
        XCTAssertNil(entries.first { $0.messageID == "foreign-original@gmail.com" }?.accountAddress)
    }

    func testAddIsIdempotentPerMessageID() {
        let store = DraftTombstones()
        store.add(messageID: "draft-A@vireo.local", accountAddress: "matt@example.com")
        store.add(messageID: "draft-A@vireo.local", accountAddress: "other@example.com")
        XCTAssertEqual(store.all().count, 1)
        // First write wins — the discard that created the tombstone named the owner.
        XCTAssertEqual(store.all().first?.accountAddress, "matt@example.com")
    }

    func testRemoveRetiresOnlyThatEntry() {
        let store = DraftTombstones()
        store.add(messageID: "draft-A@vireo.local", accountAddress: nil)
        store.add(messageID: "draft-B@vireo.local", accountAddress: nil)
        store.remove(messageID: "draft-A@vireo.local")
        XCTAssertFalse(store.contains("draft-A@vireo.local"))
        XCTAssertTrue(store.contains("draft-B@vireo.local"))
    }

    func testPersistsAcrossInstances() {
        DraftTombstones().add(messageID: "draft-A@vireo.local", accountAddress: "matt@example.com")
        // A fresh instance (≈ relaunch) reads the same ledger — a discard
        // issued during an outage must survive quit before the retry lands.
        XCTAssertTrue(DraftTombstones().contains("draft-A@vireo.local"))
    }

    func testPruneAgesOutOldEntries() {
        let now = Date()
        let fresh = DraftTombstones.Entry(messageID: "fresh", accountAddress: nil,
                                          discardedAt: now.addingTimeInterval(-3600))
        let stale = DraftTombstones.Entry(messageID: "stale", accountAddress: nil,
                                          discardedAt: now.addingTimeInterval(-DraftTombstones.maxAge - 1))
        let atEdge = DraftTombstones.Entry(messageID: "edge", accountAddress: nil,
                                           discardedAt: now.addingTimeInterval(-DraftTombstones.maxAge + 60))
        let live = DraftTombstones.pruned([fresh, stale, atEdge], now: now)
        XCTAssertEqual(live.map(\.messageID), ["fresh", "edge"])
    }

    func testAllPrunesOnRead() {
        let store = DraftTombstones()
        store.add(messageID: "old", accountAddress: nil,
                  now: Date().addingTimeInterval(-DraftTombstones.maxAge - 3600))
        store.add(messageID: "new", accountAddress: nil)
        XCTAssertEqual(store.all().map(\.messageID), ["new"])
        XCTAssertFalse(store.contains("old"))
    }

    func testEmptyLedgerRemovesTheFile() {
        let store = DraftTombstones()
        store.add(messageID: "draft-A@vireo.local", accountAddress: nil)
        store.remove(messageID: "draft-A@vireo.local")
        let file = tempRoot.appendingPathComponent("Drafts/tombstones.json")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(store.all(), [])
    }

    func testCorruptFileReadsAsEmpty() throws {
        let dir = tempRoot.appendingPathComponent("Drafts")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: dir.appendingPathComponent("tombstones.json"))
        XCTAssertEqual(DraftTombstones().all(), [])
        // …and stays writable after.
        let store = DraftTombstones()
        store.add(messageID: "draft-A@vireo.local", accountAddress: nil)
        XCTAssertTrue(store.contains("draft-A@vireo.local"))
    }
}
