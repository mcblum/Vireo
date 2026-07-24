import SQLite3
import XCTest
@testable import Vireo

/// BACKUPS.md Phase A, Stage 2 — the sidecar's tombstone table + purgatory
/// watermark, in isolation from notmuch (pure SQLite round-trips).
final class VaultStoreTests: XCTestCase {

    private var tempDB: URL!

    override func setUp() {
        super.setUp()
        tempDB = FileManager.default.temporaryDirectory
            .appendingPathComponent("vault-store-tests-\(UUID().uuidString).sqlite")
        VaultStore.databaseURLOverride = tempDB
    }

    override func tearDown() {
        VaultStore.databaseURLOverride = nil
        if let tempDB { try? FileManager.default.removeItem(at: tempDB) }
        super.tearDown()
    }

    // MARK: - Tombstones

    func test_writeThenTombstonedIDs_roundTrips() async throws {
        let store = VaultStore()
        try await store.writeTombstones(["a@x", "b@x"], reason: "emptied folder “Trash”")
        let found = try await store.tombstonedIDs(among: ["a@x", "b@x", "c@x"])
        XCTAssertEqual(found, ["a@x", "b@x"])
    }

    func test_dropTombstones_removesThem() async throws {
        let store = VaultStore()
        try await store.writeTombstones(["a@x"], reason: "test")
        try await store.dropTombstones(["a@x"])
        let found = try await store.tombstonedIDs(among: ["a@x"])
        XCTAssertTrue(found.isEmpty)
    }

    func test_writeTombstones_isUpsert_neverErrors() async throws {
        let store = VaultStore()
        try await store.writeTombstones(["a@x"], reason: "first")
        try await store.writeTombstones(["a@x"], reason: "second")   // must not throw
        let count = try await store.tombstoneCount()
        XCTAssertEqual(count, 1)
    }

    func test_tombstonedIDs_emptyInputIsEmptyOutput() async throws {
        let store = VaultStore()
        let found = try await store.tombstonedIDs(among: [])
        XCTAssertTrue(found.isEmpty)
    }

    // MARK: - Vault-path lookup/purge (tombstone honoring, account deletion)

    func test_vaultPaths_andDeleteVaultRows_forMessageID() async throws {
        let store = VaultStore()
        try await store.recordBatch([
            .init(inode: 1, vaultPath: "/mail/Vault/acct/INBOX/cur/one",
                  messageID: "m@x", contentSHA: "sha1", origFolder: "INBOX",
                  origFilename: "orig1", vaultedAt: Date()),
        ])
        let paths = try await store.vaultPaths(forMessageID: "m@x")
        XCTAssertEqual(paths, ["/mail/Vault/acct/INBOX/cur/one"])

        try await store.deleteVaultRows(forMessageID: "m@x")
        let remaining = try await store.vaultPaths(forMessageID: "m@x")
        let rows = try await store.rowCount()
        XCTAssertTrue(remaining.isEmpty)
        XCTAssertEqual(rows, 0)
    }

    func test_deleteVaultRows_byPrefix_scopesToOneAccount_returnsRemovedPaths() async throws {
        let store = VaultStore()
        try await store.recordBatch([
            .init(inode: 1, vaultPath: "/mail/Vault/acctA/INBOX/cur/one",
                  messageID: "a@x", contentSHA: "sha1", origFolder: "INBOX",
                  origFilename: "one", vaultedAt: Date()),
            .init(inode: 2, vaultPath: "/mail/Vault/acctB/INBOX/cur/two",
                  messageID: "b@x", contentSHA: "sha2", origFolder: "INBOX",
                  origFilename: "two", vaultedAt: Date()),
        ])
        let removed = try await store.deleteVaultRows(vaultPathPrefix: "/mail/Vault/acctA/")
        let rows = try await store.rowCount()
        XCTAssertEqual(removed, ["/mail/Vault/acctA/INBOX/cur/one"])
        XCTAssertEqual(rows, 1, "the other account's row must survive untouched")
    }

    // MARK: - Purgatory watermark

    func test_purgatoryWatermark_nilUntilSet() async throws {
        let store = VaultStore()
        let mark = try await store.purgatoryWatermark()
        XCTAssertNil(mark)
    }

