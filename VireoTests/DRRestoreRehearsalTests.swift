import XCTest
@testable import Vireo

/// The DR-scale restore rehearsal (BACKUPS.md §2.4's "restore ~100k messages
/// after a server wipe") — the test that gates ADVERTISING the DR flow, not a
/// unit test. Skipped unless `VIREO_DR_REHEARSAL=1`: at the default 100k it
/// generates a six-figure maildir and runs for tens of minutes, so it must
/// never slow the normal suite. Run it with:
///
///   TEST_RUNNER_VIREO_DR_REHEARSAL=1 \
///   TEST_RUNNER_VIREO_DR_REHEARSAL_COUNT=100000 \
///   xcodebuild -project Vireo.xcodeproj -scheme Vireo -derivedDataPath build/dd \
///     test -only-testing:VireoTests/DRRestoreRehearsalTests
///
/// (`TEST_RUNNER_`-prefixed variables are forwarded by xcodebuild into the
/// test process; COUNT defaults to 100_000 and can be dialed down for a quick
/// harness check.)
///
/// Same tier-2 fixture as `PurgatoryEngineTests` — scratch maildir + the REAL
/// bundled notmuch, no Docker/IMAP. What this proves that the unit tests
/// can't: chunk cost stays flat across ~200 chunks, the whole pipeline
/// (vault → sweep → restore) completes at scale, and nothing duplicates.
/// What it deliberately does NOT cover: the server round-trip (`Push New`
/// uploading the restored mail) — that's the Dovecot integration tier — and
/// UI liveness, which has no headless proxy.
///
/// Correctness is asserted HARD; timing is logged (and printed) but only
/// guarded LOOSELY — wall-clock assertions on shared CI hardware are flake
/// factories. The one timing invariant asserted is the one that matters
/// architecturally: the LAST chunk must not cost materially more than the
/// FIRST (per-chunk work must not grow with how much has already been
/// restored — the shape that would make 100k intractable).
@MainActor
final class DRRestoreRehearsalTests: XCTestCase {

    private var tempSupport: URL!
    private var tempMail: URL!

    private static var isEnabled: Bool {
        ProcessInfo.processInfo.environment["VIREO_DR_REHEARSAL"] == "1"
    }

    private static var messageCount: Int {
        ProcessInfo.processInfo.environment["VIREO_DR_REHEARSAL_COUNT"].flatMap(Int.init) ?? 100_000
    }

    override func setUpWithError() throws {
        try XCTSkipUnless(Self.isEnabled, "DR rehearsal is opt-in — set VIREO_DR_REHEARSAL=1")
        super.setUp()
        let id = UUID().uuidString
        // realpath(3)'d for the same reason as VaultKeeperTests.setUp — the
        // maildir-prefix checks downstream need the override pre-resolved.
        let resolvedTmp: String = {
            guard let real = realpath(NSTemporaryDirectory(), nil) else { return NSTemporaryDirectory() }
            defer { free(real) }
            return String(cString: real)
        }()
        tempSupport = URL(fileURLWithPath: resolvedTmp, isDirectory: true)
            .appendingPathComponent("vireo-dr-rehearsal-\(id)", isDirectory: true)
        tempMail = tempSupport.appendingPathComponent("Mail", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempMail, withIntermediateDirectories: true)
        BundledTools.supportDirectoryOverride = tempSupport
        MbsyncConfig.maildirRootOverride = tempMail.path
        VaultStore.databaseURLOverride = tempSupport.appendingPathComponent("dr-rehearsal.sqlite")
        PurgatoryEngine.massLossBannerHook = { _, _ in }   // no real banners from a rehearsal
    }

    override func tearDown() {
        BundledTools.supportDirectoryOverride = nil
        MbsyncConfig.maildirRootOverride = nil
        VaultStore.databaseURLOverride = nil
        PurgatoryEngine.massLossBannerHook = nil
        if let tempSupport { try? FileManager.default.removeItem(at: tempSupport) }
        super.tearDown()
    }

    private var account: Account {
        Account(displayName: "DR", address: "dr@x.example", username: "dr",
                server: "S", maildir: "acct", keychainService: "DR", authMethod: .password)
    }

    private func notmuchNew() async throws {
        BundledTools.ensureNotmuchConfig()
        _ = try await Subprocess.run(BundledTools.path(for: "notmuch"), ["new"], env: BundledTools.childEnvironment)
    }

    /// One phase's wall time, logged in a stable grep-able shape.
    private func phase<T>(_ name: String, _ body: () async throws -> T) async rethrows -> T {
        let start = Date()
        let result = try await body()
        let secs = Date().timeIntervalSince(start)
        print(String(format: "[dr-rehearsal] %@: %.1fs", name, secs))
        return result
    }

