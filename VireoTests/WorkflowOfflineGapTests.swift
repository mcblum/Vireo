import XCTest
import Combine
@testable import Vireo

/// The 0.0.64 offline-gap fix: arrival workflows trust the PERSISTED
/// per-workflow watermark across relaunches, so mail that arrived while Vireo
/// was closed still gets "Email is received" processing on the next launch's
/// catch-up sync (the 2026-08-08 Medium-digest field find: filed at 8:10 every
/// morning the app was running, stranded in the inbox the one morning it
/// wasn't).
///
/// What replaced the session fire-floor, and what guards the storms it used
/// to guard (`WorkflowStateStore` settle state, WORKFLOWS.md):
///  - an UNSETTLED store (first-ever download, or a rebuilt index's new
///    dbUUID) adopts every window silently while watermarks advance; the
///    first full sync's settle fast-forwards marks THEN stamps the store
///    settled — the fast-forward-before-stamp order is the race-freedom,
///  - an account-add opens a PERSISTED backfill window (survives quitting
///    mid-download) that suppresses the same way until the next settle,
///  - a settled store fires from `mark.lastmod` alone — the offline gap —
///    still behind the `vireo::fresh` marker (retag storms) and the
///    `workflowArrivalCap` (backfill-sized windows adopt silently).
///
/// Fixture: the `WorkflowSweepTests` tier-2 shape — scratch maildir + the
/// REAL bundled `notmuch` on a hermetic `AppState` (`supportDirectoryOverride`
/// + an existing-install config.json so FirstRunSeed stays out).
@MainActor
final class WorkflowOfflineGapTests: XCTestCase {

    private var tempSupport: URL!
    private var tempMail: URL!
    private var tempDB: URL!