    func test_setPurgatoryWatermark_thenReadBack() async throws {
        let store = VaultStore()
        try await store.setPurgatoryWatermark(dbUUID: "abc-123", lastmod: 42)
        let mark = try await store.purgatoryWatermark()
        XCTAssertEqual(mark?.dbUUID, "abc-123")
        XCTAssertEqual(mark?.lastmod, 42)
    }

    func test_setPurgatoryWatermark_overwritesPreviousValue() async throws {
        let store = VaultStore()
        try await store.setPurgatoryWatermark(dbUUID: "abc-123", lastmod: 42)
        try await store.setPurgatoryWatermark(dbUUID: "abc-123", lastmod: 99)
        let mark = try await store.purgatoryWatermark()
        XCTAssertEqual(mark?.lastmod, 99)
    }

    // MARK: - Restore queue (BACKUPS.md §2.4 — the resumable bulk restore)

    func test_enqueueRestore_thenPendingIDs_roundTrips() async throws {
        let store = VaultStore()
        try await store.enqueueRestore(["a@x", "b@x", "c@x"])
        let pending = try await store.pendingRestoreIDs(limit: 10)
        XCTAssertEqual(Set(pending), ["a@x", "b@x", "c@x"])
        let count = try await store.pendingRestoreCount()
        XCTAssertEqual(count, 3)
    }

    /// The chunk limit is what makes a 100k restore tractable — it must
    /// actually bound the read.
    func test_pendingRestoreIDs_honorsTheChunkLimit() async throws {
        let store = VaultStore()
        try await store.enqueueRestore((0..<10).map { "m\($0)@x" })
        let chunk = try await store.pendingRestoreIDs(limit: 4)
        XCTAssertEqual(chunk.count, 4)
    }

    func test_finishRestore_dropsRows_leavingTheRestPending() async throws {
        let store = VaultStore()
        try await store.enqueueRestore(["a@x", "b@x", "c@x"])
        try await store.finishRestore(["a@x", "b@x"])
        let pending = try await store.pendingRestoreIDs(limit: 10)
        XCTAssertEqual(pending, ["c@x"])
    }

    /// Parked failures must not come back from `pendingRestoreIDs` — otherwise
    /// a message whose vault copy is genuinely gone spins the runner forever.
    func test_markRestoreFailed_parksRows_outOfThePendingSet() async throws {
        let store = VaultStore()
        try await store.enqueueRestore(["a@x", "b@x"])
        try await store.markRestoreFailed(["a@x"], reason: .missingVaultCopy)
        let pending = try await store.pendingRestoreIDs(limit: 10)
        XCTAssertEqual(pending, ["b@x"])
        let failed = try await store.failedRestoreCount()
        XCTAssertEqual(failed, 1)
        let stillPending = try await store.pendingRestoreCount()
        XCTAssertEqual(stillPending, 1)
    }

    /// Clearing failures must NOT take pending work with it: a job can end with
    /// both (Stop pressed after a failure), and the pending half has to survive
    /// to be resumed. Nor may one reason's sweep take the OTHER reason's rows —
    /// orphaned rows outlive the run behind the destination picker.
    func test_clearFailedRestores_isReasonScoped_leavesPendingAndOtherReasonAlone() async throws {
        let store = VaultStore()
        try await store.enqueueRestore(["a@x", "b@x", "c@x"])
        try await store.markRestoreFailed(["a@x"], reason: .missingVaultCopy)
        try await store.markRestoreFailed(["b@x"], reason: .orphanedAccount)
        try await store.clearFailedRestores(reason: .missingVaultCopy)
        let failed = try await store.failedRestoreCount()
        XCTAssertEqual(failed, 1, "the orphaned row must survive the missing-vault sweep")
        let orphaned = try await store.orphanedRestoreIDs()
        XCTAssertEqual(orphaned, ["b@x"])
        let pending = try await store.pendingRestoreIDs(limit: 10)
        XCTAssertEqual(pending, ["c@x"], "pending work must survive a failure sweep")
    }

