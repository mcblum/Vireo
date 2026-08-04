import XCTest
import Combine
@testable import Vireo

/// The pre-render visibility sweep (ROADMAP §0.0.57 "no-flash workflow
/// filing"): `sweepWorkflows()` runs the arrival pass inline in
/// `indexNewMail` BEFORE the `inboxVersion` bump, so a workflow-filed
/// arrival never appears in the inbox. These drive the whole sweep against a
/// scratch maildir + the REAL bundled `notmuch` (the `InboxAdoptionTests`
/// tier-2 fixture) on a hermetic `AppState` (`supportDirectoryOverride` +
/// an existing-install config.json — the .37 lesson: a bare AppState loads
/// the developer's live workflows and could fire real actions).
///
/// The load-bearing invariants pinned here:
///  - the sweep's tag writes COMMIT before it returns (the caller bumps
///    after — tag state at return time IS the no-flash proof),
///  - exactly ONE receipt / ONE outcome event / at-most-once vs the pass,
///  - the sweep never primes and never advances watermarks (the pass stays
///    the sole watermark owner — an interrupted sweep loses nothing),
///  - llm workflows never sweep; an unstopped llm workflow in array order
///    BLOCKS later workflows' sweep on that message (its gate may stop
///    them — the pass re-walks in order),
///  - a backfill-sized tick (≥ `workflowArrivalCap` ids) aborts as a pure
///    no-op, and an in-flight pass makes the sweep skip, never wait.
@MainActor
final class WorkflowSweepTests: XCTestCase {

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
            .appendingPathComponent("vireo-sweep-\(id)", isDirectory: true)
        tempMail = tempSupport.appendingPathComponent("Mail", isDirectory: true)
        tempDB = tempSupport.appendingPathComponent("sweep-test.sqlite")
        try FileManager.default.createDirectory(at: tempMail, withIntermediateDirectories: true)
        BundledTools.supportDirectoryOverride = tempSupport
        MbsyncConfig.maildirRootOverride = tempMail.path
        VaultStore.databaseURLOverride = tempDB
        // Existing-install shape: keeps FirstRunSeed's New Mail workflow out.
        try Data(#"{"servers": [], "accounts": []}"#.utf8)
            .write(to: tempSupport.appendingPathComponent("config.json"))
    }

    override func tearDownWithError() throws {
        BundledTools.supportDirectoryOverride = nil
        MbsyncConfig.maildirRootOverride = nil
        VaultStore.databaseURLOverride = nil
        if let tempSupport { try? FileManager.default.removeItem(at: tempSupport) }
    }

    // MARK: - Fixture helpers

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

    private func trashWorkflow(name: String = "File it",
                               stopProcessing: Bool = false) -> Workflow {
        Workflow(name: name, enabled: true, condition: "subject:sweepme",
                 stopProcessing: stopProcessing, actions: [.trash])
    }

    private func llmWorkflow(name: String = "Model gate",
                             stopProcessing: Bool = false) -> Workflow {
        Workflow(name: name, enabled: true, condition: "subject:sweepme",
                 stopProcessing: stopProcessing, llmBudget: 5,
                 actions: [.llm(prompt: "p", fields: [], output: "out",
                                gate: nil, model: "", scope: .message),
                           .trash])
    }

    /// Index the (empty) store and prime every active workflow's watermark —
    /// the state a running app is in when an arrival lands.
    private func primedState(_ workflows: [Workflow]) async throws -> AppState {
        try await notmuchNew()
        let state = AppState()
        state.workflows = workflows
        await state.runWorkflows()
        for wf in workflows {
            XCTAssertNotNil(state.workflowState.watermark(for: wf.id),
                            "priming pass must set “\(wf.name)”'s watermark")
        }
        return state
    }

    // MARK: - The headline: filed before the render edge, once, undoable once

