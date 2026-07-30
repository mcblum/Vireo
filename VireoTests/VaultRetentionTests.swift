import XCTest
@testable import Vireo

/// Retention pruning (BACKUPS.md §2.5, owner rulings 2026-07-30): the sweep
/// removes vault copies older than the picker's horizon, measured from the
/// sidecar's `vaulted_at` — but ONLY invisible vault-only copies. Fallen-
/// tagged mail, restore-queued ids, and anything with a live file survive,
/// and the zero-file sidecar-row GC (the inode-reuse protection) runs even
/// under Keep Forever.
///
/// Same tier-2 fixture as `FallenCondemnedTests`: scratch maildir + the REAL
/// bundled `notmuch`, no Docker/IMAP. Ages come from the sweep's injected
/// `now` (a future clock) — equivalent to backdating `vaulted_at`, without
/// needing a row-update path the sidecar deliberately lacks.
@MainActor
final class VaultRetentionTests: XCTestCase {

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
            .appendingPathComponent("vireo-retention-\(id)", isDirectory: true)
        tempMail = tempSupport.appendingPathComponent("Mail", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempMail, withIntermediateDirectories: true)
        BundledTools.supportDirectoryOverride = tempSupport
        MbsyncConfig.maildirRootOverride = tempMail.path
        VaultStore.databaseURLOverride = tempSupport.appendingPathComponent("vault.sqlite")
        VaultRetentionSweeper.pruneChunkSizeOverride = nil
    }

    override func tearDown() {
        BundledTools.supportDirectoryOverride = nil
        MbsyncConfig.maildirRootOverride = nil
        VaultStore.databaseURLOverride = nil
        VaultRetentionSweeper.pruneChunkSizeOverride = nil
        if let tempSupport { try? FileManager.default.removeItem(at: tempSupport) }
        super.tearDown()
    }

    private var account: Account {
        Account(displayName: "T", address: "t@x.example", username: "t",
                server: "S", maildir: "acct", keychainService: "T", authMethod: .password)
    }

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

    /// Write + vault the given ids, then (optionally) expunge the originals —
    /// leaving each id vault-only and UNTAGGED (no FallenEngine): the
    /// condemned-aged-out population the sweep targets.
    private func makeVaulted(_ ids: [String], folder: String = "acct/INBOX",
                             removeOriginals: Bool = true) async throws -> (VaultStore, NotmuchClient) {
        var originals: [String] = []
        for id in ids { originals.append(try writeMessage(folder: folder, messageID: id)) }
        try await notmuchNew()
        let notmuch = NotmuchClient()
        let store = VaultStore()
        await VaultKeeper(store: store, hooks: .init(vaultEnabled: { true })).vault(accounts: [account])
        try await notmuchNew()
        if removeOriginals {
            for path in originals { try FileManager.default.removeItem(atPath: path) }
            try await notmuchNew()
        }
        return (store, notmuch)
    }

    private func makeSweeper(notmuch: NotmuchClient, store: VaultStore,
                             years: Int, restoreRunning: Bool = false) -> VaultRetentionSweeper {
        VaultRetentionSweeper(notmuch: notmuch, vaultStore: store, hooks: .init(
            isRestoreRunning: { restoreRunning },
            reindexOnly: { [weak self] in _ = try? await self?.notmuchNew() },
            reconcileIndex: { [weak self] in _ = try? await self?.notmuchNew() },
            retentionYears: { years }))
    }

    /// A clock N years ahead — the injected `now` that makes today's rows
    /// "old" without touching `vaulted_at`.
    private func yearsAhead(_ years: Double) -> Date {
        Date().addingTimeInterval(years * VaultRetentionSweeper.secondsPerYear)
    }

    /// Every regular file currently under the fixture's Vault tree.
    private func vaultFilesOnDisk() -> [String] {
        let root = tempMail.appendingPathComponent(VaultKeeper.vaultDirName, isDirectory: true)
        guard let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: [.isRegularFileKey]) else { return [] }
        var out: [String] = []
        for case let url as URL in enumerator {
            if (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
                out.append(url.path)
            }
        }
        return out
    }

    // MARK: - The prune

    func test_oldVaultOnlyMessagePrunes() async throws {
        let id = "old@example.com"
        let (store, notmuch) = try await makeVaulted([id])
        XCTAssertEqual(vaultFilesOnDisk().count, 1, "precondition: the vault copy exists")

        let sweeper = makeSweeper(notmuch: notmuch, store: store, years: 1)
        let ran = await sweeper.sweep(now: yearsAhead(2))

        XCTAssertTrue(ran)
        XCTAssertTrue(vaultFilesOnDisk().isEmpty, "the aged-out vault file must be gone")
        let rows = try await store.rowCount()
        XCTAssertEqual(rows, 0, "rows go with the files — a surviving row is inode-reuse poison")
        let files = try await notmuch.files(matching: NotmuchClient.unexcludedSelector(forMessageID: id))
        XCTAssertTrue(files.isEmpty, "after the reindex, notmuch must drop the zero-file message")
    }

    func test_messageYoungerThanCutoffSurvives() async throws {
        let id = "young@example.com"
        let (store, notmuch) = try await makeVaulted([id])

        let sweeper = makeSweeper(notmuch: notmuch, store: store, years: 5)
        await sweeper.sweep(now: yearsAhead(1))

        XCTAssertEqual(vaultFilesOnDisk().count, 1, "a 1-year-old message under a 5-year horizon survives")
        let rows = try await store.rowCount()
        XCTAssertEqual(rows, 1)
    }

    func test_fallenTaggedMessageSurvives() async throws {
        // The ruling: pruning only touches INVISIBLE vault-only copies —
        // mail visible in the Fallen nest never silently ages out.
        let id = "fallen@example.com"
        let (store, notmuch) = try await makeVaulted([id])
        try await notmuch.tag(add: [FallenEngine.fallenTag],
                              matching: AppState.idSelector([id]), lane: .background)

        let sweeper = makeSweeper(notmuch: notmuch, store: store, years: 1)
        await sweeper.sweep(now: yearsAhead(2))

        XCTAssertEqual(vaultFilesOnDisk().count, 1, "Fallen-tagged mail is excluded from the sweep")
        let rows = try await store.rowCount()
        XCTAssertEqual(rows, 1)
        let stillTagged = try await notmuch.messageIDs(
            matching: "tag:\(FallenEngine.fallenTag)", lane: .background)
        XCTAssertEqual(stillTagged, [id])
    }

    func test_restoreQueuedMessagesSurvive() async throws {
        // Both queue states: pending (failed = 0, possibly mid-job) and a
        // parked failure awaiting the destination picker (failed = 2, durable
        // across sessions). Pruning either destroys promised mail.
        let pending = "pending@example.com"
        let parked = "parked@example.com"
        let (store, notmuch) = try await makeVaulted([pending, parked])
        try await store.enqueueRestore([pending, parked])
        try await store.markRestoreFailed([parked], reason: .orphanedAccount)

        let sweeper = makeSweeper(notmuch: notmuch, store: store, years: 1)
        await sweeper.sweep(now: yearsAhead(2))

        XCTAssertEqual(vaultFilesOnDisk().count, 2, "queued ids — any state — are never pruned")
        let rows = try await store.rowCount()
        XCTAssertEqual(rows, 2)
    }

    func test_messageWithLiveFileSurvives() async throws {
        // Rule 1's mirror: the message still exists in the maildir, so its
        // vault link costs nothing and deleting it would be pure churn (the
        // next VaultKeeper pass would just re-link it).
        let id = "alive@example.com"
        let (store, notmuch) = try await makeVaulted([id], removeOriginals: false)

        let sweeper = makeSweeper(notmuch: notmuch, store: store, years: 1)
        await sweeper.sweep(now: yearsAhead(2))

        XCTAssertEqual(vaultFilesOnDisk().count, 1, "a message with a live file is not vault-only")
        let rows = try await store.rowCount()
        XCTAssertEqual(rows, 1)
    }

    func test_sharedInodeVaultFileSurvives() async throws {
        // Belt-and-braces st_nlink guard: notmuch says vault-only, but the
        // inode has a second link somewhere the index can't see — deleting
        // it would still free nothing and might be someone's live bytes.
        let id = "shared@example.com"
        let (store, notmuch) = try await makeVaulted([id])
        let vaultFile = vaultFilesOnDisk()[0]
        let scratchLink = tempSupport.appendingPathComponent("scratch-hardlink").path
        XCTAssertEqual(link(vaultFile, scratchLink), 0, "fixture: second hardlink must succeed")

        let sweeper = makeSweeper(notmuch: notmuch, store: store, years: 1)
        await sweeper.sweep(now: yearsAhead(2))

        XCTAssertEqual(vaultFilesOnDisk().count, 1, "st_nlink > 1 must skip the file")
        let rows = try await store.rowCount()
        XCTAssertEqual(rows, 1, "a skipped id keeps its rows too")
    }

    func test_multiChunkPruneRemovesEverything() async throws {
        // Chunk-boundary behaviour on a tiny fixture (the restoreChunkSize
        // override pattern): 3 messages, chunks of 2.
        VaultRetentionSweeper.pruneChunkSizeOverride = 2
        let ids = ["c1@example.com", "c2@example.com", "c3@example.com"]
        let (store, notmuch) = try await makeVaulted(ids)

        let sweeper = makeSweeper(notmuch: notmuch, store: store, years: 1)
        await sweeper.sweep(now: yearsAhead(2))

        XCTAssertTrue(vaultFilesOnDisk().isEmpty, "every chunk must be processed")
        let rows = try await store.rowCount()
        XCTAssertEqual(rows, 0)
    }

    // MARK: - Keep Forever + the zero-file GC

    func test_keepForeverPrunesNothing() async throws {
        let id = "immortal@example.com"
        let (store, notmuch) = try await makeVaulted([id])

        let sweeper = makeSweeper(notmuch: notmuch, store: store, years: 0)
        let ran = await sweeper.sweep(now: yearsAhead(10))

        XCTAssertTrue(ran, "Keep Forever still RUNS (the GC half) — it just prunes nothing")
        XCTAssertEqual(vaultFilesOnDisk().count, 1)
        let rows = try await store.rowCount()
        XCTAssertEqual(rows, 1)
    }

    func test_zeroFileRowGCsEvenUnderKeepForever() async throws {
        // The vault copy vanished OUTSIDE Vireo and a reindex already dropped
        // the message: the leftover row is inode-reuse poison (knownInodes()
        // would skip a future message that lands on the recycled inode), so
        // the GC clears it even when retention is Forever. The bystander
        // keeps the index non-empty (an empty index reads as "rebuilt", and
        // the GC deliberately refuses to run on that evidence).
        let zombie = "zombie@example.com"
        let bystander = "bystander@example.com"
        let (store, notmuch) = try await makeVaulted([zombie, bystander], removeOriginals: false)
        var rows = try await store.rowCount()
        XCTAssertEqual(rows, 2, "precondition: both vaulted")

        let zombieFiles = try await notmuch.files(matching: NotmuchClient.unexcludedSelector(forMessageID: zombie))
        let zombieVault = FallenEngine.vaultFiles(among: zombieFiles)
        XCTAssertEqual(zombieVault.count, 1)
        // Vanish BOTH the live and vault copies (a true zero-file id), reindex.
        for path in zombieFiles { try FileManager.default.removeItem(atPath: path) }
        try await notmuchNew()

        let sweeper = makeSweeper(notmuch: notmuch, store: store, years: 0)
        await sweeper.sweep(now: Date().addingTimeInterval(2 * 24 * 3600))   // past the GC min-age

        rows = try await store.rowCount()
        XCTAssertEqual(rows, 1, "the zombie's row is GC'd; the bystander's survives")
        let zombiePaths = try await store.vaultPaths(forMessageID: zombie)
        XCTAssertTrue(zombiePaths.isEmpty)
    }

    // MARK: - The restore guard

    func test_sweepBailsWhileRestoreRunning() async throws {
        let id = "mid-restore@example.com"
        let (store, notmuch) = try await makeVaulted([id])

        let sweeper = makeSweeper(notmuch: notmuch, store: store, years: 1, restoreRunning: true)
        let ran = await sweeper.sweep(now: yearsAhead(2))

        XCTAssertFalse(ran, "a bailed sweep reports false so the date gate stays unstamped")
        XCTAssertEqual(vaultFilesOnDisk().count, 1)
        let rows = try await store.rowCount()
        XCTAssertEqual(rows, 1)
    }

    // MARK: - Pure cutoff / gate math

    func test_cutoffMath() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertNil(VaultRetentionSweeper.cutoff(retentionYears: 0, now: now), "0 = keep forever")
        XCTAssertEqual(VaultRetentionSweeper.cutoff(retentionYears: 1, now: now),
                       now.addingTimeInterval(-VaultRetentionSweeper.secondsPerYear))
        XCTAssertEqual(VaultRetentionSweeper.cutoff(retentionYears: 5, now: now),
                       now.addingTimeInterval(-5 * VaultRetentionSweeper.secondsPerYear))
    }

    func test_sweepDueGate() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertTrue(VaultRetentionSweeper.isSweepDue(lastSweep: nil, now: now), "never swept → due")
        XCTAssertFalse(VaultRetentionSweeper.isSweepDue(lastSweep: now.addingTimeInterval(-23 * 3600), now: now))
        XCTAssertTrue(VaultRetentionSweeper.isSweepDue(lastSweep: now.addingTimeInterval(-25 * 3600), now: now))
    }

    // MARK: - VaultStore query units

    private func row(inode: Int64, id: String, vaultedAt: Date) -> VaultStore.Row {
        .init(inode: inode, vaultPath: "/vault/\(inode)", messageID: id, contentSHA: "sha\(inode)",
              origFolder: "INBOX", origFilename: "f\(inode)", vaultedAt: vaultedAt)
    }

    func test_messageIDsVaultedBefore_filtersAndDedups() async throws {
        let store = VaultStore()
        let old = Date(timeIntervalSince1970: 1_000)
        let newer = Date(timeIntervalSince1970: 2_000)
        // Two rows for "a" (the multi-inode case) — must come back ONCE.
        try await store.recordBatch([row(inode: 1, id: "a@x", vaultedAt: old),
                                     row(inode: 2, id: "a@x", vaultedAt: old),
                                     row(inode: 3, id: "b@x", vaultedAt: newer)])
        let cutoff = Date(timeIntervalSince1970: 1_500)
        let ids = try await store.messageIDsVaultedBefore(cutoff)
        XCTAssertEqual(ids, ["a@x"], "distinct, and only rows older than the cutoff")
        let count = try await store.countVaultedBefore(cutoff)
        XCTAssertEqual(count, 1)
        let all = try await store.messageIDsVaultedBefore(Date(timeIntervalSince1970: 3_000))
        XCTAssertEqual(Set(all), ["a@x", "b@x"])
    }

    func test_allRestoreQueueIDs_coversEveryState() async throws {
        let store = VaultStore()
        try await store.enqueueRestore(["p@x", "m@x", "o@x"])
        try await store.markRestoreFailed(["m@x"], reason: .missingVaultCopy)
        try await store.markRestoreFailed(["o@x"], reason: .orphanedAccount)
        let ids = try await store.allRestoreQueueIDs()
        XCTAssertEqual(Set(ids), ["p@x", "m@x", "o@x"],
                       "pending AND both parked-failure states must all be protected")
    }

    func test_deleteVaultRows_batchedAcrossChunkBoundary() async throws {
        // 205 ids crosses the 200-per-statement chunk line.
        let store = VaultStore()
        let when = Date(timeIntervalSince1970: 1_000)
        let rows = (0..<205).map { row(inode: Int64($0 + 1), id: "m\($0)@x", vaultedAt: when) }
        try await store.recordBatch(rows)
        var count = try await store.rowCount()
        XCTAssertEqual(count, 205)
        try await store.deleteVaultRows(forMessageIDs: (0..<203).map { "m\($0)@x" })
        count = try await store.rowCount()
        XCTAssertEqual(count, 2)
    }
}
