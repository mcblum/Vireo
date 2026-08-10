import XCTest
@testable import Vireo

/// BACKUPS.md Phase A, Stage 1 — the Vault core: hardlink survival across
/// deletion/flag-rename, inode dedup, (message-id, content-sha) dedup, and
/// the "notmuch actually indexes the Vault" assumption. Tier 2 fixture per
/// BACKUPS-IMPL.md's Stage-0 recon (R4): scratch maildir + the REAL bundled
/// `notmuch`, no Docker/IMAP — modeled directly on
/// `SyncForensicsTests.test_backups_rotateOldestOut_andThrottle`.
final class VaultKeeperTests: XCTestCase {

    private var tempSupport: URL!
    private var tempMail: URL!
    private var tempDB: URL!

    override func setUp() {
        super.setUp()
        let id = UUID().uuidString
        // realpath(3), not `.resolvingSymlinksInPath()`: NSTemporaryDirectory()
        // is `/var/folders/...`, a symlink to `/private/var/folders/...`.
        // `URL.resolvingSymlinksInPath()` only resolves components that
        // already exist on disk, so calling it AFTER appending the (not-yet-
        // created) test subdirectory leaves it unresolved — and
        // `FileManager`'s directory enumerator returns the RESOLVED
        // `/private/...` form, which would silently break
        // `MaildirMessage.folderLocation`'s `hasPrefix(maildirRoot)` check
        // (and hence every vault-only guard downstream) if the override
        // itself stayed unresolved. Resolve the (already-existing) tmp root
        // FIRST, then append the fresh subdirectory.
        let resolvedTmp: String = {
            guard let real = realpath(NSTemporaryDirectory(), nil) else { return NSTemporaryDirectory() }
            defer { free(real) }
            return String(cString: real)
        }()
        tempSupport = URL(fileURLWithPath: resolvedTmp, isDirectory: true)
            .appendingPathComponent("vireo-vault-\(id)", isDirectory: true)
        tempMail = tempSupport.appendingPathComponent("Mail", isDirectory: true)
        tempDB = tempSupport.appendingPathComponent("vault-test.sqlite")
        try? FileManager.default.createDirectory(at: tempMail, withIntermediateDirectories: true)
        BundledTools.supportDirectoryOverride = tempSupport
        MbsyncConfig.maildirRootOverride = tempMail.path
        VaultStore.databaseURLOverride = tempDB
    }

    override func tearDown() {
        BundledTools.supportDirectoryOverride = nil
        MbsyncConfig.maildirRootOverride = nil
        VaultStore.databaseURLOverride = nil
        if let tempSupport { try? FileManager.default.removeItem(at: tempSupport) }
        super.tearDown()
    }

    private var account: Account {
        Account(displayName: "T", address: "t@x.example", username: "t",
                server: "S", maildir: "acct", keychainService: "T", authMethod: .password)
    }

    private func keeper(enabled: Bool = true) -> VaultKeeper {
        VaultKeeper(store: VaultStore(), hooks: .init(vaultEnabled: { enabled }))
    }