    func test_sweep_filesArrival_beforeReturn_exactlyOnce() async throws {
        let wf = trashWorkflow()
        let state = try await primedState([wf])
        let markBefore = state.workflowState.watermark(for: wf.id)!.lastmod

        var outcomes = 0
        var outcomeDump: [String] = []
        var cancellables: Set<AnyCancellable> = []
        state.mailEvents.sink { if case let .outcome(o) = $0 {
            outcomes += 1
            outcomeDump.append("kind:\(o.kind) ids:\(o.messageIDs) files:\(o.files.count) source:\(o.source)")
        } }
            .store(in: &cancellables)

        let mid = "sweep-1@x.example"
        try writeMessage(subject: "sweepme now", messageID: mid)
        try await notmuchNew()

        await state.sweepWorkflows()

        // The no-flash proof: when the sweep RETURNS (the caller bumps next),
        // the tag writes have already committed — the list's re-query can no
        // longer see this message in the inbox.
        let deleted = try await hasTag(state, id: mid, "deleted")
        let inInbox = try await hasTag(state, id: mid, "inbox")
        XCTAssertTrue(deleted, "sweep must commit the trash tag before returning")
        XCTAssertFalse(inInbox, "sweep must strip `inbox` before the render edge")

        XCTAssertEqual(state.workflowActivity.entries.count, 1,
                       "one firing = one receipt, written by the sweep")
        XCTAssertEqual(state.workflowActivity.entries.first?.origin, "arrival",
                       "the sweep is the same arrival firing, not new provenance")
        XCTAssertEqual(outcomes, 1, "one firing = one published outcome event")
        XCTAssertTrue(state.workflowState.hasSeen(mid, workflow: wf.id))
        XCTAssertEqual(state.workflowState.watermark(for: wf.id)!.lastmod, markBefore,
                       "the sweep never advances — the pass owns the watermark")

        let grouped = state.undoModel.stack.filter { $0.groupID != nil }
        XCTAssertEqual(grouped.count, 1,
                       "one firing = one ⌘Z group (stack: \(state.undoModel.stack.map { "\($0.kind) group:\($0.groupID?.uuidString ?? "nil") ids:\($0.messageIDs)" }); events: \(outcomeDump))")

        // The detached pass runs next in real life: it must skip the swept
        // firing (seen-ring), write nothing new, and advance the watermark.
        await state.runWorkflows()
        XCTAssertEqual(state.workflowActivity.entries.count, 1,
                       "the pass must not re-fire a swept message (at-most-once)")
        XCTAssertEqual(outcomes, 1, "no second outcome event from the pass")
        XCTAssertGreaterThan(state.workflowState.watermark(for: wf.id)!.lastmod, markBefore,
                             "the pass advances past the swept window")
    }

    // MARK: - llm routing

    func test_sweep_neverRunsLLMWorkflows() async throws {
        let wf = llmWorkflow()
        let state = try await primedState([wf])
        let mid = "sweep-llm@x.example"
        try writeMessage(subject: "sweepme llm", messageID: mid)
        try await notmuchNew()

        await state.sweepWorkflows()

        let deleted = try await hasTag(state, id: mid, "deleted")
        XCTAssertFalse(deleted, "an llm-gated filing can't be pre-render — it defers to the pass")
        XCTAssertTrue(state.workflowActivity.entries.isEmpty)
        XCTAssertFalse(state.workflowState.hasSeen(mid, workflow: wf.id),
                       "a deferred workflow's message stays unseen for the pass to pick up")
    }

    func test_sweep_unstoppedLLMWorkflow_blocksLaterSweeps() async throws {
        // A (llm, stopProcessing, first) may stop B — so B must NOT sweep-file
        // the message; the pass re-walks it in array order.
        let a = llmWorkflow(name: "A gate", stopProcessing: true)
        let b = trashWorkflow(name: "B file")
        let state = try await primedState([a, b])
        let mid = "sweep-boundary@x.example"
        try writeMessage(subject: "sweepme boundary", messageID: mid)
        try await notmuchNew()

        await state.sweepWorkflows()

        let deleted = try await hasTag(state, id: mid, "deleted")
        XCTAssertFalse(deleted, "B's filing must wait for A's gate in the pass")
        XCTAssertTrue(state.workflowActivity.entries.isEmpty)
        XCTAssertFalse(state.workflowState.hasSeen(mid, workflow: a.id))
        XCTAssertFalse(state.workflowState.hasSeen(mid, workflow: b.id),
                       "nothing past the boundary marks seen — the pass owns the re-walk")
    }

