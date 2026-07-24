import XCTest
@testable import Vireo

/// The DR round-trip against the Dovecot fixture — the leg no local rehearsal
/// can prove (BACKUPS.md §2.4): after a bulk restore, the next sync's
/// `Push New` must upload every restored message back to the server exactly
/// once. The local 100k rehearsal (`DRRestoreRehearsalTests`) proves scale;
/// this proves the server half of the story at a scale that still crosses
/// multiple restore chunks.
///
/// Gated on the same VIREO_IMAP_FIXTURE=1 as the rest of the Integration
/// suite (run via `scripts/integration-test.sh`). Corpus size defaults to
/// 2,000 (4 restore chunks) — dial with VIREO_DR_ROUNDTRIP_COUNT.
///
/// Hermeticity on the SHARED fixture server: every Message-ID carries this
/// run's unique prefix, all server-side assertions count by that prefix
/// (`imapctl count-id`), and the corpus is purged in tearDown — the seed
/// corpus and other tests' messages are never touched, and they never
/// pollute our counts.
final class DRRestoreIntegrationTests: XCTestCase {

    private var tempRoot: URL!
    private var server: MailServer!
    private var account: Account!
    private var prefix: String!
    private let runner = MbsyncRunner()
    private let notmuch = NotmuchClient()

    private static var messageCount: Int {
        ProcessInfo.processInfo.environment["VIREO_DR_ROUNDTRIP_COUNT"].flatMap(Int.init) ?? 2_000
    }

