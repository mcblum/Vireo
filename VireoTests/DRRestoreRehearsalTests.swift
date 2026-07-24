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
    private var isPinned = false

    private static var isEnabled: Bool {
        ProcessInfo.processInfo.environment["VIREO_DR_REHEARSAL"] == "1"
    }

    private static var messageCount: Int {
        ProcessInfo.processInfo.environment["VIREO_DR_REHEARSAL_COUNT"].flatMap(Int.init) ?? 100_000
    }

    /// "full" (default) runs the whole arc in-process. "setup" and "resume"
    /// are the crash rehearsal's two halves (`scripts/dr-crash-rehearsal.sh`):
    /// setup runs the arc EXPECTING to be kill-9'd mid-restore; resume runs in
    /// a fresh process against the same pinned directory and must finish the
    /// job without duplicating anything.
    private static var phase: String {
        ProcessInfo.processInfo.environment["VIREO_DR_REHEARSAL_PHASE"] ?? "full"
    }

    /// Pin the fixture to a caller-owned directory so a second process (the
    /// resume phase) can inherit it. Unset → fresh UUID dir, deleted in
    /// tearDown as usual; set → the SCRIPT owns cleanup.
    private static var pinnedDir: String? {
        ProcessInfo.processInfo.environment["VIREO_DR_REHEARSAL_DIR"]
    }

    override func setUpWithError() throws {
        try XCTSkipUnless(Self.isEnabled, "DR rehearsal is opt-in — set VIREO_DR_REHEARSAL=1")
        super.setUp()
        if let pinned = Self.pinnedDir {
            isPinned = true
            // realpath(3)'d defensively: a caller handing us /tmp/… (a symlink
            // to /private/tmp) would silently break every maildir-prefix check
            // downstream — the same trap the unpinned branch guards against.
            let resolved: String = {
                guard let real = realpath(pinned, nil) else { return pinned }
                defer { free(real) }
                return String(cString: real)
            }()
            tempSupport = URL(fileURLWithPath: resolved, isDirectory: true)
        } else {
            // realpath(3)'d for the same reason as VaultKeeperTests.setUp — the
            // maildir-prefix checks downstream need the override pre-resolved.
            let resolvedTmp: String = {
                guard let real = realpath(NSTemporaryDirectory(), nil) else { return NSTemporaryDirectory() }
                defer { free(real) }
                return String(cString: real)
            }()
            tempSupport = URL(fileURLWithPath: resolvedTmp, isDirectory: true)
                .appendingPathComponent("vireo-dr-rehearsal-\(UUID().uuidString)", isDirectory: true)
        }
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
        if let tempSupport, !isPinned { try? FileManager.default.removeItem(at: tempSupport) }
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

    /// The shared arc up to "N messages purgatoried, ready to restore":
    /// generate → index → vault → prime → wipe → sweep. Returns the live
    /// engine + the purgatoried ids.
    private func buildWipedCorpus(
        n: Int,
        restoreProgress: @escaping @MainActor ((done: Int, total: Int)?) -> Void = { _ in }
    ) async throws -> (notmuch: NotmuchClient, store: VaultStore, engine: PurgatoryEngine, ids: [String]) {
        let fm = FileManager.default
        let curDir = tempMail.appendingPathComponent("acct/INBOX/cur", isDirectory: true)
        try fm.createDirectory(at: curDir, withIntermediateDirectories: true)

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

        try await phase("vault pass") {
            let vk = VaultKeeper(store: store, hooks: .init(vaultEnabled: { true }))
            await vk.vault(accounts: [account])
        }
        try await phase("post-vault notmuch new") { try await notmuchNew() }
        let vaulted = try await store.rowCount()
        XCTAssertEqual(vaulted, n, "every message must vault before the wipe")

        let eng = makeEngine(notmuch: notmuch, store: store, restoreProgress: restoreProgress)

        await phase("prime watermark") { await eng.reconcile() }
        try await phase("server wipe (delete \(n) originals)") {
            for p in origPaths { try fm.removeItem(atPath: p) }
        }
        try await phase("post-wipe notmuch new") { try await notmuchNew() }
        await phase("purgatory sweep") { await eng.reconcile() }

        let purgatoried = try await notmuch.count(.tag(PurgatoryEngine.purgatoryTag), lane: .background)
        XCTAssertEqual(purgatoried, n, "the sweep must purgatory the whole corpus")

        let ids = try await notmuch.messageIDs(matching: "tag:\(PurgatoryEngine.purgatoryTag)", lane: .background)
        XCTAssertEqual(ids.count, n)
        return (notmuch, store, eng, ids)
    }

    private func makeEngine(
        notmuch: NotmuchClient, store: VaultStore,
        restoreProgress: @escaping @MainActor ((done: Int, total: Int)?) -> Void = { _ in }
    ) -> PurgatoryEngine {
        PurgatoryEngine(
            notmuch: notmuch, vaultStore: store,
            hooks: .init(accounts: { [self.account] },
                         bumpInboxVersion: {},
                         reconcileIndex: { try? await self.notmuchNew() },
                         reindexOnly: { try? await self.notmuchNew() },
                         notifyOpFailed: { XCTFail("rehearsal must not surface failures: \($0)") },
                         restoreProgress: restoreProgress))
    }

    func test_drScaleRestore_completes_flatChunkCost_noDuplicates() async throws {
        try XCTSkipUnless(Self.phase == "full", "crash-rehearsal phase run — full arc skipped")
        let n = Self.messageCount
        print("[dr-rehearsal] corpus size: \(n)")
        let fm = FileManager.default

        var progressLog: [(done: Int, total: Int, at: Date)] = []
        let (notmuch, store, eng, ids) = try await buildWipedCorpus(n: n) { p in
            if let p { progressLog.append((p.done, p.total, Date())) }
        }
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

    // MARK: - Interactive demo prep (scripts/dr-demo.sh)

    /// Phase "demo": build a COMPLETE app profile in the pinned dir — the
    /// purgatoried corpus PLUS a config.json whose one account points at the
    /// Dovecot fixture, plus the password token file mbsync's PassCmd reads
    /// (pre-written, so `prepareCredentialFiles` never touches the Keychain —
    /// it only reads the Keychain to CREATE a missing file). The script then
    /// launches the real app with `VIREO_DATA_DIR=<pinned dir>` and the user
    /// drives the restore by hand: Purgatory nest → select → Restore to
    /// Inbox → watch the footer → ↻ pushes everything to the fixture.
    func test_demoPrep_buildsPurgatoriedProfile_pointedAtTheFixture() async throws {
        try XCTSkipUnless(Self.phase == "demo", "demo-prep phase only")
        XCTAssertNotNil(Self.pinnedDir, "demo phase requires VIREO_DR_REHEARSAL_DIR")
        let n = Self.messageCount
        print("[dr-rehearsal] corpus size: \(n)")
        _ = try await buildWipedCorpus(n: n)

        let port = Int(ProcessInfo.processInfo.environment["VIREO_DEMO_FIXTURE_PORT"] ?? "") ?? 10143
        let server = MailServer(name: "Demo Dovecot",
                                imapHost: "127.0.0.1", imapPort: port,
                                smtpHost: "127.0.0.1", smtpPort: 1587,
                                imapTLSType: "None")
        let demoAccount = Account(displayName: "DR Demo", address: "vireo@vireo.test",
                                  username: "vireo", server: server.name,
                                  maildir: "acct",   // matches the corpus account dir
                                  keychainService: "VireoDemo-fixture", authMethod: .password)
        ConfigFile.save(MailConfig(servers: [server], accounts: [demoAccount]))

        let tokenURL = MbsyncConfig.tokenURL(for: demoAccount)
        try FileManager.default.createDirectory(at: tokenURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try "vireopass".write(to: tokenURL, atomically: true, encoding: .utf8)
        print("[dr-rehearsal] DEMO-READY — \(n) messages in Purgatory, profile at \(tempSupport.path)")
    }

    // MARK: - Crash rehearsal (scripts/dr-crash-rehearsal.sh)

    /// Phase 1: build the corpus and start restoring — this process is
    /// kill-9'd from outside, mid-restore. If it survives to the end the
    /// script killed too late; the marker line lets it detect that and fail
    /// the rehearsal rather than pass it vacuously.
    func test_crashRehearsal_setup_buildsCorpus_andRestoresUntilKilled() async throws {
        try XCTSkipUnless(Self.phase == "setup", "crash-rehearsal setup phase only")
        XCTAssertNotNil(Self.pinnedDir, "setup phase requires VIREO_DR_REHEARSAL_DIR")
        let n = Self.messageCount
        print("[dr-rehearsal] corpus size: \(n)")
        let (_, _, eng, ids) = try await buildWipedCorpus(n: n)
        print("[dr-rehearsal] RESTORE-STARTING")   // the script's kill trigger arms here
        await eng.restoreToInbox(ids: ids)
        print("[dr-rehearsal] SETUP-SURVIVED — the script killed too late")
    }

    /// Phase 2, in a FRESH process against the pinned directory: exactly what
    /// the app does at launch (`AppState.startAutoSync` → `resumePendingRestore`).
    /// Must finish the interrupted job — every message restored, nothing
    /// duplicated, queue drained.
    func test_crashRehearsal_resume_finishesInterruptedJob_noDuplicates() async throws {
        try XCTSkipUnless(Self.phase == "resume", "crash-rehearsal resume phase only")
        XCTAssertNotNil(Self.pinnedDir, "resume phase requires VIREO_DR_REHEARSAL_DIR")
        let n = Self.messageCount
        let notmuch = NotmuchClient()
        let store = VaultStore()
        let eng = makeEngine(notmuch: notmuch, store: store)

        let pendingBefore = try await store.pendingRestoreCount()
        print("[dr-rehearsal] resuming with \(pendingBefore) pending")
        XCTAssertGreaterThan(pendingBefore, 0,
                             "nothing pending — the kill missed the restore window entirely")

        await phase("resume of interrupted restore") { await eng.resumePendingRestore() }

        let stillPurgatoried = try await notmuch.count(.tag(PurgatoryEngine.purgatoryTag), lane: .background)
        XCTAssertEqual(stillPurgatoried, 0, "resume must leave nothing behind in Purgatory")
        let inInbox = try await notmuch.count(.tag("inbox"), lane: .background)
        XCTAssertEqual(inInbox, n, "every message must be back in the inbox after resume")

        // THE crash-recovery assertion: files hardlinked by the killed process
        // (indexed or not) must be recognized, never re-linked — count exact.
        let newDir = tempMail.appendingPathComponent("acct/INBOX/new", isDirectory: true)
        let restoredFiles = (try? FileManager.default.contentsOfDirectory(atPath: newDir.path)) ?? []
        XCTAssertEqual(restoredFiles.count, n,
                       "exactly one restored file per message across the crash seam — " +
                       "more means the resume double-linked (server-side duplicates next sync)")

        let pending = try await store.pendingRestoreCount()
        let failed = try await store.failedRestoreCount()
        XCTAssertEqual(pending, 0, "resume must drain the inherited queue")
        XCTAssertEqual(failed, 0, "a healthy-vault crash rehearsal must park zero failures")
        await store.closeForTesting()
    }
}