    func test_sweep_sweptStop_marksLaterDeferredSeen() async throws {
        // A (trash, stopProcessing, first) fires in the sweep; B (llm, later)
        // is stopped — marked seen exactly as today's pass semantics.
        let a = trashWorkflow(name: "A file", stopProcessing: true)
        let b = llmWorkflow(name: "B gate")
        let state = try await primedState([a, b])
        let mid = "sweep-stop@x.example"
        try writeMessage(subject: "sweepme stop", messageID: mid)
        try await notmuchNew()

        await state.sweepWorkflows()

        let deleted = try await hasTag(state, id: mid, "deleted")
        XCTAssertTrue(deleted, "A fires in the sweep")
        XCTAssertEqual(state.workflowActivity.entries.count, 1)
        XCTAssertEqual(state.workflowActivity.entries.first?.workflowName, "A file")
        XCTAssertTrue(state.workflowState.hasSeen(mid, workflow: b.id),
                      "a stop-skipped message was considered — it must not fire late")
    }

    // MARK: - Guards

    func test_sweep_backfillSizedTick_isPureNoop() async throws {
        let wf = trashWorkflow()
        let state = try await primedState([wf])
        let markBefore = state.workflowState.watermark(for: wf.id)!.lastmod
        for i in 0..<AppState.workflowArrivalCap {
            try writeMessage(subject: "sweepme bulk", messageID: "bulk-\(i)@x.example")
        }
        try await notmuchNew()

        await state.sweepWorkflows()

        XCTAssertTrue(state.workflowActivity.entries.isEmpty,
                      "a backfill-sized window skips the sweep wholesale")
        let deleted = try await hasTag(state, id: "bulk-0@x.example", "deleted")
        XCTAssertFalse(deleted)
        XCTAssertFalse(state.workflowState.hasSeen("bulk-0@x.example", workflow: wf.id),
                       "the abort happens BEFORE any markSeen — a pure no-op")
        XCTAssertEqual(state.workflowState.watermark(for: wf.id)!.lastmod, markBefore)
    }

    func test_sweep_skipsWhenPassInFlight_neverWaits() async throws {
        let wf = trashWorkflow()
        let state = try await primedState([wf])
        let mid = "sweep-inflight@x.example"
        try writeMessage(subject: "sweepme inflight", messageID: mid)
        try await notmuchNew()

        state.workflowRunInFlight = true
        await state.sweepWorkflows()

        XCTAssertTrue(state.workflowRunInFlight, "the skip path must not clear the running pass's flag")
        XCTAssertTrue(state.workflowActivity.entries.isEmpty, "a skipped sweep acts on nothing")
        let deleted = try await hasTag(state, id: mid, "deleted")
        XCTAssertFalse(deleted, "this tick flashes — acceptable; waiting on a pass is not")
    }

    func test_sweep_neverPrimes_unprimedWorkflowLeftToThePass() async throws {
        try await notmuchNew()
        let state = AppState()
        state.workflows = [trashWorkflow()]   // never primed — no priming pass ran
        let mid = "sweep-unprimed@x.example"
        try writeMessage(subject: "sweepme unprimed", messageID: mid)
        try await notmuchNew()

        await state.sweepWorkflows()

        XCTAssertNil(state.workflowState.watermark(for: state.workflows[0].id),
                     "priming is the pass's job — the sweep must not do it")
        XCTAssertTrue(state.workflowActivity.entries.isEmpty)
    }
}

/// The 2026-08-04 retag-storm regression, pinned shut: "message received"
/// must mean NEW TO THE STORE, not "lastmod moved". The v4 re-screen heal
/// bumped 90k old messages into every workflow's arrival window and notify
/// pipelines announced weeks-old mail. The fresh-arrival marker
/// (`vireo::fresh`, stamped by new.tags, stripped post-tick) is the fix.
@MainActor
final class FreshArrivalMarkerTests: XCTestCase {
    private var tempSupport: URL!
    private var tempMail: URL!