    func test_enqueueRestore_isIdempotent_andLeavesParkedFailuresParked() async throws {
        let store = VaultStore()
        try await store.enqueueRestore(["a@x"])
        try await store.enqueueRestore(["a@x"])   // must not throw or duplicate
        let count = try await store.pendingRestoreCount()
        XCTAssertEqual(count, 1)

        try await store.markRestoreFailed(["a@x"], reason: .missingVaultCopy)
        try await store.enqueueRestore(["a@x"])
        let pending = try await store.pendingRestoreCount()
        XCTAssertEqual(pending, 0, "re-enqueuing a parked failure must not reopen doomed work")
    }

    /// The restore MODE rides the row: an original-folder restore that
    /// survives a quit must resume as an original-folder restore.
    func test_enqueueRestore_toOriginal_roundTripsTheMode() async throws {
        let store = VaultStore()
        try await store.enqueueRestore(["orig@x"], toOriginal: true)
        try await store.enqueueRestore(["inbox@x"], toOriginal: false)
        let rows = try await store.pendingRestores(limit: 10)
        XCTAssertEqual(rows.first { $0.messageID == "orig@x" }?.toOriginal, true)
        XCTAssertEqual(rows.first { $0.messageID == "inbox@x" }?.toOriginal, false)
        XCTAssertNil(rows.first?.destMaildir, "no destination until the picker assigns one")
    }

    /// The destination picker's storage half: orphaned rows re-queue with the
    /// chosen account and KEEP their own restore mode.
    func test_assignDestinationAndRequeue_unparksOrphaned_keepsMode() async throws {
        let store = VaultStore()
        try await store.enqueueRestore(["o1@x"], toOriginal: true)
        try await store.markRestoreFailed(["o1@x"], reason: .orphanedAccount)
        let pendingWhileParked = try await store.pendingRestoreCount()
        XCTAssertEqual(pendingWhileParked, 0)

        try await store.assignDestinationAndRequeue(["o1@x"], destMaildir: "new-acct")
        let rows = try await store.pendingRestores(limit: 10)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].destMaildir, "new-acct")
        XCTAssertEqual(rows[0].toOriginal, true, "the mode must survive the re-queue")
        let orphaned = try await store.orphanedRestoreIDs()
        XCTAssertTrue(orphaned.isEmpty)
    }

    /// A dev-cycle database created before `to_original`/`dest_maildir`
    /// existed must be widened in place — otherwise every INSERT fails and
    /// the silent `try?` call sites make restore do nothing, quietly.
    func test_restoreQueue_narrowLegacyTable_isMigratedInPlace() async throws {
        // Build the narrow shape directly, as a mid-cycle dev build would have.
        var raw: OpaquePointer?
        XCTAssertEqual(sqlite3_open(tempDB.path, &raw), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(raw, """
            CREATE TABLE restore_queue (
              message_id  TEXT PRIMARY KEY,
              failed      INTEGER NOT NULL DEFAULT 0,
              enqueued_at REAL NOT NULL
            );
            INSERT INTO restore_queue VALUES ('legacy@x', 0, 1.0);
            """, nil, nil, nil), SQLITE_OK)
        sqlite3_close(raw)

        let store = VaultStore()
        try await store.enqueueRestore(["fresh@x"], toOriginal: true)   // needs the new columns
        let rows = try await store.pendingRestores(limit: 10)
        XCTAssertEqual(Set(rows.map(\.messageID)), ["legacy@x", "fresh@x"])
        XCTAssertEqual(rows.first { $0.messageID == "legacy@x" }?.toOriginal, false,
                       "legacy rows default to the inbox mode")
    }

    // MARK: - orig_folder lookup (the restore-to-original read path)

    func test_origFolders_returnsRecordedFolderPerMessage() async throws {
        let store = VaultStore()
        try await store.recordBatch([
            .init(inode: 1, vaultPath: "/v/a1", messageID: "m1@x", contentSHA: "s1",
                  origFolder: "Archive", origFilename: "f1", vaultedAt: Date()),
            .init(inode: 2, vaultPath: "/v/a2", messageID: "m2@x", contentSHA: "s2",
                  origFolder: "Lists/News", origFilename: "f2", vaultedAt: Date()),
        ])
        let folders = try await store.origFolders(forMessageIDs: ["m1@x", "m2@x", "missing@x"])
        XCTAssertEqual(folders["m1@x"], "Archive")
        XCTAssertEqual(folders["m2@x"], "Lists/News")
        XCTAssertNil(folders["missing@x"], "unknown ids are absent — the caller falls back to INBOX")
    }
}