    override func setUpWithError() throws {
        try XCTSkipUnless(IMAPFixture.isEnabled, IMAPFixture.skipMessage)
        // realpath(3)'d (VaultKeeperTests.setUp's lesson): the vault's
        // folderLocation prefix checks compare enumerator output (resolved,
        // /private/var/…) against maildirRoot — an unresolved /var/folders/…
        // override silently vaults NOTHING. The sync-loop tests survive the
        // unresolved form only because they never vault.
        let resolvedTmp: String = {
            let raw = FileManager.default.temporaryDirectory.path
            guard let real = realpath(raw, nil) else { return raw }
            defer { free(real) }
            return String(cString: real)
        }()
        tempRoot = URL(fileURLWithPath: resolvedTmp, isDirectory: true)
            .appendingPathComponent("vireo-drrt-\(UUID().uuidString.lowercased().prefix(8))", isDirectory: true)
        prefix = IMAPFixture.uniqueID("drrt")
        server = MailServer(name: "Fixture",
                            imapHost: IMAPFixture.host, imapPort: Int(IMAPFixture.port),
                            smtpHost: IMAPFixture.host, smtpPort: 1587,
                            imapTLSType: "None")
        account = Account(displayName: "Fixture", address: "vireo@vireo.test",
                          username: IMAPFixture.username, server: server.name,
                          maildir: "fixture", keychainService: "VireoTests",
                          authMethod: .password)

        let support = tempRoot.appendingPathComponent("support", isDirectory: true)
        let mail = tempRoot.appendingPathComponent("Mail", isDirectory: true)
        try FileManager.default.createDirectory(at: mail, withIntermediateDirectories: true)
        BundledTools.supportDirectoryOverride = support
        MbsyncConfig.maildirRootOverride = mail.path
        VaultStore.databaseURLOverride = support.appendingPathComponent("dr-roundtrip.sqlite")
        PurgatoryEngine.massLossBannerHook = { _, _ in }   // no real banners from a test

        let tokenURL = MbsyncConfig.tokenURL(for: account)
        try FileManager.default.createDirectory(at: tokenURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try IMAPFixture.password.write(to: tokenURL, atomically: true, encoding: .utf8)
    }

    override func tearDown() {
        // Leave the shared server the way we found it.
        if let prefix { _ = try? IMAPFixture.imapctl("purge", "INBOX", prefix) }
        BundledTools.supportDirectoryOverride = nil
        MbsyncConfig.maildirRootOverride = nil
        VaultStore.databaseURLOverride = nil
        PurgatoryEngine.massLossBannerHook = nil
        if let tempRoot { try? FileManager.default.removeItem(at: tempRoot) }
        super.tearDown()
    }

    private func syncAndIndex() async throws {
        try await runner.syncAll(servers: [server], accounts: [account])
        _ = try await runner.reindex()
    }

    /// Files under the account's INBOX maildir (cur + new) — the local
    /// no-duplicates check. Deliberately filesystem-truth, not a notmuch
    /// query: notmuch counts messages, and a duplicate FILE for a known
    /// message is exactly what it would hide.
    private func localInboxFileCount() -> Int {
        let root = "\(MbsyncConfig.maildirRoot)/\(account.maildir)/INBOX"
        return ["cur", "new"].reduce(0) { sum, sub in
            sum + ((try? FileManager.default.contentsOfDirectory(atPath: "\(root)/\(sub)"))?.count ?? 0)
        }
    }

    @MainActor
    func test_drRoundTrip_serverWipe_bulkRestore_pushNewReuploadsExactlyOnce() async throws {
        let n = Self.messageCount
        let store = VaultStore()
        let eng = PurgatoryEngine(
            notmuch: notmuch, vaultStore: store,
            hooks: .init(accounts: { [self.account] },
                         bumpInboxVersion: {},
                         reconcileIndex: { [self] in _ = try? await runner.reindex() },
                         reindexOnly: { [self] in _ = try? await runner.reindex() },
                         notifyOpFailed: { XCTFail("round trip must not surface failures: \($0)") }))

        // ── Seed + first sync ───────────────────────────────────────────────
        let seeded = try IMAPFixture.imapctl("bulk", "INBOX", prefix, String(n))
        XCTAssertEqual(seeded, String(n))
        try await syncAndIndex()
        let pulled = try await notmuch.count(.freeText("id:\"\(prefix!)-0@vireo.test\""), lane: .background)
        XCTAssertEqual(pulled, 1, "corpus must sync down")
        // The INBOX maildir also holds the fixture's seed corpus (3 messages)
        // and anything other tests left behind — local file assertions are
        // relative to this baseline, not absolute.
        let inboxBaseline = localInboxFileCount()

        // ── Vault + prime ───────────────────────────────────────────────────
        let vk = VaultKeeper(store: store, hooks: .init(vaultEnabled: { true }))
        await vk.vault(accounts: [account])
        _ = try await runner.reindex()
        let vaulted = try await store.rowCount()
        XCTAssertGreaterThanOrEqual(vaulted, n,
                                    "the corpus must vault before the wipe — 0 here means a path/fixture bug, and every later assertion would fail confusingly")
        await eng.reconcile()   // prime the watermark

        // ── The disaster: server loses the corpus ───────────────────────────
        let purged = try IMAPFixture.imapctl("purge", "INBOX", prefix)
        XCTAssertEqual(purged, String(n), "the wipe must remove the whole corpus server-side")
        try await syncAndIndex()   // Expunge Near deletes the local files
        await eng.reconcile()      // the sweep

        let purgatoried = try await notmuch.count(.tag(PurgatoryEngine.purgatoryTag), lane: .background)
        XCTAssertEqual(purgatoried, n, "every wiped message must land in Purgatory")

        // ── Bulk restore ────────────────────────────────────────────────────
        let ids = try await notmuch.messageIDs(matching: "tag:\(PurgatoryEngine.purgatoryTag)", lane: .background)
        XCTAssertEqual(ids.count, n)
        await eng.restoreToInbox(ids: ids)

        let stillPurgatoried = try await notmuch.count(.tag(PurgatoryEngine.purgatoryTag), lane: .background)
        XCTAssertEqual(stillPurgatoried, 0)
        XCTAssertEqual(localInboxFileCount(), inboxBaseline,
                       "one restored file per message before the upload sync (relative to the seed baseline)")

        // ── THE assertion: Push New re-uploads exactly once ─────────────────
        try await syncAndIndex()
        let serverCount = try IMAPFixture.imapctl("count-id", "INBOX", prefix)
        XCTAssertEqual(serverCount, String(n),
                       "the server must get every restored message back exactly once — " +
                       "fewer is data loss, more is the duplicate-upload bug")

        // A SECOND sync must be a steady-state no-op: the uploaded messages
        // come back down as themselves (mbsync pairs them by UID), never as
        // fresh copies.
        try await syncAndIndex()
        let serverCountAfter = try IMAPFixture.imapctl("count-id", "INBOX", prefix)
        XCTAssertEqual(serverCountAfter, String(n), "a follow-up sync must not re-upload")
        XCTAssertEqual(localInboxFileCount(), inboxBaseline, "…and must not duplicate local files")

        // And the reconcile must not sweep restored mail BACK into Purgatory —
        // the exact race the hardlink-first ordering exists to prevent, now
        // proven against a real server round-trip.
        await eng.reconcile()
        let reswept = try await notmuch.count(.tag(PurgatoryEngine.purgatoryTag), lane: .background)
        XCTAssertEqual(reswept, 0, "restored-and-reuploaded mail must never be re-purgatoried")

        await store.closeForTesting()
    }
}