    override func setUpWithError() throws {
        let resolvedTmp: String = {
            guard let real = realpath(NSTemporaryDirectory(), nil) else { return NSTemporaryDirectory() }
            defer { free(real) }
            return String(cString: real)
        }()
        tempSupport = URL(fileURLWithPath: resolvedTmp, isDirectory: true)
            .appendingPathComponent("vireo-fresh-\(UUID().uuidString)", isDirectory: true)
        tempMail = tempSupport.appendingPathComponent("Mail", isDirectory: true)
        try FileManager.default.createDirectory(at: tempMail, withIntermediateDirectories: true)
        BundledTools.supportDirectoryOverride = tempSupport
        MbsyncConfig.maildirRootOverride = tempMail.path
        VaultStore.databaseURLOverride = tempSupport.appendingPathComponent("fresh-test.sqlite")
        try Data(#"{"servers": [], "accounts": []}"#.utf8)
            .write(to: tempSupport.appendingPathComponent("config.json"))
    }

    override func tearDownWithError() throws {
        BundledTools.supportDirectoryOverride = nil
        MbsyncConfig.maildirRootOverride = nil
        VaultStore.databaseURLOverride = nil
        if let tempSupport { try? FileManager.default.removeItem(at: tempSupport) }
    }

    private func writeMessage(subject: String, messageID: String) throws {
        let dir = tempMail.appendingPathComponent("acct/INBOX/cur", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let eml = """
        From: S <s@x.example>
        To: Me <me@y.example>
        Subject: \(subject)
        Message-ID: <\(messageID)>
        Date: Mon, 1 Jan 2026 00:00:00 +0000

        Body.
        """
        try eml.write(toFile: dir.appendingPathComponent(MaildirMessage.uniqueFilename()).path,
                      atomically: true, encoding: .utf8)
    }

    private func notmuchNew() async throws {
        BundledTools.ensureNotmuchConfig()
        _ = try await Subprocess.run(BundledTools.path(for: "notmuch"), ["new"],
                                     env: BundledTools.childEnvironment)
    }

    func test_newConfig_stampsFreshTag_andMigrationUpgradesOldConfigs() throws {
        BundledTools.ensureNotmuchConfig()
        let url = tempSupport.appendingPathComponent("notmuch-config")
        var content = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(content.contains("tags=unread;inbox;\(NotmuchClient.freshTag);"),
                      "fresh installs stamp arrivals")
        // Simulate a pre-0.0.58 config and re-run: the migration upgrades it.
        content = content.replacingOccurrences(of: ";\(NotmuchClient.freshTag);", with: ";")
        try content.write(to: url, atomically: true, encoding: .utf8)
        BundledTools.ensureNotmuchConfig()
        let migrated = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(migrated.contains("tags=unread;inbox;\(NotmuchClient.freshTag);"),
                      "existing installs migrate in place")
        // Idempotent: running again changes nothing.
        BundledTools.ensureNotmuchConfig()
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), migrated)
    }

    func test_arrivalFires_thenRetagStormCannotImpersonateArrivals() async throws {
        try await notmuchNew()
        let state = AppState()
        let a = Workflow(name: "A", enabled: true, condition: "subject:freshme",
                         actions: [.tag(add: ["handled"], remove: [], freeform: false)])
        state.workflows = [a]
        await state.runWorkflows()   // primes

        let mid = "fresh-1@x.example"
        try writeMessage(subject: "freshme now", messageID: mid)
        try await notmuchNew()
        await state.runWorkflows()
        XCTAssertEqual(state.workflowActivity.entries.count, 1, "the real arrival fires")

        // The tick's tail strips the marker once consumers have run.
        await state.clearFreshArrivalMarkers()
        let stillFresh = try await state.notmuch.count(
            .freeText("\(NotmuchClient.idTerm(mid)) and tag:\(NotmuchClient.freshTag)"),
            includeSnoozed: true, lane: .background)
        XCTAssertEqual(stillFresh, 0, "processed arrivals lose the marker")

        // Enable a SECOND workflow with the same condition — its seen-ring has
        // never seen the message, so only the MARKER can protect it. Then
        // simulate the heal: a mass retag bumping the message's lastmod.
        let b = Workflow(name: "B", enabled: true, condition: "subject:freshme",
                         actions: [.notify(priority: .standard, body: nil, sound: false)])
        state.workflows = [a, b]
        await state.runWorkflows()   // primes B at the current revision
        try await state.notmuch.tag(add: ["llm-reviewed"], matching: NotmuchClient.idTerm(mid),
                                    lane: .background)
        await state.runWorkflows()
        XCTAssertEqual(state.workflowActivity.entries.count, 1,
                       "a retag bumping lastmod must NOT read as an arrival — no new firing, no banner")
    }
}
