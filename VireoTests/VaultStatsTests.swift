import XCTest
@testable import Vireo

/// BACKUPS.md §2.5 — the Settings ▸ Backups stats helper. Logic-level: no
/// `AppState` construction, no live `notmuch` binary invocation (that would
/// mean touching real config the way TESTING.md warns against for anything
/// beyond the scratch-maildir tier). `realBytesOnDisk`/`messageCount` are
/// pure/DB-only and testable directly; the Purgatory query's shape is pinned
/// as a string, not by actually running it.
final class VaultStatsTests: XCTestCase {

    private var tempDB: URL!
    private var tempRoot: URL!

    override func setUp() {
        super.setUp()
        tempDB = FileManager.default.temporaryDirectory
            .appendingPathComponent("vault-stats-tests-\(UUID().uuidString).sqlite")
        VaultStore.databaseURLOverride = tempDB
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("vault-stats-fixture-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDown() {
        VaultStore.databaseURLOverride = nil
        if let tempDB { try? FileManager.default.removeItem(at: tempDB) }
        if let tempRoot { try? FileManager.default.removeItem(at: tempRoot) }
        super.tearDown()
    }

    // MARK: - st_nlink accounting

    /// One hardlinked pair (st_nlink == 2, still "paid for" by the live
    /// maildir sharing the inode — must NOT count) + one solo file
    /// (st_nlink == 1 — the vault's copy is the sole surviving reference,
    /// its bytes are the vault's real marginal cost). Sum must equal ONLY
    /// the solo file's size.
    func test_realBytesOnDisk_countsOnlySoloInodeFiles() throws {
        let liveDir = tempRoot.appendingPathComponent("live", isDirectory: true)
        try FileManager.default.createDirectory(at: liveDir, withIntermediateDirectories: true)

        // Hardlinked pair: one file lives under the live maildir, the other
        // (its link) lives under the vault root being measured.
        let linkedContent = "linked message body, still live elsewhere"
        let liveCopy = liveDir.appendingPathComponent("linked-msg")
        try linkedContent.write(to: liveCopy, atomically: true, encoding: .utf8)
        let vaultLinkedCopy = tempRoot.appendingPathComponent("linked-msg")
        try FileManager.default.linkItem(at: liveCopy, to: vaultLinkedCopy)

        // Solo file: only in the vault — its live counterpart is gone.
        let soloContent = "solo message body, only the vault has this now"
        let soloPath = tempRoot.appendingPathComponent("solo-msg")
        try soloContent.write(to: soloPath, atomically: true, encoding: .utf8)

        let expectedBytes = soloContent.utf8.count

        let total = VaultStats.realBytesOnDisk(root: tempRoot.path)
        XCTAssertEqual(total, expectedBytes,
                       "hardlinked file must be excluded; only the solo (st_nlink == 1) file's bytes should count")
    }

    func test_realBytesOnDisk_emptyVault_isZero() {
        XCTAssertEqual(VaultStats.realBytesOnDisk(root: tempRoot.path), 0)
    }

    // MARK: - Purgatory query names the tag explicitly

    func test_purgatoryQuery_namesTheTagExplicitly() {
        XCTAssertEqual(VaultStats.purgatoryQuery.string, "tag:\(PurgatoryEngine.purgatoryTag)")
        // Names the tag exactly — the ONE opt-in shape `NotmuchClient.excluding`
        // recognizes (a substring match like `tag:vireo::purgatory-ish` would
        // NOT opt in, and this query must never regress into one).
        XCTAssertTrue(VaultStats.purgatoryQuery.string.range(
            of: "tag:vireo::purgatory(?![\\w-])", options: .regularExpression) != nil)
    }

    // MARK: - Vault message count matches sidecar rows

    func test_messageCount_matchesSidecarRowCount() async throws {
        let store = VaultStore()
        try await store.recordBatch([
            .init(inode: 1, vaultPath: "/mail/Vault/acct/INBOX/cur/one",
                  messageID: "m1@x", contentSHA: "sha1", origFolder: "INBOX",
                  origFilename: "one", vaultedAt: Date()),
            .init(inode: 2, vaultPath: "/mail/Vault/acct/INBOX/cur/two",
                  messageID: "m2@x", contentSHA: "sha2", origFolder: "INBOX",
                  origFilename: "two", vaultedAt: Date()),
            .init(inode: 3, vaultPath: "/mail/Vault/acct/INBOX/cur/three",
                  messageID: "m3@x", contentSHA: "sha3", origFolder: "INBOX",
                  origFilename: "three", vaultedAt: Date()),
        ])

        let sidecarCount = try await store.rowCount()
        let statsCount = await VaultStats.messageCount(store: store)
        XCTAssertEqual(statsCount, sidecarCount)
        XCTAssertEqual(statsCount, 3)
    }

    func test_messageCount_emptyStore_isZero() async {
        let store = VaultStore()
        let statsCount = await VaultStats.messageCount(store: store)
        XCTAssertEqual(statsCount, 0)
    }
}
