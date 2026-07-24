import XCTest
@testable import Vireo

/// BACKUPS.md Phase A, Stage 2 — the §3 edge-case matrix for the Fallen
/// reconcile: vault-only detection, moved-not-lost, tombstone honoring, and
/// the mass-loss banner. Same tier-2 fixture as `VaultKeeperTests` (scratch
/// maildir + the REAL bundled `notmuch`, no Docker/IMAP).
@MainActor
final class FallenEngineTests: XCTestCase {

    private var tempSupport: URL!
    private var tempMail: URL!
    private var tempDB: URL!

    override func setUp() {
        super.setUp()
        let id = UUID().uuidString
        // See VaultKeeperTests.setUp for why this must be realpath(3)'d, not
        // `.resolvingSymlinksInPath()` — the enumerator/maildir-prefix checks
        // downstream need the override to already be in resolved form.
        let resolvedTmp: String = {
            guard let real = realpath(NSTemporaryDirectory(), nil) else { return NSTemporaryDirectory() }
            defer { free(real) }
            return String(cString: real)
        }()
        tempSupport = URL(fileURLWithPath: resolvedTmp, isDirectory: true)
            .appendingPathComponent("vireo-fallen-\(id)", isDirectory: true)
        tempMail = tempSupport.appendingPathComponent("Mail", isDirectory: true)
        tempDB = tempSupport.appendingPathComponent("fallen-test.sqlite")
        try? FileManager.default.createDirectory(at: tempMail, withIntermediateDirectories: true)
        BundledTools.supportDirectoryOverride = tempSupport
        MbsyncConfig.maildirRootOverride = tempMail.path
        VaultStore.databaseURLOverride = tempDB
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

    private func notmuchNew() async throws {
        BundledTools.ensureNotmuchConfig()
        _ = try await Subprocess.run(BundledTools.path(for: "notmuch"), ["new"], env: BundledTools.childEnvironment)
    }

    /// `reindexOnly` (the per-chunk index pass) defaults to whatever
    /// `reconcileIndex` is: in production they're two different weights of the
    /// same single indexer, and in this fixture both are just `notmuch new`.
    /// Tests that pass a `reconcileIndex` therefore exercise the REAL restore
    /// ordering — hardlink → index → tag flip — rather than tagging against an
    /// unindexed hardlink.
    private func engine(notmuch: NotmuchClient, store: VaultStore, accounts: [Account] = [],
                        reconcileIndex: @escaping () async -> Void = {},
                        reindexOnly: (() async -> Void)? = nil,
                        notifyOpFailed: @escaping (String) -> Void = { _ in },
                        restoreProgress: @escaping ((done: Int, total: Int)?) -> Void = { _ in },
                        promptDestination: @escaping (Int) -> Void = { _ in }
    ) -> FallenEngine {
        FallenEngine(notmuch: notmuch, vaultStore: store,
                        hooks: .init(accounts: { accounts.isEmpty ? [self.account] : accounts },
                                    bumpInboxVersion: {},
                                    reconcileIndex: reconcileIndex,
                                    reindexOnly: reindexOnly ?? reconcileIndex,
                                    notifyOpFailed: notifyOpFailed,
                                    restoreProgress: restoreProgress,
                                    promptRestoreDestination: promptDestination))
    }

    /// Drive one message all the way to fallen-tagged, vault-only state
    /// (write → vault → prime the watermark → expunge the original → sweep),
    /// returning the live `NotmuchClient`/`VaultStore` the restore/delete
    /// tests act on. Shared setup for the Stage-3 restore/delete-forever
    /// tests below — the Stage-2 tests above build this sequence inline
    /// since each pins a different intermediate step.
    private func fallenMessage(id: String, reconcileIndex: @escaping () async -> Void = {},
                                    notifyOpFailed: @escaping (String) -> Void = { _ in }
    ) async throws -> (notmuch: NotmuchClient, store: VaultStore, engine: FallenEngine) {
        let orig = try writeMessage(messageID: id)
        try await notmuchNew()
        let notmuch = NotmuchClient()
        let store = VaultStore()
        let vk = VaultKeeper(store: store, hooks: .init(vaultEnabled: { true }))
        await vk.vault(accounts: [account])
        try await notmuchNew()

        let eng = engine(notmuch: notmuch, store: store,
                         reconcileIndex: reconcileIndex, notifyOpFailed: notifyOpFailed)
        await eng.reconcile()   // prime the watermark

        try FileManager.default.removeItem(atPath: orig)
        try await notmuchNew()
        await eng.reconcile()   // sweeps it into Fallen

        return (notmuch, store, eng)
    }

    /// The CURRENT on-disk vault file for an id, resolved live via notmuch —
    /// never the sidecar's `vault_path` verbatim. `[maildir]
    /// synchronize_flags=true` renames a message's indexed files (vault copy
    /// included) the moment notmuch reconciles the bare vault filename
    /// against the message's tags, so the recorded path can already be stale
    /// by the time a test (or `FallenEngine` itself) looks it up. Mirrors
    /// `FallenEngine.vaultFiles(among:)`'s own resolution.
    private func currentVaultFile(notmuch: NotmuchClient, id: String) async throws -> String? {
        let files = try await notmuch.files(matching: NotmuchClient.unexcludedSelector(forMessageID: id))
        return FallenEngine.vaultFiles(among: files).first
    }

    // MARK: - Rule 3: vault-only → Fallen

    /// The 0.0.52 → 0.0.53 tag rename: a store carrying the legacy
    /// `vireo::purgatory` tag is retagged to `vireo::fallen` by the first
    /// reconcile of the run, exactly once — the nest query, action lockdown,
    /// and restore machinery all key on the new tag from then on.
    func test_legacyPurgatoryTag_isMigratedToFallen_onFirstReconcile() async throws {
        let id = "legacy-tagged@vireo.test"
        _ = try writeMessage(messageID: id)
        try await notmuchNew()
        let notmuch = NotmuchClient()
        // A 0.0.52 store: the message carries the OLD tag.
        try await notmuch.tag(add: ["vireo::purgatory"], remove: ["inbox"], matching: "id:\(id)")

        let eng = engine(notmuch: notmuch, store: VaultStore())
        await eng.reconcile()

        let msg = try await notmuch.show(messageID: id)
        XCTAssertTrue(msg.tags.contains(FallenEngine.fallenTag), "legacy tag must migrate to vireo::fallen")
        XCTAssertFalse(msg.tags.contains("vireo::purgatory"), "the legacy tag must be removed")
    }

    func test_vaultOnlyMessage_getsTaggedFallen_inboxRemoved_otherTagsIntact() async throws {
        let id = "vault-only@vireo.test"
        _ = try writeMessage(messageID: id)
        try await notmuchNew()

        let notmuch = NotmuchClient()
        let store = VaultStore()
        try await notmuch.tag(add: ["flagged"], matching: NotmuchClient.idTerm(id))

        let vk = VaultKeeper(store: store, hooks: .init(vaultEnabled: { true }))
        await vk.vault(accounts: [account])
        try await notmuchNew()   // index the fresh vault copy

        let eng = engine(notmuch: notmuch, store: store)
        await eng.reconcile()   // primes the watermark — must NOT act yet

        // The server's expunge: the original file is gone, only the vault copy
        // survives. Resolve its CURRENT path via notmuch rather than the
        // write-time path — tagging can flag-rename the file
        // (`[maildir] synchronize_flags=true`), the same mbsync-style rename
        // `VaultKeeperTests` pins for the vault side.
        let liveFiles = try await notmuch.files(matching: NotmuchClient.idTerm(id))
        for f in liveFiles where !f.contains("/Vault/") {
            try FileManager.default.removeItem(atPath: f)
        }
        try await notmuchNew()

        await eng.reconcile()

        let msg = try await notmuch.show(messageID: id)
        XCTAssertTrue(msg.tags.contains(FallenEngine.fallenTag), "vault-only mail must be tagged fallen")
        XCTAssertFalse(msg.tags.contains("inbox"), "fallen mail must lose the inbox tag")
        XCTAssertTrue(msg.tags.contains("flagged"), "unrelated tags must survive untouched")
    }

    /// Stage 4 cross-stage check (BACKUPS-IMPL.md): `vaultEnabled=false` must
    /// only gate `VaultKeeper`'s own link pass (already pinned by
    /// `VaultKeeperTests.test_vaultDisabled_passIsANoOp`) — it must NOT make
    /// `FallenEngine.reconcile()` unsafe against a vault that already has
    /// content from before the toggle. `FallenEngine` takes no
    /// `vaultEnabled` hook at all; this pins that its behavior is unaffected
    /// (no crash, correct — not spurious — tagging) regardless of the flag's
    /// current value.
    func test_vaultDisabled_fallenReconcile_stillRunsSafelyAgainstExistingVault() async throws {
        let id = "toggled-off-after-vaulting@vireo.test"
        let orig = try writeMessage(messageID: id)
        try await notmuchNew()

        let notmuch = NotmuchClient()
        let store = VaultStore()

        // Vault it while enabled (as if it had been vaulted before the user
        // flipped the setting off).
        let vkEnabled = VaultKeeper(store: store, hooks: .init(vaultEnabled: { true }))
        await vkEnabled.vault(accounts: [account])
        try await notmuchNew()

        let eng = engine(notmuch: notmuch, store: store)
        await eng.reconcile()   // primes the watermark

        // Now the user disables the vault. A disabled VaultKeeper pass must
        // be a pure no-op against the ALREADY-vaulted content...
        let vkDisabled = VaultKeeper(store: store, hooks: .init(vaultEnabled: { false }))
        await vkDisabled.vault(accounts: [account])

        // ...and the server-side expunge + reconcile must still work exactly
        // as if the flag had stayed on: no crash, and the message correctly
        // (not spuriously) lands in Fallen because it genuinely has no
        // non-vault file left.
        try FileManager.default.removeItem(atPath: orig)
        try await notmuchNew()
        await eng.reconcile()

        let msg = try await notmuch.show(messageID: id)
        XCTAssertTrue(msg.tags.contains(FallenEngine.fallenTag),
                     "reconcile must still correctly detect vault-only mail while vaultEnabled=false")
        XCTAssertFalse(msg.tags.contains("inbox"))

        let vaultPaths = try await store.vaultPaths(forMessageID: id)
        XCTAssertEqual(vaultPaths.count, 1, "the disabled pass must not have touched the existing vault row")
    }

    // MARK: - Rule 1: moved, not lost

    func test_messageMovedToAnotherFolder_isUntouched() async throws {
        let id = "moved@vireo.test"
        let path = try writeMessage(folder: "INBOX", messageID: id)
        try await notmuchNew()

        let notmuch = NotmuchClient()
        let store = VaultStore()
        let vk = VaultKeeper(store: store, hooks: .init(vaultEnabled: { true }))
        await vk.vault(accounts: [account])
        try await notmuchNew()

        let eng = engine(notmuch: notmuch, store: store)
        await eng.reconcile()   // prime

        // Simulate the server moving the message: the INBOX copy relocates to
        // Archive instead of being expunged — a non-vault file still exists.
        let archiveDir = tempMail.appendingPathComponent("acct/Archive/cur", isDirectory: true)
        try FileManager.default.createDirectory(at: archiveDir, withIntermediateDirectories: true)
        try FileManager.default.moveItem(atPath: path,
                                         toPath: archiveDir.appendingPathComponent((path as NSString).lastPathComponent).path)
        try await notmuchNew()

        await eng.reconcile()

        let msg = try await notmuch.show(messageID: id)
        XCTAssertFalse(msg.tags.contains(FallenEngine.fallenTag),
                       "a message with a surviving non-vault file must never be fallen")
    }

    // MARK: - Trash/Spam-only mail (excluded tags) must not be mistaken for vault-only

    func test_messageOnlyInTrash_isUntouched_unexcludedQuerySeesIt() async throws {
        let id = "trash-only@vireo.test"
        try writeMessage(folder: "Trash", messageID: id)
        try await notmuchNew()
        let notmuch = NotmuchClient()
        try await notmuch.tag(add: ["deleted"], remove: ["inbox"], matching: NotmuchClient.idTerm(id))

        let store = VaultStore()
        let eng = engine(notmuch: notmuch, store: store)
        await eng.reconcile()   // prime — nothing to act on yet regardless

        // Re-tag to force a lastmod bump so this id becomes a candidate.
        try await notmuch.tag(add: ["flagged"], matching: "\(NotmuchClient.idTerm(id)) and (tag:deleted or not tag:deleted)")
        await eng.reconcile()

        // `show`/bare `id:` both apply notmuch's default deleted/spam
        // exclusion, so a trashed message must be checked the same way the
        // engine itself does — via the unexcluded selector.
        let selector = NotmuchClient.unexcludedSelector(forMessageID: id)
        let fallen = try await notmuch.count(.freeText("(\(selector)) and tag:vireo::fallen"))
        XCTAssertEqual(fallen, 0,
                      "a message still physically in Trash — deleted-tagged though it is — must not be fallen")
    }

    // MARK: - Rule 2: tombstoned → honored, never fallen

    func test_tombstonedID_vaultFileAndSidecarRowsRemoved_notTagged_tombstoneDropped() async throws {
        let id = "tombstoned@vireo.test"
        let path = try writeMessage(messageID: id)
        try await notmuchNew()

        let notmuch = NotmuchClient()
        let store = VaultStore()
        let vk = VaultKeeper(store: store, hooks: .init(vaultEnabled: { true }))
        await vk.vault(accounts: [account])
        try await notmuchNew()

        let eng = engine(notmuch: notmuch, store: store)
        await eng.reconcile()   // prime

        try await store.writeTombstones([id], reason: "test: emptied folder")
        try FileManager.default.removeItem(atPath: path)
        try await notmuchNew()

        await eng.reconcile()

        let remaining = try await store.tombstonedIDs(among: [id])
        XCTAssertTrue(remaining.isEmpty, "an honored tombstone must be dropped")
        let rows = try await store.rowCount()
        XCTAssertEqual(rows, 0, "the vault's sidecar row must be removed once the tombstone is honored")

        // The vault file is gone from disk — a fresh `notmuch new` must drop
        // the now-file-less message from the index entirely.
        try await notmuchNew()
        let files = try await notmuch.files(matching: NotmuchClient.unexcludedSelector(forMessageID: id))
        XCTAssertTrue(files.isEmpty, "the vault copy must actually be deleted from disk")
    }

    // MARK: - Re-sweep idempotency (2026-07-23 storm fix)

    /// The core regression: a candidate can re-surface on a later pass
    /// whenever its lastmod is bumped for a reason OTHER than newly going
    /// vault-only (an unrelated tag write here stands in for the
    /// `synchronize_flags` rename the real storm traced to). Once a message
    /// already carries `vireo::fallen`, a second reconcile must be a
    /// true no-op: no further hook call, no further tag write attempt.
    func test_reconcile_reSweepOfAlreadyFallenMessage_isSilentNoOp() async throws {
        let id = "resweep@vireo.test"
        let orig = try writeMessage(messageID: id)
        try await notmuchNew()

        let notmuch = NotmuchClient()
        let store = VaultStore()
        let vk = VaultKeeper(store: store, hooks: .init(vaultEnabled: { true }))
        await vk.vault(accounts: [account])
        try await notmuchNew()

        var bumpCount = 0
        let eng = FallenEngine(notmuch: notmuch, vaultStore: store, hooks: .init(
            accounts: { [self.account] }, bumpInboxVersion: { bumpCount += 1 }))
        await eng.reconcile()   // prime

        try FileManager.default.removeItem(atPath: orig)
        try await notmuchNew()
        await eng.reconcile()   // genuinely sweeps it into Fallen
        XCTAssertEqual(bumpCount, 1, "the real tagging pass must bump inbox version exactly once")

        let taggedAfterFirstSweep = try await notmuch.show(messageID: id)
        XCTAssertTrue(taggedAfterFirstSweep.tags.contains(FallenEngine.fallenTag))

        // Bump this id's lastmod for an unrelated reason — it must re-enter
        // the candidate set (that's the watermark design working correctly)
        // without re-triggering any fallen-tagging side effect.
        try await notmuch.tag(add: ["flagged"], matching: NotmuchClient.idTerm(id))
        await eng.reconcile()

        XCTAssertEqual(bumpCount, 1,
                      "a re-swept already-fallen id must not bump inbox version again")
        let msg = try await notmuch.show(messageID: id)
        XCTAssertTrue(msg.tags.contains(FallenEngine.fallenTag), "must remain fallen")
        XCTAssertTrue(msg.tags.contains("flagged"), "the unrelated tag that bumped lastmod must be untouched")
    }

    /// The mass-loss-count-inflation shape the storm fix specifically
    /// guards against: a pass that mixes re-swept already-fallen ids
    /// (stale candidates from an incidental lastmod bump) with genuinely
    /// new ones must count ONLY the new ones toward the mass-loss
    /// threshold — otherwise stale re-sweeps can push a small genuine loss
    /// over the threshold and fire a false banner.
    func test_massLoss_reSweptAlreadyFallenIDs_notCountedTowardThreshold() async throws {
        // 30 total messages → threshold = min(50, 30/10) = 3.
        var paths: [String] = []
        for i in 0..<30 { paths.append(try writeMessage(messageID: "acct-msg-\(i)@vireo.test")) }
        try await notmuchNew()

        let notmuch = NotmuchClient()
        let store = VaultStore()
        let vk = VaultKeeper(store: store, hooks: .init(vaultEnabled: { true }))
        await vk.vault(accounts: [account])
        try await notmuchNew()

        let eng = engine(notmuch: notmuch, store: store)
        await eng.reconcile()   // prime

        // First genuine loss: 2 messages go vault-only — under the
        // threshold of 3, so no banner yet.
        let firstLoss = Array(paths[0..<2])
        for p in firstLoss { try FileManager.default.removeItem(atPath: p) }
        try await notmuchNew()

        var calls: [(String, Int)] = []
        FallenEngine.massLossBannerHook = { account, count in calls.append((account, count)) }
        await eng.reconcile()
        XCTAssertEqual(calls.count, 0, "2 under a threshold of 3 must not bank a banner")

        let firstIDs = (0..<2).map { "acct-msg-\($0)@vireo.test" }
        for id in firstIDs {
            let msg = try await notmuch.show(messageID: id)
            XCTAssertTrue(msg.tags.contains(FallenEngine.fallenTag))
        }

        // Bump the already-fallen pair's lastmod incidentally (stands
        // in for the storm's synchronize_flags rename), AND cause 2 MORE
        // genuinely new messages to go vault-only in the SAME pass. Old
        // (buggy) behavior recomputes toFallen as all 4 candidates
        // (2 stale + 2 new) → 4 > 3 → false mass-loss banner. Fixed
        // behavior must see only the 2 genuinely new arrivals.
        try await notmuch.tag(add: ["flagged"], matching: AppState.idSelector(firstIDs))
        let secondLoss = Array(paths[2..<4])
        for p in secondLoss { try FileManager.default.removeItem(atPath: p) }
        try await notmuchNew()

        await eng.reconcile()
        XCTAssertEqual(calls.count, 0,
                      "2 genuinely-new losses must still read as 2 (not 4) against the threshold of 3")
    }

    // MARK: - Rule 1, global: moved-not-lost across ACCOUNTS

    /// The self-send shape from the 2026-07-23 live-test forensics: a
    /// message can have a copy that lives in a DIFFERENT account's maildir
    /// (e.g. a Sent-folder copy in the sending account, its Inbox copy
    /// expunged from the receiving account). Rule 1's file check is a bare
    /// `id:` query — global across the whole notmuch database, never
    /// scoped to one account's maildir path — so this must never be
    /// fallen as long as ANY account still holds a non-vault file.
    func test_selfSendShapedMessage_liveCopyInAnotherAccount_neverFallen() async throws {
        let otherAccount = Account(displayName: "Other", address: "other@x.example", username: "other",
                                   server: "S", maildir: "other-acct", keychainService: "O",
                                   authMethod: .password)
        let id = "self-send@vireo.test"

        // The "received" copy, in the primary test account — this is the
        // one that gets vaulted and later expunged.
        _ = try writeMessage(folder: "INBOX", messageID: id)

        // The "sent" copy, in a SECOND account's maildir — never vaulted,
        // never touched; it must be enough on its own to block Rule 3.
        let sentDir = tempMail.appendingPathComponent("other-acct/Sent/cur", isDirectory: true)
        try FileManager.default.createDirectory(at: sentDir, withIntermediateDirectories: true)
        let sentName = MaildirMessage.uniqueFilename()
        let sentPath = sentDir.appendingPathComponent(sentName).path
        try """
        From: Sender <sender@example.com>
        To: someone@example.com
        Subject: Test
        Message-ID: <\(id)>
        Date: Mon, 1 Jan 2026 00:00:00 +0000

        Body.
        """.write(toFile: sentPath, atomically: true, encoding: .utf8)
        try await notmuchNew()

        let notmuch = NotmuchClient()
        let store = VaultStore()
        let vk = VaultKeeper(store: store, hooks: .init(vaultEnabled: { true }))
        await vk.vault(accounts: [account, otherAccount])
        try await notmuchNew()

        let eng = engine(notmuch: notmuch, store: store, accounts: [account, otherAccount])
        await eng.reconcile()   // prime

        // The receiving account's copy is expunged — but the sent copy in
        // the OTHER account is still live.
        let receivedFiles = try await notmuch.files(matching: NotmuchClient.idTerm(id))
        for f in receivedFiles where f.contains("/acct/") && !f.contains("/Vault/") {
            try FileManager.default.removeItem(atPath: f)
        }
        try await notmuchNew()

        await eng.reconcile()

        let msg = try await notmuch.show(messageID: id)
        XCTAssertFalse(msg.tags.contains(FallenEngine.fallenTag),
                       "a live copy in ANY account's maildir must block fallen, not just the same account's")
    }

    func test_massLossThreshold_isMinOf50AndTenPercent() {
        XCTAssertEqual(FallenEngine.massLossThreshold(accountMessageCount: 10_000), 50)
        XCTAssertEqual(FallenEngine.massLossThreshold(accountMessageCount: 200), 20)
        XCTAssertEqual(FallenEngine.massLossThreshold(accountMessageCount: 0), 0)
    }

    func test_massLoss_overThreshold_requestsBannerOnce() async throws {
        // 3 messages, account "total" will be tiny (threshold 0) — any loss > 0 fires.
        var paths: [String] = []
        for i in 0..<3 {
            paths.append(try writeMessage(messageID: "mass-\(i)@vireo.test"))
        }
        try await notmuchNew()

        let notmuch = NotmuchClient()
        let store = VaultStore()
        let vk = VaultKeeper(store: store, hooks: .init(vaultEnabled: { true }))
        await vk.vault(accounts: [account])
        try await notmuchNew()

        let eng = engine(notmuch: notmuch, store: store)
        await eng.reconcile()   // prime

        for p in paths { try FileManager.default.removeItem(atPath: p) }
        try await notmuchNew()

        var calls: [(String, Int)] = []
        FallenEngine.massLossBannerHook = { account, count in calls.append((account, count)) }

        await eng.reconcile()

        XCTAssertEqual(calls.count, 1, "one mass-loss banner per account per reconcile pass over threshold")
        XCTAssertEqual(calls.first?.0, account.address)
        XCTAssertEqual(calls.first?.1, 3)
    }

    func test_underThreshold_noBannerRequested() async throws {
        // 20 total messages, only 1 goes vault-only — threshold is
        // min(50, 20/10) = 2, so a single loss must NOT fire the banner.
        var paths: [String] = []
        for i in 0..<20 {
            paths.append(try writeMessage(messageID: "bulk-\(i)@vireo.test"))
        }
        try await notmuchNew()

        let notmuch = NotmuchClient()
        let store = VaultStore()
        let vk = VaultKeeper(store: store, hooks: .init(vaultEnabled: { true }))
        await vk.vault(accounts: [account])
        try await notmuchNew()

        let eng = engine(notmuch: notmuch, store: store)
        await eng.reconcile()   // prime

        try FileManager.default.removeItem(atPath: paths[0])   // just the one
        try await notmuchNew()

        var calls = 0
        FallenEngine.massLossBannerHook = { _, _ in calls += 1 }
        await eng.reconcile()

        XCTAssertEqual(calls, 0, "a loss under the per-account threshold must not post the banner")
    }

    func test_bannerFiresAtMostOncePerAccountPerRun_evenAcrossMultiplePasses() async throws {
        var paths: [String] = []
        for i in 0..<3 {
            paths.append(try writeMessage(messageID: "run-\(i)@vireo.test"))
        }
        try await notmuchNew()

        let notmuch = NotmuchClient()
        let store = VaultStore()
        let vk = VaultKeeper(store: store, hooks: .init(vaultEnabled: { true }))
        await vk.vault(accounts: [account])
        try await notmuchNew()

        let eng = engine(notmuch: notmuch, store: store)
        await eng.reconcile()   // prime

        for p in paths { try FileManager.default.removeItem(atPath: p) }
        try await notmuchNew()

        var calls = 0
        FallenEngine.massLossBannerHook = { _, _ in calls += 1 }
        await eng.reconcile()
        XCTAssertEqual(calls, 1)

        // A second pass with nothing new to sweep (lastmod hasn't advanced)
        // must not re-fire for the SAME engine instance / app run.
        await eng.reconcile()
        XCTAssertEqual(calls, 1, "at most one banner per account per app run")
    }

    // MARK: - Stage 3: Restore to Inbox (BACKUPS.md §2.4)

    func test_restoreToInbox_roundTrip_hardlinksIntoInboxNew_flipsTags_keepsVaultCopy() async throws {
        let id = "restore-me@vireo.test"
        let (notmuch, store, eng) = try await fallenMessage(
            id: id, reconcileIndex: { try? await self.notmuchNew() })

        let before = try await notmuch.show(messageID: id)
        XCTAssertTrue(before.tags.contains(FallenEngine.fallenTag), "setup sanity: must start fallen")

        await eng.restoreToInbox(ids: [id])

        let after = try await notmuch.show(messageID: id)
        XCTAssertTrue(after.tags.contains("inbox"), "restore must add tag:inbox")
        XCTAssertFalse(after.tags.contains(FallenEngine.fallenTag), "restore must drop the fallen tag")

        let inboxNew = tempMail.appendingPathComponent("acct/INBOX/new", isDirectory: true)
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: inboxNew.path)) ?? []
        XCTAssertEqual(entries.count, 1, "restore must hardlink exactly one fresh file into INBOX/new")