    /// Writes a maildir message file under `acct/<folder>/cur/` with a fresh
    /// unique name and returns its full path. `body` varies content-sha;
    /// `messageID` is written verbatim into the Message-ID header.
    @discardableResult
    private func writeMessage(folder: String = "INBOX", messageID: String, body: String = "Body.") throws -> String {
        let dir = tempMail.appendingPathComponent("acct/\(folder)/cur", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let name = MaildirMessage.uniqueFilename()
        let path = dir.appendingPathComponent(name).path
        let eml = """
        From: Sender <sender@example.com>
        Subject: Test
        Message-ID: <\(messageID)>
        Date: Mon, 1 Jan 2026 00:00:00 +0000

        \(body)
        """
        try eml.write(toFile: path, atomically: true, encoding: .utf8)
        return path
    }

    private func vaultFileCount() -> Int {
        let vaultRoot = tempMail.appendingPathComponent("Vault", isDirectory: true)
        guard let enumerator = FileManager.default.enumerator(
            at: vaultRoot, includingPropertiesForKeys: [.isRegularFileKey]) else { return 0 }
        var count = 0
        for case let url as URL in enumerator {
            if (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true { count += 1 }
        }
        return count
    }

    // MARK: - Basic link + survival

    func test_vault_hardlinksNewMessage() async throws {
        let store = VaultStore()
        let vk = VaultKeeper(store: store, hooks: .init(vaultEnabled: { true }))
        try writeMessage(messageID: "one@vireo.test")
        await vk.vault(accounts: [account])
        XCTAssertEqual(vaultFileCount(), 1)
        let rows = try await store.rowCount()
        XCTAssertEqual(rows, 1)
    }

    func test_hardlink_survivesDeletionOfOriginal() async throws {
        let path = try writeMessage(messageID: "survives-delete@vireo.test", body: "Precious bytes.")
        let vk = keeper()
        await vk.vault(accounts: [account])
        XCTAssertEqual(vaultFileCount(), 1)

        // Simulate the server purging the message: the original goes away.
        try FileManager.default.removeItem(atPath: path)

        // The vault's own copy must still be readable with the same bytes.
        let vaultRoot = tempMail.appendingPathComponent("Vault/acct/INBOX/cur", isDirectory: true)
        let survivors = try FileManager.default.contentsOfDirectory(atPath: vaultRoot.path)
        XCTAssertEqual(survivors.count, 1)
        let contents = try String(contentsOfFile: vaultRoot.appendingPathComponent(survivors[0]).path, encoding: .utf8)
        XCTAssertTrue(contents.contains("Precious bytes."))
    }

    func test_hardlink_survivesFlagRename_sameInode_noReVault() async throws {
        let path = try writeMessage(messageID: "flag-rename@vireo.test")
        let vk = keeper()
        await vk.vault(accounts: [account])
        XCTAssertEqual(vaultFileCount(), 1)

        // mbsync-style flag rename: same directory, new filename, same inode.
        let renamed = (path as NSString).deletingLastPathComponent + "/" +
            (path as NSString).lastPathComponent + ":2,S"
        try FileManager.default.moveItem(atPath: path, toPath: renamed)

        // Second pass: inode is unchanged, so nothing new should be linked.
        await vk.vault(accounts: [account])
        XCTAssertEqual(vaultFileCount(), 1, "a flag rename must not produce a second vault file")
    }

    func test_secondPass_linksNothingNew_inodeDedup() async throws {
        try writeMessage(messageID: "dedup-a@vireo.test")
        try writeMessage(messageID: "dedup-b@vireo.test")
        let vk = keeper()
        await vk.vault(accounts: [account])
        XCTAssertEqual(vaultFileCount(), 2)
        await vk.vault(accounts: [account])
        XCTAssertEqual(vaultFileCount(), 2, "a second pass over unchanged files must link nothing new")
    }

    // MARK: - Content dedup (UIDVALIDITY reset)

    func test_sameContentSameID_newInode_doesNotDoubleVaultFile() async throws {
        let store = VaultStore()
        let vk = VaultKeeper(store: store, hooks: .init(vaultEnabled: { true }))
        try writeMessage(folder: "INBOX", messageID: "resync@vireo.test", body: "Identical bytes.")
        await vk.vault(accounts: [account])
        XCTAssertEqual(vaultFileCount(), 1)

        // Simulate a UIDVALIDITY reset: the same content re-downloaded as a
        // brand-new file (different inode) under a different folder path.
        try writeMessage(folder: "Archive", messageID: "resync@vireo.test", body: "Identical bytes.")
        await vk.vault(accounts: [account])
        XCTAssertEqual(vaultFileCount(), 1, "identical (message-id, content) must not double-store")

        let rows = try await store.rowCount()
        XCTAssertEqual(rows, 2, "both inodes must still be tracked so neither is re-hashed next pass")
    }

    func test_differentContentSameID_vaultsBoth() async throws {
        try writeMessage(folder: "INBOX", messageID: "same-id@vireo.test", body: "Version one.")
        try writeMessage(folder: "Archive", messageID: "same-id@vireo.test", body: "Version two — edited.")
        let vk = keeper()
        await vk.vault(accounts: [account])
        XCTAssertEqual(vaultFileCount(), 2, "different content under the same id is an edge case that must vault both")
    }

    // MARK: - vaultEnabled gate

    func test_vaultDisabled_passIsANoOp() async throws {
        try writeMessage(messageID: "disabled@vireo.test")
        let vk = keeper(enabled: false)
        await vk.vault(accounts: [account])
        XCTAssertEqual(vaultFileCount(), 0)
    }

    // MARK: - Drafts excluded

    func test_draftsFolder_excludedFromVaulting() async throws {
        try writeMessage(folder: "Drafts", messageID: "draft@vireo.test")
        let vk = keeper()
        await vk.vault(accounts: [account])
        XCTAssertEqual(vaultFileCount(), 0)
    }

    // MARK: - notmuch indexes the Vault (pins the empty `[new] ignore=` assumption)

    func test_notmuchIndexesFilesUnderVault() async throws {
        let messageID = "indexed-in-vault@vireo.test"
        try writeMessage(messageID: messageID)
        let vk = keeper()
        await vk.vault(accounts: [account])
        XCTAssertEqual(vaultFileCount(), 1)

        BundledTools.ensureNotmuchConfig()
        _ = try await Subprocess.run(BundledTools.path(for: "notmuch"), ["new"],
                                     env: BundledTools.childEnvironment)
        let result = try await Subprocess.run(
            BundledTools.path(for: "notmuch"),
            ["search", "--output=files", "--format=text", "id:\"\(messageID)\""],
            env: BundledTools.childEnvironment)
        let out = String(data: result.stdout, encoding: .utf8) ?? ""
        XCTAssertTrue(out.contains("/Vault/"), "notmuch must index the message via its Vault-only copy: \(out)")
    }

    // MARK: - Root-prefix independence (0.0.53 regression)

    /// A maildir ROOT whose own path contains a literal `tmp` component must
    /// vault normally — the cur/new/tmp classification applies only BELOW the
    /// account root. Found by the DR crash rehearsal, whose fixture pins
    /// itself under `/private/tmp`: the old whole-path `contains("tmp")`
    /// check skipped every candidate, i.e. a user with such a maildir path
    /// had a silently EMPTY vault. The maildir's own `tmp/` (mid-delivery)
    /// subdirs must still be excluded.
    func test_maildirRootContainingTmpComponent_stillVaults_ownTmpSubdirStillExcluded() async throws {
        // Rebuild the fixture under <tempSupport>/tmp/Mail — a root with a
        // real `tmp` path component above the account dirs.
        let tmpMail = tempSupport.appendingPathComponent("tmp/Mail", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpMail, withIntermediateDirectories: true)
        MbsyncConfig.maildirRootOverride = tmpMail.path
        tempMail = tmpMail

        try writeMessage(messageID: "under-tmp-root@vireo.test")
        // A mid-delivery file in the maildir's OWN tmp/ — must stay excluded.
        let midDelivery = tmpMail.appendingPathComponent("acct/INBOX/tmp", isDirectory: true)
        try FileManager.default.createDirectory(at: midDelivery, withIntermediateDirectories: true)
        try "From: x\nMessage-ID: <mid-delivery@vireo.test>\n\nBody.".write(
            to: midDelivery.appendingPathComponent(MaildirMessage.uniqueFilename()),
            atomically: true, encoding: .utf8)

        let store = VaultStore()
        let vk = VaultKeeper(store: store, hooks: .init(vaultEnabled: { true }))
        await vk.vault(accounts: [account])

        XCTAssertEqual(vaultFileCount(), 1,
                       "a tmp component in the ROOT path must not suppress vaulting")
        let rows = try await store.rowCount()
        XCTAssertEqual(rows, 1, "…and the maildir's own tmp/ must still be excluded")
    }

    // MARK: - folderLocation vs vault copies (field find 2026-08-01: notmuch
    // can list a vaulted message's Vault hardlink FIRST, so single-file
    // location lookups resolved account "Vault" and the workflow move's
    // auto-create never fired during a retroactive apply)

    func test_folderLocation_vaultPath_resolvesNil() {
        let root = MbsyncConfig.maildirRoot
        XCTAssertNil(MaildirMessage.folderLocation("\(root)/Vault/acct/INBOX/cur/msg:2,S"),
                     "a vault hardlink is a backup copy, not a mailbox location")
        XCTAssertNotNil(MaildirMessage.folderLocation("\(root)/acct/INBOX/cur/msg:2,S"))
    }

    func test_locatableFile_skipsVaultCopy_fallsBackWhenOnlyVault() {
        let root = MbsyncConfig.maildirRoot
        let vault = "\(root)/Vault/acct/INBOX/cur/msg:2,S"
        let real = "\(root)/acct/INBOX/cur/msg:2,S"
        XCTAssertEqual(MaildirMessage.locatableFile([vault, real]), real,
                       "the resolvable copy wins whatever the file order")
        XCTAssertEqual(MaildirMessage.locatableFile([real, vault]), real)
        XCTAssertEqual(MaildirMessage.locatableFile([vault]), vault,
                       "a vault-only message (Fallen) still yields its file for content reads")
        XCTAssertNil(MaildirMessage.locatableFile([]))
    }
}
