import XCTest
@testable import Vireo

/// Rule 0, the condemned rule (owner ruling 2026-07-27): mail the user already
/// threw away — sitting in Trash or Spam — and left for the server's own
/// retention sweep to collect is EXPECTED loss. It must not land in Fallen,
/// must not raise the mass-loss banner, and must keep its vault copy.
///
/// The interesting part is WHERE the folder comes from. By the time the
/// reconcile runs, the Trash file is expunged and only the vault copy remains,
/// so the folder has to be captured in a pre-sync snapshot. These tests pin
/// both halves: the snapshot, and the reconcile consulting it.
///
/// Same tier-2 fixture as `FallenEngineTests`: scratch maildir + the REAL
/// bundled `notmuch`, no Docker/IMAP.
@MainActor
final class FallenCondemnedTests: XCTestCase {

    private var tempSupport: URL!
    private var tempMail: URL!

    override func setUp() {
        super.setUp()
        let id = UUID().uuidString
        // realpath(3), not .resolvingSymlinksInPath() — see VaultKeeperTests.setUp.
        let resolvedTmp: String = {
            guard let real = realpath(NSTemporaryDirectory(), nil) else { return NSTemporaryDirectory() }
            defer { free(real) }
            return String(cString: real)
        }()
        tempSupport = URL(fileURLWithPath: resolvedTmp, isDirectory: true)
            .appendingPathComponent("vireo-condemned-\(id)", isDirectory: true)
        tempMail = tempSupport.appendingPathComponent("Mail", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempMail, withIntermediateDirectories: true)
        BundledTools.supportDirectoryOverride = tempSupport
        MbsyncConfig.maildirRootOverride = tempMail.path
        VaultStore.databaseURLOverride = tempSupport.appendingPathComponent("vault.sqlite")
        FallenEngine.massLossBannerHook = nil
    }

    override func tearDown() {
        BundledTools.supportDirectoryOverride = nil
        MbsyncConfig.maildirRootOverride = nil
        VaultStore.databaseURLOverride = nil
        FallenEngine.massLossBannerHook = nil
        if let tempSupport { try? FileManager.default.removeItem(at: tempSupport) }
        super.tearDown()
    }

    private var account: Account {
        Account(displayName: "T", address: "t@x.example", username: "t",
                server: "S", maildir: "acct", keychainService: "T", authMethod: .password)
    }

    private let trashPath = "acct/Trash"
    private let junkPath = "acct/Spam"