        let vaultPaths = try await store.vaultPaths(forMessageID: id)
        XCTAssertEqual(vaultPaths.count, 1, "the sidecar row must be untouched")
        let currentVault = try await currentVaultFile(notmuch: notmuch, id: id)
        XCTAssertNotNil(currentVault, "the vault copy must survive a restore — it's the backup, not a one-shot")
        XCTAssertTrue(FileManager.default.fileExists(atPath: currentVault ?? ""))
    }

    /// Stage 4 cross-stage check (BACKUPS-IMPL.md): a subsequent `VaultKeeper`
    /// pass after a restore must not double-vault the restored file.
    /// `restoreToInbox` hardlinks the VAULT file itself into `INBOX/new`
    /// (BACKUPS.md §2.4 — "keep the vault copy after restore... the restored
    /// file is a new inode" refers to the inode being new to the *account*
    /// maildir, but restore's own hardlink means the restored file and the
    /// vault copy in fact share one inode). That inode is already present in
    /// `VaultStore.knownInodes()`, so the inode-keyed dedup (Stage 1's
    /// PRIMARY key, checked before the id+sha secondary key ever runs) must
    /// make the next `VaultKeeper` pass over `INBOX` a complete no-op for
    /// this message: no new sidecar row, no new hardlink, no second file
    /// under the vault tree.
    func test_restoreToInbox_thenVaultKeeperPass_doesNotDoubleVault() async throws {
        let id = "restore-then-revault@vireo.test"
        let (notmuch, store, eng) = try await fallenMessage(
            id: id, reconcileIndex: { try? await self.notmuchNew() })

        let vaultPathsBefore = try await store.vaultPaths(forMessageID: id)
        XCTAssertEqual(vaultPathsBefore.count, 1, "setup sanity: exactly one vault row before restore")
        let rowCountBefore = try await store.rowCount()

        await eng.restoreToInbox(ids: [id])

        // The restored INBOX/new file shares the vault copy's inode (restore
        // hardlinks FROM the vault), so it's already a "known inode" — the
        // next VaultKeeper pass must recognize that and do nothing further.
        let vk = VaultKeeper(store: store, hooks: .init(vaultEnabled: { true }))
        await vk.vault(accounts: [account])

        let vaultPathsAfter = try await store.vaultPaths(forMessageID: id)
        XCTAssertEqual(vaultPathsAfter, vaultPathsBefore,
                       "the vault path must be untouched — no re-vaulting of an already-known inode")

        let rowCountAfter = try await store.rowCount()
        XCTAssertEqual(rowCountAfter, rowCountBefore,
                       "no new sidecar row — the restored file's inode was already known to the vault")

        let vaultRoot = tempMail.appendingPathComponent("Vault", isDirectory: true)
        let vaultFileCount = try countFilesRecursively(at: vaultRoot)
        XCTAssertEqual(vaultFileCount, 1,
                       "only one physical file should exist under the vault tree for this message's content")
    }

    private func countFilesRecursively(at url: URL) throws -> Int {
        guard let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey]) else { return 0 }
        var count = 0
        for case let fileURL as URL in e {
            let values = try fileURL.resourceValues(forKeys: [.isRegularFileKey])
            if values.isRegularFile == true { count += 1 }
        }
        return count
    }

    func test_restoreToInbox_multiSelect_batchesThreeOrMoreMessages() async throws {
        let ids = (0..<3).map { "batch-restore-\($0)@vireo.test" }
        var origPaths: [String] = []
        for id in ids { origPaths.append(try writeMessage(messageID: id)) }
        try await notmuchNew()

        let notmuch = NotmuchClient()
        let store = VaultStore()
        let vk = VaultKeeper(store: store, hooks: .init(vaultEnabled: { true }))
        await vk.vault(accounts: [account])
        try await notmuchNew()

        let eng = engine(notmuch: notmuch, store: store, reconcileIndex: { try? await self.notmuchNew() })
        await eng.reconcile()   // prime
        for p in origPaths { try FileManager.default.removeItem(atPath: p) }
        try await notmuchNew()
        await eng.reconcile()   // sweeps all three into Fallen

        // One batched call, not a per-message loop — assert the FINAL state
        // for every id (the practical fallback the recon calls out when the
        // fixture can't directly count subprocess invocations).
        await eng.restoreToInbox(ids: ids)

        for id in ids {
            let msg = try await notmuch.show(messageID: id)
            XCTAssertTrue(msg.tags.contains("inbox"), "\(id) must be restored")
            XCTAssertFalse(msg.tags.contains(FallenEngine.fallenTag), "\(id) must lose the fallen tag")
        }
        let inboxNew = tempMail.appendingPathComponent("acct/INBOX/new", isDirectory: true)
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: inboxNew.path)) ?? []
        XCTAssertEqual(entries.count, 3, "every message in the batch must get its own hardlinked file")
    }

    /// Mixed-selection rule (Fallen action lockdown, 2026-07-23): the list's
    /// context menu decides which verbs to offer off the CLICKED thread + view
    /// context (the existing `isTrashed`/`spamAction` precedent), then applies
    /// the verb to the WHOLE multi-select `targets` array — never a filtered
    /// subset. That's safe here specifically because
    /// `AppState.restoreFromFallen(_ threads:)`/`deleteForeverFromFallen
    /// (_ threads:)` AND the selection's thread selector with
    /// `tag:vireo::fallen` before resolving message-ids (mirrored exactly
    /// below); a live thread swept into a mixed selection contributes ZERO
    /// ids and is never touched by the restore/delete-forever pass.
    func test_mixedSelection_threadSelectorAndFallenTag_touchesOnlyTaggedMessages() async throws {
        let fallenID = "mixed-fallen@vireo.test"
        let liveID = "mixed-live@vireo.test"
        let (notmuch, _, eng) = try await fallenMessage(id: fallenID)
        // An ordinary live message, never vaulted or fallen at all —
        // stands in for a live reply mixed into the same multi-select.
        _ = try writeMessage(messageID: liveID)
        try await notmuchNew()

        // AppState.restoreFromFallen(_ threads:)'s exact selector shape:
        // "(<thread selector>) and tag:vireo::fallen".
        let mixedSelector = "(id:\(fallenID) or id:\(liveID)) and tag:\(FallenEngine.fallenTag)"
        let ids = try await notmuch.messageIDs(matching: mixedSelector)
        XCTAssertEqual(ids, [fallenID], "the live thread must contribute zero ids")

        await eng.restoreToInbox(ids: ids)

        let restored = try await notmuch.show(messageID: fallenID)
        XCTAssertTrue(restored.tags.contains("inbox"), "the fallen message must be restored")
        XCTAssertFalse(restored.tags.contains(FallenEngine.fallenTag))

        // The live message keeps its normal `[new] tags=unread;inbox` state
        // exactly as written — never fallen-tagged, never touched by the
        // restore machinery meant for the OTHER message in the selection.
        let untouchedLive = try await notmuch.show(messageID: liveID)
        XCTAssertTrue(untouchedLive.tags.contains("inbox"), "unchanged — was never in the restore batch")
        XCTAssertFalse(untouchedLive.tags.contains(FallenEngine.fallenTag))
    }

    /// The 0.0.53 ordering change (BACKUPS.md §2.4): restore hardlinks and
    /// INDEXES before it flips any tag, so a failure has nothing to roll back —
    /// the message is simply never tagged. And an orphaned-account failure is
    /// not a dead end any more: it raises the destination-picker prompt
    /// (ratified 2026-07-24) with the rows durably parked behind it.
    func test_restoreToInbox_unresolvableAccount_neverTags_promptsForDestination() async throws {
        // The failure path exercised here is "no owning account resolves for
        // this vault path" — NOT a genuinely missing vault file: if the
        // vault file itself were gone with nothing hardlinked in its place,
        // the message would have zero backing files anywhere, and
        // `reconcileIndex()` (a real `notmuch new` in this fixture) would
        // correctly PRUNE it from the index outright. This is the realistic
        // failure shape: the vault copy survives; only the account lookup fails.
        let id = "broken-vault@vireo.test"
        var failures: [String] = []
        var prompts: [Int] = []
        let (notmuch, store, _) = try await fallenMessage(id: id)
        let otherAccount = Account(displayName: "Other", address: "o@x.example", username: "o",
                                   server: "S", maildir: "other-acct", keychainService: "O",
                                   authMethod: .password)
        let brokenEngine = engine(notmuch: notmuch, store: store, accounts: [otherAccount],
                                  reconcileIndex: { try? await self.notmuchNew() },
                                  notifyOpFailed: { failures.append($0) },
                                  promptDestination: { prompts.append($0) })

        await brokenEngine.restoreToInbox(ids: [id])

        let msg = try await notmuch.show(messageID: id)
        XCTAssertTrue(msg.tags.contains(FallenEngine.fallenTag),
                     "a failed restore must leave the message fallen-tagged")
        XCTAssertFalse(msg.tags.contains("inbox"),
                      "a failed restore must never leave tag:inbox on a message with no file anywhere")
        XCTAssertEqual(prompts, [1], "an orphaned failure raises the destination picker, once, with the count")
        XCTAssertTrue(failures.isEmpty, "orphaned mail gets the picker, not a dead-end notice")

        // The vault copy itself must be untouched by a failed restore, and the
        // parked row must survive (durably) behind the unanswered picker.
        let vaultPaths = try await store.vaultPaths(forMessageID: id)
        XCTAssertEqual(vaultPaths.count, 1)
        let orphaned = try await store.orphanedRestoreIDs()
        XCTAssertEqual(orphaned, [id])

        // A fresh launch with the picker still unanswered re-offers it.
        await brokenEngine.resumePendingRestore()
        XCTAssertEqual(prompts, [1, 1], "an unanswered picker must re-offer at the next launch")

        // The picker's answer: the chosen account adopts the message.
        await brokenEngine.retryOrphanedRestores(destMaildir: otherAccount.maildir)
        let restored = try await notmuch.show(messageID: id)
        XCTAssertTrue(restored.tags.contains("inbox"))
        XCTAssertFalse(restored.tags.contains(FallenEngine.fallenTag))
        let destNew = tempMail.appendingPathComponent("other-acct/INBOX/new", isDirectory: true)
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: destNew.path)) ?? []
        XCTAssertEqual(entries.count, 1, "the chosen account's INBOX must receive the hardlink")
        let failed = try await store.failedRestoreCount()
        XCTAssertEqual(failed, 0, "answering the picker drains the parked rows")
    }

    /// The picker's Cancel: parked rows are dropped, the messages stay safely
    /// fallen, and the next launch does NOT re-prompt.
    func test_orphanedRestore_cancel_dropsParkedRows_staysInFallen() async throws {
        let id = "cancel-orphan@vireo.test"
        var prompts: [Int] = []
        let (notmuch, store, _) = try await fallenMessage(id: id)
        let otherAccount = Account(displayName: "Other", address: "o@x.example", username: "o",
                                   server: "S", maildir: "other-acct", keychainService: "O",
                                   authMethod: .password)
        let eng = engine(notmuch: notmuch, store: store, accounts: [otherAccount],
                         reconcileIndex: { try? await self.notmuchNew() },
                         promptDestination: { prompts.append($0) })

        await eng.restoreToInbox(ids: [id])
        XCTAssertEqual(prompts, [1])
        await eng.cancelOrphanedRestores()

        let msg = try await notmuch.show(messageID: id)
        XCTAssertTrue(msg.tags.contains(FallenEngine.fallenTag), "cancel declines the restore; the mail stays put")
        let orphaned = try await store.orphanedRestoreIDs()
        XCTAssertTrue(orphaned.isEmpty)
        await eng.resumePendingRestore()
        XCTAssertEqual(prompts, [1], "a cancelled picker must not haunt the next launch")
    }

    /// §2.4's second verb: back into the folder the message was vaulted FROM.
    /// An Archive message returns to Archive — with NO inbox tag (restoring an
    /// archived message must not surface it in the inbox).
    func test_restoreToOriginalFolder_hardlinksIntoRecordedFolder_noInboxTag() async throws {
        let id = "orig-archive@vireo.test"
        let orig = try writeMessage(folder: "Archive", messageID: id)
        try await notmuchNew()
        let notmuch = NotmuchClient()
        let store = VaultStore()
        let vk = VaultKeeper(store: store, hooks: .init(vaultEnabled: { true }))
        await vk.vault(accounts: [account])
        try await notmuchNew()
        let eng = engine(notmuch: notmuch, store: store, reconcileIndex: { try? await self.notmuchNew() })
        await eng.reconcile()   // prime
        try FileManager.default.removeItem(atPath: orig)
        try await notmuchNew()
        await eng.reconcile()   // sweep

        await eng.restoreToOriginalFolder(ids: [id])

        let msg = try await notmuch.show(messageID: id)
        XCTAssertFalse(msg.tags.contains(FallenEngine.fallenTag), "restored — must leave Fallen")
        XCTAssertFalse(msg.tags.contains("inbox"), "an Archive restore must NOT gain tag:inbox")
        let archiveNew = tempMail.appendingPathComponent("acct/Archive/new", isDirectory: true)
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: archiveNew.path)) ?? []
        XCTAssertEqual(entries.count, 1, "the file must return to the folder it was vaulted from")
        let inboxNew = tempMail.appendingPathComponent("acct/INBOX/new", isDirectory: true)
        let inboxEntries = (try? FileManager.default.contentsOfDirectory(atPath: inboxNew.path)) ?? []
        XCTAssertTrue(inboxEntries.isEmpty, "nothing may leak into INBOX on an original-folder restore")
    }

    /// One restore batch spanning TWO accounts: each message must hardlink
    /// into ITS OWN account's `INBOX/new` — the owning account is resolved
    /// per-message from the vault path's account segment, never assumed
    /// batch-wide. (The DR rehearsals are single-account; this pins the
    /// multi-account permutation at unit scale.)
    func test_restore_batchSpanningTwoAccounts_routesEachMessageToItsOwnInbox() async throws {
        let acct2 = Account(displayName: "T2", address: "t2@x.example", username: "t2",
                            server: "S", maildir: "acct2", keychainService: "T2", authMethod: .password)
        let id1 = "two-acct-a@vireo.test", id2 = "two-acct-b@vireo.test"
        let orig1 = try writeMessage(messageID: id1)
        // writeMessage targets "acct/" — write the second account's file directly.
        let dir2 = tempMail.appendingPathComponent("acct2/INBOX/cur", isDirectory: true)
        try FileManager.default.createDirectory(at: dir2, withIntermediateDirectories: true)
        let orig2 = dir2.appendingPathComponent(MaildirMessage.uniqueFilename()).path
        try "From: s@example.com\nSubject: T\nMessage-ID: <\(id2)>\n\nBody 2.".write(
            toFile: orig2, atomically: true, encoding: .utf8)
        try await notmuchNew()

        let notmuch = NotmuchClient()
        let store = VaultStore()
        let vk = VaultKeeper(store: store, hooks: .init(vaultEnabled: { true }))
        await vk.vault(accounts: [account, acct2])
        try await notmuchNew()

        let eng = engine(notmuch: notmuch, store: store, accounts: [account, acct2],
                         reconcileIndex: { try? await self.notmuchNew() })
        await eng.reconcile()   // prime
        try FileManager.default.removeItem(atPath: orig1)
        try FileManager.default.removeItem(atPath: orig2)
        try await notmuchNew()
        await eng.reconcile()   // sweeps both

        await eng.restoreToInbox(ids: [id1, id2])

        for id in [id1, id2] {
            let msg = try await notmuch.show(messageID: id)
            XCTAssertTrue(msg.tags.contains("inbox"), "\(id) must be restored")
            XCTAssertFalse(msg.tags.contains(FallenEngine.fallenTag))
        }
        let new1 = (try? FileManager.default.contentsOfDirectory(
            atPath: tempMail.appendingPathComponent("acct/INBOX/new").path)) ?? []
        let new2 = (try? FileManager.default.contentsOfDirectory(
            atPath: tempMail.appendingPathComponent("acct2/INBOX/new").path)) ?? []
        XCTAssertEqual(new1.count, 1, "account 1's message must land in account 1's INBOX")
        XCTAssertEqual(new2.count, 1, "account 2's message must land in account 2's INBOX")
    }

    // MARK: - 0.0.53: chunked, resumable bulk restore (BACKUPS.md §2.4)

    /// Drive N messages to fallen-tagged, vault-only state in one pass —
    /// the multi-message analogue of `fallenMessage`, for the chunking
    /// tests (which need more messages than one chunk holds).
    private func fallenMessages(ids: [String], notifyOpFailed: @escaping (String) -> Void = { _ in },
                                     restoreProgress: @escaping ((done: Int, total: Int)?) -> Void = { _ in }
    ) async throws -> (notmuch: NotmuchClient, store: VaultStore, engine: FallenEngine) {
        var origs: [String] = []
        for id in ids { origs.append(try writeMessage(messageID: id)) }
        try await notmuchNew()
        let notmuch = NotmuchClient()
        let store = VaultStore()
        let vk = VaultKeeper(store: store, hooks: .init(vaultEnabled: { true }))
        await vk.vault(accounts: [account])
        try await notmuchNew()

        let eng = engine(notmuch: notmuch, store: store,
                         reconcileIndex: { try? await self.notmuchNew() },
                         notifyOpFailed: notifyOpFailed, restoreProgress: restoreProgress)
        await eng.reconcile()   // prime the watermark
        for p in origs { try FileManager.default.removeItem(atPath: p) }
        try await notmuchNew()
        await eng.reconcile()   // sweeps them all into Fallen
        return (notmuch, store, eng)
    }

    private func inboxNewEntries() -> [String] {
        let dir = tempMail.appendingPathComponent("acct/INBOX/new", isDirectory: true)
        return (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
    }

    /// The DR case in miniature: more messages than one chunk holds must all
    /// come back, and the queue must drain to empty.
    func test_restore_spansMultipleChunks_restoresEveryMessage_andDrainsTheQueue() async throws {
        FallenEngine.restoreChunkSizeOverride = 2
        defer { FallenEngine.restoreChunkSizeOverride = nil }

        let ids = (0..<5).map { "chunked-\($0)@vireo.test" }
        let (notmuch, store, eng) = try await fallenMessages(ids: ids)

        await eng.restoreToInbox(ids: ids)

        for id in ids {
            let msg = try await notmuch.show(messageID: id)
            XCTAssertTrue(msg.tags.contains("inbox"), "\(id) must be restored across the chunk boundary")
            XCTAssertFalse(msg.tags.contains(FallenEngine.fallenTag), "\(id) must lose the fallen tag")
        }
        XCTAssertEqual(inboxNewEntries().count, 5, "one hardlinked file per message, no duplicates")
        let pending = try await store.pendingRestoreCount()
        XCTAssertEqual(pending, 0, "a completed job drains its queue")
    }

    /// Progress is reported per chunk and its denominator covers the whole job,
    /// not just the chunk in hand — the footer bar must not restart at each chunk.
    func test_restore_reportsProgressPerChunk_thenClears() async throws {
        FallenEngine.restoreChunkSizeOverride = 2
        defer { FallenEngine.restoreChunkSizeOverride = nil }

        var reports: [(done: Int, total: Int)?] = []
        let ids = (0..<4).map { "progress-\($0)@vireo.test" }
        let (_, _, eng) = try await fallenMessages(ids: ids, restoreProgress: { reports.append($0) })

        await eng.restoreToInbox(ids: ids)

        let updates = reports.compactMap { $0 }
        XCTAssertEqual(updates.first?.total, 4, "the denominator is the whole job, not one chunk")
        XCTAssertEqual(updates.map(\.done), [0, 2], "one report per chunk, counting messages already landed")
        XCTAssertNil(reports.last ?? nil, "progress must clear when the job ends, or the footer bar sticks")
    }

    /// **The resume-idempotency test.** An interrupted job can leave a file
    /// hardlinked but not yet indexed; until it IS indexed the message still
    /// looks vault-only, so a naive resume would link a SECOND copy and the next
    /// sync would push a duplicate to the server. Resume therefore indexes
    /// before it processes anything.
    func test_resume_afterHardlinkWithoutIndex_doesNotDuplicateTheFile() async throws {
        let id = "interrupted@vireo.test"
        let (notmuch, store, eng) = try await fallenMessages(ids: [id])

        // Reproduce the crash state exactly: the id is still owed a restore, and
        // its vault file is ALREADY linked into INBOX/new but never indexed.
        try await store.enqueueRestore([id])
        let resolvedVault = try await currentVaultFile(notmuch: notmuch, id: id)
        let vaultPath = try XCTUnwrap(resolvedVault)
        let destDir = tempMail.appendingPathComponent("acct/INBOX/new", isDirectory: true).path
        _ = try MaildirMessage.hardlink(from: vaultPath, intoDir: destDir)
        XCTAssertEqual(inboxNewEntries().count, 1, "setup sanity: one unindexed file")

        await eng.resumePendingRestore()

        XCTAssertEqual(inboxNewEntries().count, 1,
                       "resume must recognise the already-linked file, not link a second copy")
        let msg = try await notmuch.show(messageID: id)
        XCTAssertTrue(msg.tags.contains("inbox"), "resume must still finish the job — tag flipped")
        XCTAssertFalse(msg.tags.contains(FallenEngine.fallenTag))
        let pending = try await store.pendingRestoreCount()
        XCTAssertEqual(pending, 0, "resume drains the queue it inherited")
    }

    /// Stop is Quit: the current chunk finishes, everything else stays queued,
    /// and a later resume picks up exactly where it left off.
    func test_stop_leavesRemainingWorkQueued_andResumeFinishesIt() async throws {
        FallenEngine.restoreChunkSizeOverride = 1
        defer { FallenEngine.restoreChunkSizeOverride = nil }

        let ids = (0..<3).map { "stopped-\($0)@vireo.test" }
        var eng: FallenEngine!
        // Stop at the FIRST report only — arming it for every report would also
        // stop the resume run below, which is the thing under test.
        var armed = true
        let (notmuch, store, built) = try await fallenMessages(
            ids: ids, restoreProgress: { _ in
                guard armed else { return }
                armed = false
                eng?.stopRestore()
            })
        eng = built

        await eng.restoreToInbox(ids: ids)

        let pendingAfterStop = try await store.pendingRestoreCount()
        XCTAssertEqual(pendingAfterStop, 2, "Stop must leave the untouched work queued, not drop it")
        let restoredCount = try await notmuch.count(.tag("inbox"), lane: .background)
        XCTAssertEqual(restoredCount, 1, "the chunk in flight when Stop landed still completes")

        await eng.resumePendingRestore()

        for id in ids {
            let msg = try await notmuch.show(messageID: id)
            XCTAssertTrue(msg.tags.contains("inbox"), "\(id) must be restored after resume")
        }
        let pendingAfterResume = try await store.pendingRestoreCount()
        XCTAssertEqual(pendingAfterResume, 0)
        XCTAssertEqual(inboxNewEntries().count, 3, "no duplicate files across the stop/resume seam")
    }

    /// A message that already has a live (non-vault) file but still carries the
    /// tag — another client put it back, or an earlier pass did — is finished by
    /// flipping the tag alone. It is neither a failure nor a second hardlink.
    func test_restore_messageAlreadyHavingALiveFile_flipsTagOnly_noSecondHardlink() async throws {
        let id = "already-live@vireo.test"
        var failures: [String] = []
        let (notmuch, _, eng) = try await fallenMessages(ids: [id], notifyOpFailed: { failures.append($0) })

        // Put a live copy back and INDEX it — now the message has a non-vault
        // file while still wearing the fallen tag.
        let resolvedVault = try await currentVaultFile(notmuch: notmuch, id: id)
        let vaultPath = try XCTUnwrap(resolvedVault)
        let destDir = tempMail.appendingPathComponent("acct/INBOX/new", isDirectory: true).path
        _ = try MaildirMessage.hardlink(from: vaultPath, intoDir: destDir)
        try await notmuchNew()

        await eng.restoreToInbox(ids: [id])

        XCTAssertEqual(inboxNewEntries().count, 1, "must not hardlink a second copy of a live message")
        XCTAssertTrue(failures.isEmpty, "an already-restored message is not a failure")
        let msg = try await notmuch.show(messageID: id)
        XCTAssertTrue(msg.tags.contains("inbox"))
        XCTAssertFalse(msg.tags.contains(FallenEngine.fallenTag))
    }

    // MARK: - Stage 3: Delete Forever (BACKUPS.md §2.3)

    func test_deleteForever_removesVaultFileAndSidecarRows_dropsTag() async throws {
        let id = "gone-forever@vireo.test"
        let (notmuch, store, eng) = try await fallenMessage(
            id: id, reconcileIndex: { try? await self.notmuchNew() })

        let currentVault = try await currentVaultFile(notmuch: notmuch, id: id)
        XCTAssertNotNil(currentVault)

        await eng.deleteForever(ids: [id])

        XCTAssertFalse(FileManager.default.fileExists(atPath: currentVault ?? ""), "the vault file must be unlinked")
        let remaining = try await store.vaultPaths(forMessageID: id)
        XCTAssertTrue(remaining.isEmpty, "the sidecar rows must be dropped")

        let files = try await notmuch.files(matching: NotmuchClient.unexcludedSelector(forMessageID: id))
        XCTAssertTrue(files.isEmpty, "no files must remain anywhere for a fully deleted message")
    }

    func test_allFallenIDs_returnsEveryTaggedID_forClearFallen() async throws {
        let idA = "clear-a@vireo.test"
        let idB = "clear-b@vireo.test"
        var paths: [String] = [try writeMessage(messageID: idA)]
        paths.append(try writeMessage(messageID: idB))
        try await notmuchNew()

        let notmuch = NotmuchClient()
        let store = VaultStore()
        let vk = VaultKeeper(store: store, hooks: .init(vaultEnabled: { true }))
        await vk.vault(accounts: [account])
        try await notmuchNew()

        let eng = engine(notmuch: notmuch, store: store)
        await eng.reconcile()   // prime
        for p in paths { try FileManager.default.removeItem(atPath: p) }
        try await notmuchNew()
        await eng.reconcile()

        let ids = Set(await eng.allFallenIDs())
        XCTAssertEqual(ids, Set([idA, idB]))
    }
}
