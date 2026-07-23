import XCTest
@testable import Vireo

/// BACKUPS.md §2.3 — `deleteAccount` must purge that account's Vault subtree
/// + sidecar rows (not just the live maildir), so a deleted account never
/// haunts a future Purgatory reconcile as a false "the server lost this."
///
/// Isolated via `supportDirectoryOverride`/`maildirRootOverride` (TESTING.md —
/// a bare `AppState()` would touch the maintainer's real config/mail).
@MainActor
final class DeleteAccountVaultPurgeTests: XCTestCase {
    private var tempRoot: URL!
    private var tempMail: URL!
    private var tempDB: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("delete-account-vault-tests-\(UUID().uuidString)")
        tempMail = tempRoot.appendingPathComponent("Mail", isDirectory: true)
        tempDB = tempRoot.appendingPathComponent("vault.sqlite")
        try FileManager.default.createDirectory(at: tempMail, withIntermediateDirectories: true)
        BundledTools.supportDirectoryOverride = tempRoot
        MbsyncConfig.maildirRootOverride = tempMail.path
        VaultStore.databaseURLOverride = tempDB
        try Data("""
        {"servers": [], "accounts": [
            {"displayName":"T","address":"t@x.example","username":"t@x.example",
             "server":"S","maildir":"acct","keychainService":"Vireo"}]}
        """.utf8).write(to: tempRoot.appendingPathComponent("config.json"))
    }

    override func tearDownWithError() throws {
        BundledTools.supportDirectoryOverride = nil
        MbsyncConfig.maildirRootOverride = nil
        VaultStore.databaseURLOverride = nil
        try? FileManager.default.removeItem(at: tempRoot)
    }

    /// A live message under the account's own maildir (so `deleteAccount` has
    /// something to resolve for the tombstone-worthy id set) + a vault file +
    /// sidecar row already recorded — as if Stage 1's `VaultKeeper` had
    /// already mirrored it before the account was deleted.
    private func writeMailAndVaultFixture() async throws -> String {
        let liveDir = tempMail.appendingPathComponent("acct/INBOX/cur", isDirectory: true)
        try FileManager.default.createDirectory(at: liveDir, withIntermediateDirectories: true)
        let livePath = liveDir.appendingPathComponent(MaildirMessage.uniqueFilename()).path
        let eml = """
        From: Sender <sender@example.com>
        Subject: Test
        Message-ID: <acct-delete@vireo.test>
        Date: Mon, 1 Jan 2026 00:00:00 +0000

        Body.
        """
        try eml.write(toFile: livePath, atomically: true, encoding: .utf8)

        let vaultDir = tempMail.appendingPathComponent("Vault/acct/INBOX/cur", isDirectory: true)
        try FileManager.default.createDirectory(at: vaultDir, withIntermediateDirectories: true)
        let vaultPath = vaultDir.appendingPathComponent("vaulted-copy").path
        try FileManager.default.copyItem(atPath: livePath, toPath: vaultPath)

        BundledTools.ensureNotmuchConfig()
        _ = try await Subprocess.run(BundledTools.path(for: "notmuch"), ["new"], env: BundledTools.childEnvironment)
        return vaultPath
    }

    func test_deleteAccount_purgesVaultSubtree_sidecarRows_andLiveMaildir() async throws {
        let vaultPath = try await writeMailAndVaultFixture()
        let store = VaultStore()
        try await store.recordBatch([
            .init(inode: 1, vaultPath: vaultPath, messageID: "acct-delete@vireo.test",
                  contentSHA: "sha", origFolder: "INBOX", origFilename: "orig", vaultedAt: Date()),
        ])
        try await store.writeTombstones(["acct-delete@vireo.test"], reason: "pre-existing, must be dropped too")

        let state = AppState()
        XCTAssertEqual(state.accounts.count, 1)
        state.deleteAccount("t@x.example")

        // The cleanup runs in a detached Task — poll briefly for it to land.
        let deadline = Date().addingTimeInterval(5)
        while FileManager.default.fileExists(atPath: vaultPath), Date() < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        let rows = try await store.rowCount()
        let remainingTombstones = try await store.tombstonedIDs(among: ["acct-delete@vireo.test"])

        XCTAssertFalse(FileManager.default.fileExists(atPath: vaultPath), "the vault file must be deleted")
        XCTAssertEqual(rows, 0, "the sidecar row must be purged")
        XCTAssertTrue(remainingTombstones.isEmpty,
                     "a tombstone for a wholly-deleted account's id must not linger")
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempMail.appendingPathComponent("acct").path),
                       "the account's live maildir must be removed")
        XCTAssertTrue(state.accounts.isEmpty)
    }
}