    func test_drScaleRestore_completes_flatChunkCost_noDuplicates() async throws {
        let n = Self.messageCount
        print("[dr-rehearsal] corpus size: \(n)")
        let fm = FileManager.default
        let curDir = tempMail.appendingPathComponent("acct/INBOX/cur", isDirectory: true)
        try fm.createDirectory(at: curDir, withIntermediateDirectories: true)

        // ── Generate ────────────────────────────────────────────────────────
        // Tiny but structurally real messages, written directly (per-file
        // helper calls are measurable overhead at 100k). Distinct subjects/
        // bodies so content-SHA dedup can't collapse anything.
        var origPaths: [String] = []
        origPaths.reserveCapacity(n)
        try await phase("generate \(n) messages") {
            for i in 0..<n {
                let name = MaildirMessage.uniqueFilename()
                let path = curDir.appendingPathComponent(name).path
                let eml = """
                From: Rehearsal <rehearsal@example.com>
                Subject: DR rehearsal message \(i)
                Message-ID: <dr-\(i)@vireo.rehearsal>
                Date: Mon, 1 Jan 2026 00:00:00 +0000

                Body \(i).
                """
                try eml.write(toFile: path, atomically: false, encoding: .utf8)
                origPaths.append(path)
            }
        }

        try await phase("initial notmuch new") { try await notmuchNew() }

        let notmuch = NotmuchClient()
        let store = VaultStore()

        // ── Vault ───────────────────────────────────────────────────────────
        try await phase("vault pass") {
            let vk = VaultKeeper(store: store, hooks: .init(vaultEnabled: { true }))
            await vk.vault(accounts: [account])
        }
        try await phase("post-vault notmuch new") { try await notmuchNew() }
        let vaulted = try await store.rowCount()
        XCTAssertEqual(vaulted, n, "every message must vault before the wipe")

        // ── Wipe + sweep (the disaster) ─────────────────────────────────────
        var progressLog: [(done: Int, total: Int, at: Date)] = []
        let eng = PurgatoryEngine(
            notmuch: notmuch, vaultStore: store,
            hooks: .init(accounts: { [self.account] },
                         bumpInboxVersion: {},
                         reconcileIndex: { try? await self.notmuchNew() },
                         reindexOnly: { try? await self.notmuchNew() },
                         notifyOpFailed: { XCTFail("rehearsal must not surface failures: \($0)") },
                         restoreProgress: { p in
                             if let p { progressLog.append((p.done, p.total, Date())) }
                         }))

        await phase("prime watermark") { await eng.reconcile() }
        try await phase("server wipe (delete \(n) originals)") {
            for p in origPaths { try fm.removeItem(atPath: p) }
        }
        try await phase("post-wipe notmuch new") { try await notmuchNew() }
        await phase("purgatory sweep") { await eng.reconcile() }

        let purgatoried = try await notmuch.count(.tag(PurgatoryEngine.purgatoryTag), lane: .background)
        XCTAssertEqual(purgatoried, n, "the sweep must purgatory the whole corpus")

        // ── Restore (the thing under rehearsal) ─────────────────────────────
        let ids = try await notmuch.messageIDs(matching: "tag:\(PurgatoryEngine.purgatoryTag)", lane: .background)
        XCTAssertEqual(ids.count, n)
        await phase("bulk restore of \(n)") { await eng.restoreToInbox(ids: ids) }

        // ── Correctness (asserted hard) ─────────────────────────────────────
        let stillPurgatoried = try await notmuch.count(.tag(PurgatoryEngine.purgatoryTag), lane: .background)
        XCTAssertEqual(stillPurgatoried, 0, "no message may be left behind in Purgatory")
        let inInbox = try await notmuch.count(.tag("inbox"), lane: .background)
        XCTAssertEqual(inInbox, n, "every message must be back in the inbox")

        let newDir = tempMail.appendingPathComponent("acct/INBOX/new", isDirectory: true)
        let restoredFiles = (try? fm.contentsOfDirectory(atPath: newDir.path)) ?? []
        XCTAssertEqual(restoredFiles.count, n, "exactly one restored file per message — no duplicates, no gaps")

        let pending = try await store.pendingRestoreCount()
        let failed = try await store.failedRestoreCount()
        XCTAssertEqual(pending, 0, "the queue must drain")
        XCTAssertEqual(failed, 0, "a healthy-vault rehearsal must park zero failures")

        // ── Chunk-cost flatness (the architectural invariant) ───────────────
        // progressLog holds one entry per chunk; deltas between consecutive
        // entries are per-chunk wall times. Compare the first fifth's median
        // to the last fifth's — per-chunk work growing with restored-so-far is
        // the failure shape that turns 100k from minutes into hours.
        guard progressLog.count >= 10 else {
            print("[dr-rehearsal] <10 chunks — flatness check skipped (raise COUNT)")
            return
        }
        let deltas = zip(progressLog.dropFirst(), progressLog).map {
            $0.0.at.timeIntervalSince($0.1.at)
        }
        func median(_ xs: ArraySlice<TimeInterval>) -> TimeInterval {
            let s = xs.sorted(); return s[s.count / 2]
        }
        let fifth = max(deltas.count / 5, 1)
        let early = median(deltas.prefix(fifth))
        let late = median(deltas.suffix(fifth))
        print(String(format: "[dr-rehearsal] per-chunk median: early %.2fs, late %.2fs (%d chunks)",
                     early, late, deltas.count))
        for (i, d) in deltas.enumerated() where d > early * 5 {
            print(String(format: "[dr-rehearsal]   outlier chunk %d: %.2fs", i + 1, d))
        }
        XCTAssertLessThan(late, max(early * 3, 1.0),
                          "per-chunk cost grew across the job — restore work is scaling with restored-so-far")

        // Close the sidecar before tearDown deletes its directory, or SQLite
        // logs vnode-unlinked-while-in-use warnings into the transcript.
        await store.closeForTesting()
    }
}