    override func setUpWithError() throws {
        let id = UUID().uuidString
        // realpath(3)'d, not `.resolvingSymlinksInPath()` — see VaultKeeperTests.setUp.
        let resolvedTmp: String = {
            guard let real = realpath(NSTemporaryDirectory(), nil) else { return NSTemporaryDirectory() }
            defer { free(real) }
            return String(cString: real)
        }()
        tempSupport = URL(fileURLWithPath: resolvedTmp, isDirectory: true)
            .appendingPathComponent("vireo-offline-gap-\(id)", isDirectory: true)
        tempMail = tempSupport.appendingPathComponent("Mail", isDirectory: true)
        tempDB = tempSupport.appendingPathComponent("gap-test.sqlite")
        try FileManager.default.createDirectory(at: tempMail, withIntermediateDirectories: true)
        BundledTools.supportDirectoryOverride = tempSupport
        MbsyncConfig.maildirRootOverride = tempMail.path
        VaultStore.databaseURLOverride = tempDB
        try Data(#"{"servers": [], "accounts": []}"#.utf8)
            .write(to: tempSupport.appendingPathComponent("config.json"))
    }

    override func tearDownWithError() throws {
        BundledTools.supportDirectoryOverride = nil
        MbsyncConfig.maildirRootOverride = nil
        VaultStore.databaseURLOverride = nil
        if let tempSupport { try? FileManager.default.removeItem(at: tempSupport) }
    }

    // MARK: - Fixture helpers (the WorkflowSweepTests shape)

    @discardableResult
    private func writeMessage(folder: String = "INBOX", subject: String,
                              messageID: String) throws -> String {
        let dir = tempMail.appendingPathComponent("acct/\(folder)/cur", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent(MaildirMessage.uniqueFilename()).path
        let eml = """
        From: Sender <s@x.example>
        To: Me <me@y.example>
        Subject: \(subject)
        Message-ID: <\(messageID)>
        Date: Mon, 1 Jan 2026 00:00:00 +0000

        Body.
        """
        try eml.write(toFile: path, atomically: true, encoding: .utf8)
        return path
    }

    private func notmuchNew() async throws {
        BundledTools.ensureNotmuchConfig()
        _ = try await Subprocess.run(BundledTools.path(for: "notmuch"), ["new"],
                                     env: BundledTools.childEnvironment)
    }

    private func hasTag(_ state: AppState, id: String, _ tag: String) async throws -> Bool {
        let q = "(\(NotmuchClient.idTerm(id))) and tag:\(tag)"
        return try await state.notmuch.count(.freeText(q), includeSnoozed: true,
                                             lane: .background) > 0
    }

    /// Full-pass action verbs commit their tag writes ASYNCHRONOUSLY (only
    /// the pre-render sweep awaits them) — poll for the tag instead of
    /// asserting right after `runWorkflows()`. Bounded so a regression
    /// fails, never hangs.
    private func waitForTag(_ state: AppState, id: String, _ tag: String,
                            timeout: TimeInterval = 5) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !(try await hasTag(state, id: id, tag)) {
            if Date() > deadline {
                XCTFail("timed out waiting for tag:\(tag) on \(id)")
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func trashWorkflow(name: String = "File it") -> Workflow {
        Workflow(name: name, enabled: true, condition: "subject:gapme",
                 actions: [.trash])
    }

    /// Prime the workflows AND settle the store — the state any running,
    /// fully-downloaded install is in.
    private func settledState(_ workflows: [Workflow]) async throws -> AppState {
        try await notmuchNew()
        let state = AppState()
        state.workflows = workflows
        await state.runWorkflows()   // primes every watermark silently
        let revisionOptional = try await state.notmuch.databaseRevision()
        let rev = try XCTUnwrap(revisionOptional)
        state.workflowState.recordSettle(dbUUID: rev.uuid, revision: rev.revision)
        return state
    }

    // MARK: - Store-level: the settle state itself

    func test_recordSettle_fastForwardsMarks_stamps_andPersists() throws {
        let store = WorkflowStateStore()
        let id = UUID(), foreign = UUID()
        store.prime(id, revision: 10, dbUUID: "db-A")
        store.prime(foreign, revision: 5, dbUUID: "db-OLD")
        XCTAssertFalse(store.hasSettled(dbUUID: "db-A"), "a fresh store has never settled")

        store.recordSettle(dbUUID: "db-A", revision: 40)
        XCTAssertTrue(store.hasSettled(dbUUID: "db-A"))
        XCTAssertFalse(store.hasSettled(dbUUID: "db-B"),
                       "a rebuilt index (new UUID) reads as unsettled again")
        XCTAssertEqual(store.watermark(for: id)?.lastmod, 40,
                       "settle carries every current-incarnation mark to the settle revision")
        XCTAssertEqual(store.watermark(for: foreign)?.lastmod, 5,
                       "foreign-incarnation marks stay put (the engine re-primes them)")

        // Settle is monotone: a later, LOWER settle never rewinds a mark.
        store.recordSettle(dbUUID: "db-A", revision: 30)
        XCTAssertEqual(store.watermark(for: id)?.lastmod, 40)

        // And it persists: a relaunch's fresh store reads the same state.
        let reloaded = WorkflowStateStore()
        XCTAssertTrue(reloaded.hasSettled(dbUUID: "db-A"))
        XCTAssertEqual(reloaded.watermark(for: id)?.lastmod, 40)
    }

    func test_backfillWindow_persistsAcrossRelaunch_andSettleCloses() throws {
        let store = WorkflowStateStore()
        XCTAssertFalse(store.isBackfillSettling)
        store.beginBackfillWindow()
        XCTAssertTrue(store.isBackfillSettling)

        // Quit mid-download: the window must survive the relaunch (a resumed
        // account backfill is still a backfill).
        let reloaded = WorkflowStateStore()
        XCTAssertTrue(reloaded.isBackfillSettling)

        reloaded.recordSettle(dbUUID: "db-A", revision: 10)
        XCTAssertFalse(reloaded.isBackfillSettling, "the settle closes the window")
        let again = WorkflowStateStore()
        XCTAssertFalse(again.isBackfillSettling, "closed stays closed across relaunch")
    }

    /// Pre-0.0.64 files carry marks but no settle stamp — they read as
    /// unsettled, so the first launch after upgrading adopts one last gap
    /// silently (no surprise storm at update), settles, and every launch
    /// after catches the gap.
    func test_pre064StoreFile_readsAsUnsettled() throws {
        struct LegacyFile: Codable { var marks: [UUID: WorkflowStateStore.Mark] }
        let id = UUID()
        let legacy = LegacyFile(marks: [id: .init(dbUUID: "db-A", lastmod: 7)])
        try JSONEncoder().encode(legacy).write(to: BundledTools.supportDirectory
            .appendingPathComponent("workflow-state.json"))
        let store = WorkflowStateStore()
        XCTAssertEqual(store.watermark(for: id)?.lastmod, 7, "legacy marks still load")
        XCTAssertFalse(store.hasSettled(dbUUID: "db-A"))
        XCTAssertFalse(store.isBackfillSettling)
    }

    // MARK: - The headline: the offline gap fires on the next launch

    func test_relaunchCatchUp_firesOnMailThatArrivedWhileClosed() async throws {
        let wf = trashWorkflow()
        _ = try await settledState([wf])   // session 1: primed + settled, then "quits"

        // Mail arrives while Vireo is closed; the next session's catch-up
        // sync indexes it (new.tags stamps `vireo::fresh` — genuinely new
        // to the store, exactly like production's mbsync → notmuch new).
        let mid = "offline-gap-1@x.example"
        try writeMessage(subject: "gapme overnight", messageID: mid)
        try await notmuchNew()

        // Session 2: a fresh AppState reloads the persisted marks + settle.
        let session2 = AppState()
        session2.workflows = [wf]
        await session2.runWorkflows()

        try await waitForTag(session2, id: mid, "deleted")
        XCTAssertEqual(session2.workflowActivity.entries.count, 1,
                       "exactly one receipt for the gap message")
        XCTAssertEqual(session2.workflowActivity.entries.first?.origin, "arrival",
                       "the catch-up firing is an arrival, not an apply")
    }

    // MARK: - The storms the fire-floor used to guard stay guarded

    func test_unsettledStore_adoptsSilently_untilSettle() async throws {
        let wf = trashWorkflow()
        try await notmuchNew()
        let state = AppState()
        state.workflows = [wf]
        await state.runWorkflows()   // primes; the store has NEVER settled
        let primed = try XCTUnwrap(state.workflowState.watermark(for: wf.id)).lastmod

        // The initial download streams a (sub-cap) chunk in.
        try writeMessage(subject: "gapme early", messageID: "initial-1@x.example")
        try await notmuchNew()
        await state.runWorkflows()

        XCTAssertTrue(state.workflowActivity.entries.isEmpty,
                      "nothing fires before the store settles")
        let tagCheck1 = try await hasTag(state, id: "initial-1@x.example", "inbox")
        XCTAssertTrue(tagCheck1,
                      "nothing was filed during the initial download")
        let advanced = try XCTUnwrap(state.workflowState.watermark(for: wf.id)).lastmod
        XCTAssertGreaterThan(advanced, primed,
                             "suppressed passes still carry the watermark forward")

        // Settle → only mail arriving AFTER the settle fires.
        let revisionOptional = try await state.notmuch.databaseRevision()
        let rev = try XCTUnwrap(revisionOptional)
        state.workflowState.recordSettle(dbUUID: rev.uuid, revision: rev.revision)
        try writeMessage(subject: "gapme after", messageID: "post-settle-1@x.example")
        try await notmuchNew()
        await state.runWorkflows()

        try await waitForTag(state, id: "post-settle-1@x.example", "deleted")
        let tagCheck3 = try await hasTag(state, id: "initial-1@x.example", "inbox")
        XCTAssertTrue(tagCheck3,
                      "the adopted download never fires late")
    }

    func test_accountAddBackfillWindow_suppresses_untilSettle() async throws {
        let wf = trashWorkflow()
        let state = try await settledState([wf])

        // Adding an account opens the backfill window; its history streams in
        // as sub-cap, genuinely-fresh ticks that must NOT fire.
        state.workflowState.beginBackfillWindow()
        try writeMessage(subject: "gapme backlog", messageID: "backlog-1@x.example")
        try await notmuchNew()
        await state.runWorkflows()
        XCTAssertTrue(state.workflowActivity.entries.isEmpty,
                      "a backfill window suppresses arrivals even on a settled store")
        let tagCheck4 = try await hasTag(state, id: "backlog-1@x.example", "inbox")
        XCTAssertTrue(tagCheck4, "the backlog stays in the inbox")

        // The download settles: window closes, marks carried past the backlog.
        let revisionOptional = try await state.notmuch.databaseRevision()
        let rev = try XCTUnwrap(revisionOptional)
        state.workflowState.recordSettle(dbUUID: rev.uuid, revision: rev.revision)

        try writeMessage(subject: "gapme live", messageID: "live-1@x.example")
        try await notmuchNew()
        await state.runWorkflows()
        try await waitForTag(state, id: "live-1@x.example", "deleted")
        let tagCheck6 = try await hasTag(state, id: "backlog-1@x.example", "inbox")
        XCTAssertTrue(tagCheck6,
                      "the adopted backlog never fires late")
    }

    func test_relaunchGap_beyondCap_adoptsSilently() async throws {
        let wf = trashWorkflow()
        let state = try await settledState([wf])

        // A "gap" the size of a rebuilt index / mass import — at the cap —
        // adopts silently: firing hundreds of actions is never what anyone
        // meant (the guard the fire-floor's removal must not lose).
        for i in 0..<AppState.workflowArrivalCap {
            try writeMessage(subject: "gapme flood", messageID: "flood-\(i)@x.example")
        }
        try await notmuchNew()
        await state.runWorkflows()

        XCTAssertTrue(state.workflowActivity.entries.isEmpty,
                      "a cap-sized window adopts silently — no action storm")
        let tagCheck7 = try await hasTag(state, id: "flood-0@x.example", "inbox")
        XCTAssertTrue(tagCheck7, "the flood stays in the inbox")

        // …and the adoption advanced the mark, so a single live arrival after
        // it fires alone.
        try writeMessage(subject: "gapme single", messageID: "single-1@x.example")
        try await notmuchNew()
        await state.runWorkflows()
        XCTAssertEqual(state.workflowActivity.entries.count, 1,
                       "only the live arrival fires after a silent adoption")
        try await waitForTag(state, id: "single-1@x.example", "deleted")
    }
}