    @discardableResult
    private func writeMessage(folder: String, messageID: String) throws -> String {
        let dir = tempMail.appendingPathComponent("\(folder)/cur", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent(MaildirMessage.uniqueFilename()).path
        try """
        From: Sender <sender@example.com>
        Subject: Test
        Message-ID: <\(messageID)>
        Date: Mon, 1 Jan 2026 00:00:00 +0000

        Body.
        """.write(toFile: path, atomically: true, encoding: .utf8)
        return path
    }

    private func notmuchNew() async throws {
        BundledTools.ensureNotmuchConfig()
        _ = try await Subprocess.run(BundledTools.path(for: "notmuch"), ["new"], env: BundledTools.childEnvironment)
    }

    private func engine(notmuch: NotmuchClient, store: VaultStore) -> FallenEngine {
        FallenEngine(notmuch: notmuch, vaultStore: store,
                     hooks: .init(accounts: { [self.account] }, bumpInboxVersion: {}))
    }

    /// Write a message into `folder`, vault it, prime the watermark, optionally
    /// snapshot the condemned set, then expunge the original and reconcile —
    /// the exact production sequence, compressed.
    private func loseMessage(from folder: String, id: String,
                             snapshotting: Bool) async throws -> (VaultStore, NotmuchClient) {
        let orig = try writeMessage(folder: folder, messageID: id)
        try await notmuchNew()
        let notmuch = NotmuchClient()
        let store = VaultStore()
        await VaultKeeper(store: store, hooks: .init(vaultEnabled: { true })).vault(accounts: [account])
        try await notmuchNew()

        let eng = engine(notmuch: notmuch, store: store)
        await eng.reconcile()   // prime the watermark

        // Pre-sync: capture what's condemned WHILE the file still exists.
        if snapshotting {
            await eng.snapshotCondemned(trashPaths: [trashPath], junkPaths: [junkPath])
        }
        try FileManager.default.removeItem(atPath: orig)
        try await notmuchNew()
        await eng.reconcile()
        return (store, notmuch)
    }

    private func isFallen(_ notmuch: NotmuchClient, _ id: String) async throws -> Bool {
        let hits = try await notmuch.messageIDs(matching: "tag:\(FallenEngine.fallenTag)", lane: .background)
        return hits.contains(id)
    }

    // MARK: - the rule

    func test_messageLostFromTrashIsNotFallen() async throws {
        let id = "trashed@example.com"
        let (_, notmuch) = try await loseMessage(from: trashPath, id: id, snapshotting: true)
        let fallen = try await isFallen(notmuch, id)
        XCTAssertFalse(fallen, "a Trash message the server purged is expected loss, not Fallen")
    }

    func test_messageLostFromSpamIsNotFallen() async throws {
        let id = "spammed@example.com"
        let (_, notmuch) = try await loseMessage(from: junkPath, id: id, snapshotting: true)
        let fallen = try await isFallen(notmuch, id)
        XCTAssertFalse(fallen)
    }

    func test_messageLostFromInboxIsStillFallen() async throws {
        // The case the whole feature exists for — a force-delete from another
        // client. Must survive the condemned rule untouched.
        let id = "inbox-loss@example.com"
        let (_, notmuch) = try await loseMessage(from: "acct/INBOX", id: id, snapshotting: true)
        let fallen = try await isFallen(notmuch, id)
        XCTAssertTrue(fallen, "an inbox message vanishing is real loss")
    }

    func test_condemnedMessageKeepsItsVaultCopy() async throws {
        // The ruling: skip the tag, keep the bytes (Phase B retention decides
        // when they age out). A vanished vault copy here would be data loss.
        let id = "trash-vault@example.com"
        let (_, notmuch) = try await loseMessage(from: trashPath, id: id, snapshotting: true)
        let files = try await notmuch.files(matching: NotmuchClient.unexcludedSelector(forMessageID: id))
        XCTAssertEqual(FallenEngine.vaultFiles(among: files).count, 1,
                       "the vault copy must survive — it is by now the only copy")
    }

    func test_withoutTheSnapshotATrashLossStillFalls() async throws {
        // Guards the ordering contract: the snapshot MUST run pre-mbsync. If it
        // never ran, the reconcile has no way to know and errs toward flagging.
        let id = "unsnapshotted@example.com"
        let (_, notmuch) = try await loseMessage(from: trashPath, id: id, snapshotting: false)
        let fallen = try await isFallen(notmuch, id)
        XCTAssertTrue(fallen)
    }

    func test_rescuedFromTrashIsNoLongerCondemned() async throws {
        // The snapshot is replaced wholesale each pass, so a message moved OUT
        // of Trash stops being condemned — and its later loss is real.
        let store = VaultStore()
        try await store.setCondemned(["a@x", "b@x"])
        var count = try await store.condemnedCount()
        XCTAssertEqual(count, 2)
        try await store.setCondemned(["b@x"])          // "a" was rescued
        count = try await store.condemnedCount()
        XCTAssertEqual(count, 1)
        let still = try await store.condemnedIDs(among: ["a@x", "b@x"])
        XCTAssertEqual(still, ["b@x"])
    }

    // MARK: - mass-loss accounting

    func test_condemnedLossesDoNotRaiseTheMassLossBanner() async throws {
        // 60 promos aging out of Trash on the same night is routine Gmail
        // housekeeping — exactly the storm this rule exists to silence.
        var banners: [(String, Int)] = []
        FallenEngine.massLossBannerHook = { account, count in banners.append((account, count)) }

        var paths: [String] = []
        for i in 0..<60 { paths.append(try writeMessage(folder: trashPath, messageID: "bulk\(i)@example.com")) }
        try await notmuchNew()
        let notmuch = NotmuchClient()
        let store = VaultStore()
        await VaultKeeper(store: store, hooks: .init(vaultEnabled: { true })).vault(accounts: [account])
        try await notmuchNew()

        let eng = engine(notmuch: notmuch, store: store)
        await eng.reconcile()
        await eng.snapshotCondemned(trashPaths: [trashPath], junkPaths: [junkPath])
        for p in paths { try FileManager.default.removeItem(atPath: p) }
        try await notmuchNew()
        await eng.reconcile()

        XCTAssertTrue(banners.isEmpty, "routine Trash expiry must not read as mass loss")
    }

    // MARK: - selector (pure)

    func test_condemnedSelectorCoversBothRoles() {
        let s = FallenEngine.condemnedSelector(trashPaths: ["a/Trash"], junkPaths: ["a/Spam"])
        XCTAssertEqual(s, "folder:\"a/Trash\" or folder:\"a/Spam\"")
    }

    func test_condemnedSelectorIsNilWithNoRoles() {
        XCTAssertNil(FallenEngine.condemnedSelector(trashPaths: [], junkPaths: []))
    }

    func test_emptyRolePathsKeepThePriorSnapshot() async throws {
        // Empty role paths are a COLD folder cache far more often than a user
        // with no trash/junk roles — and the old wipe-on-empty turned the
        // first sync of the day (the one carrying Gmail's overnight 30-day
        // purges) into a Fallen generator (2026-08-10, the 22). A stale
        // snapshot only ever contains mail that really sat in Trash/Spam, so
        // keeping it is the safe direction.
        let store = VaultStore()
        try await store.setCondemned(["stale@x"])
        let eng = engine(notmuch: NotmuchClient(), store: store)
        await eng.snapshotCondemned(trashPaths: [], junkPaths: [])
        let count = try await store.condemnedCount()
        XCTAssertEqual(count, 1, "a cold cache must not wipe the condemned set")
    }

    // MARK: - one-shot backfill of pre-rule entries

    func test_retiresPreRuleTrashEntriesButKeepsTheVaultCopy() async throws {
        // Matt's 22: tagged under the old rule, all vaulted straight from
        // Trash. Untagged once, bytes kept.
        let id = "pre-rule@example.com"
        let (_, notmuch) = try await loseMessage(from: trashPath, id: id, snapshotting: false)
        var fallen = try await isFallen(notmuch, id)
        XCTAssertTrue(fallen, "precondition: tagged under the old rule")

        let eng = engine(notmuch: notmuch, store: VaultStore())
        await eng.retireCondemnedFallen(trashPaths: [trashPath], junkPaths: [junkPath])

        fallen = try await isFallen(notmuch, id)
        XCTAssertFalse(fallen)
        let files = try await notmuch.files(matching: NotmuchClient.unexcludedSelector(forMessageID: id))
        XCTAssertEqual(FallenEngine.vaultFiles(among: files).count, 1)
    }

    func test_backfillLeavesInboxLossesAlone() async throws {
        let id = "real-loss@example.com"
        let (_, notmuch) = try await loseMessage(from: "acct/INBOX", id: id, snapshotting: false)
        let eng = engine(notmuch: notmuch, store: VaultStore())
        await eng.retireCondemnedFallen(trashPaths: [trashPath], junkPaths: [junkPath])
        let fallen = try await isFallen(notmuch, id)
        XCTAssertTrue(fallen, "a genuine inbox loss must survive the backfill")
    }

    func test_backfillRetriesAfterAColdFolderCache() async throws {
        // The launch's first pass often runs before folder roles resolve —
        // empty paths must NOT latch the one-shot flag, or the backfill is
        // permanently disarmed for the launch (2026-08-10: exactly why the
        // 22 entries this pass was written for were still tagged).
        let id = "cold-cache@example.com"
        let (_, notmuch) = try await loseMessage(from: trashPath, id: id, snapshotting: false)
        let eng = engine(notmuch: notmuch, store: VaultStore())
        await eng.retireCondemnedFallen(trashPaths: [], junkPaths: [])   // cold cache: no-op
        await eng.retireCondemnedFallen(trashPaths: [trashPath], junkPaths: [junkPath])
        let fallen = try await isFallen(notmuch, id)
        XCTAssertFalse(fallen, "the warm retry must still fire")
    }

    func test_backfillRunsOnlyOnce() async throws {
        let id = "once@example.com"
        let (_, notmuch) = try await loseMessage(from: trashPath, id: id, snapshotting: false)
        let eng = engine(notmuch: notmuch, store: VaultStore())
        await eng.retireCondemnedFallen(trashPaths: [trashPath], junkPaths: [junkPath])
        // A second call must be a no-op even if new entries appeared since.
        let (_, notmuch2) = try await loseMessage(from: trashPath, id: "later@example.com",
                                                  snapshotting: false)
        await eng.retireCondemnedFallen(trashPaths: [trashPath], junkPaths: [junkPath])
        let stillTagged = try await isFallen(notmuch2, "later@example.com")
        XCTAssertTrue(stillTagged, "the guard must hold after the first pass")
    }
}
