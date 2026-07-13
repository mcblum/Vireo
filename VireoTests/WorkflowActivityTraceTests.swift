import XCTest
@testable import Vireo

/// The consolidated Activity view's pure decisions (WorkflowActivityTrace):
/// the filter predicate (workflow / problems-only / free text), the compact
/// row summary, and tolerant decoding of receipts written before the trace
/// fields existed. Hermetic via `supportDirectoryOverride`.
@MainActor
final class WorkflowActivityTraceTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("workflow-trace-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        BundledTools.supportDirectoryOverride = tempRoot
    }

    override func tearDownWithError() throws {
        BundledTools.supportDirectoryOverride = nil
        try? FileManager.default.removeItem(at: tempRoot)
    }

    private func entry(workflowID: UUID = UUID(), name: String = "Newsletters",
                       subject: String = "Weekly digest", from: String = "News <news@example.com>",
                       actions: [String] = ["archive"], failures: [String] = [],
                       origin: String = "arrival",
                       runID: UUID? = nil) -> WorkflowActivityLog.Entry {
        .init(date: Date(), workflowID: workflowID, workflowName: name,
              messageID: "mid-1@example.com", subject: subject, from: from,
              actions: actions, failures: failures, origin: origin, runID: runID)
    }

    private func matches(_ e: WorkflowActivityLog.Entry,
                         filter: WorkflowActivityTrace.Filter) -> Bool {
        WorkflowActivityTrace.matches(e, filter: filter,
                                      haystack: WorkflowActivityTrace.haystack(e))
    }

    // MARK: - Filter predicate

    func test_filter_byWorkflow() {
        let a = UUID(), b = UUID()
        let mine = entry(workflowID: a)
        let other = entry(workflowID: b)
        let filter = WorkflowActivityTrace.Filter(workflowID: a)
        XCTAssertTrue(matches(mine, filter: filter))
        XCTAssertFalse(matches(other, filter: filter))
        // nil = all workflows
        XCTAssertTrue(matches(other, filter: .init()))
    }

    func test_filter_problemsOnly_failuresAndSkipsCount_cleanRunsDont() {
        let clean = entry(actions: ["move to School", "notify"])
        let failed = entry(actions: ["move to School"], failures: ["webhook x: HTTP 500"])
        let skippedSpam = entry(actions: [AppState.workflowMarkSpamSkippedReceipt])
        let skippedBudget = entry(actions: ["llm: daily budget (50) reached — skipped"])
        let filter = WorkflowActivityTrace.Filter(problemsOnly: true)
        XCTAssertFalse(matches(clean, filter: filter))
        XCTAssertTrue(matches(failed, filter: filter))
        XCTAssertTrue(matches(skippedSpam, filter: filter))
        XCTAssertTrue(matches(skippedBudget, filter: filter))
    }

    func test_filter_freeText_overSubjectFromActionsAndName() {
        let e = entry(name: "Kids school", subject: "Field trip форма",
                      from: "Teacher <t@school.example>",
                      actions: ["move to School"], failures: ["webhook hooks.slack.com: timed out"])
        XCTAssertTrue(matches(e, filter: .init(query: "field TRIP")), "subject, case-insensitive")
        XCTAssertTrue(matches(e, filter: .init(query: "t@school")), "sender address")
        XCTAssertTrue(matches(e, filter: .init(query: "move to school")), "action text")
        XCTAssertTrue(matches(e, filter: .init(query: "slack")), "failure text")
        XCTAssertTrue(matches(e, filter: .init(query: "kids")), "workflow name")
        XCTAssertFalse(matches(e, filter: .init(query: "invoice")))
        // Whitespace-only queries are no filter at all.
        XCTAssertTrue(matches(e, filter: .init(query: "   ")))
    }

    func test_filter_combines_allThreeAxes() {
        let id = UUID()
        let target = entry(workflowID: id, subject: "Invoice due",
                           actions: [], failures: ["move: folder rendered empty"])
        XCTAssertTrue(matches(target, filter: .init(workflowID: id, problemsOnly: true,
                                                    query: "invoice")))
        XCTAssertFalse(matches(target, filter: .init(workflowID: UUID(), problemsOnly: true,
                                                     query: "invoice")))
    }

    // MARK: - Row summary

    func test_summaryLine_joinsActions_marksFailures() {
        let e = entry(actions: ["move to School", "tag +school"],
                      failures: ["webhook hooks.slack.com: timed out"])
        XCTAssertEqual(WorkflowActivityTrace.summaryLine(e),
                       "move to School · tag +school · ✗ webhook hooks.slack.com: timed out")
    }

    func test_summaryLine_skipReceipts_passThroughVerbatim() {
        let e = entry(actions: [AppState.workflowMarkSpamSkippedReceipt])
        XCTAssertEqual(WorkflowActivityTrace.summaryLine(e),
                       "markSpam: skipped — user marked not spam")
    }

    func test_summaryLine_emptyReceipt_readsHonestly() {
        XCTAssertEqual(WorkflowActivityTrace.summaryLine(entry(actions: [], failures: [])),
                       "no actions ran")
    }

    // MARK: - Old-shape receipts (tolerant decode → still render)

    func test_legacyEntry_missingRunIDAndOrigin_decodesAndRenders() throws {
        // A 0.0.36-era receipt: `retroactive`, no origin, no runID.
        let legacy = #"[{"date":"2026-07-01T12:00:00Z","workflowID":"\#(UUID().uuidString)","workflowName":"w","messageID":"m1","subject":"s","from":"f","actions":["archive"],"failures":[],"retroactive":true}]"#
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let entries = try decoder.decode([WorkflowActivityLog.Entry].self, from: Data(legacy.utf8))
        let e = try XCTUnwrap(entries.first)
        XCTAssertNil(e.runID, "older receipts carry no run id — rendered as absent, never invented")
        XCTAssertEqual(e.origin, "apply")
        XCTAssertEqual(WorkflowActivityTrace.summaryLine(e), "archive")
        XCTAssertTrue(matches(e, filter: .init(query: "archive")))
    }

    func test_runID_roundTrips_throughPersistence() throws {
        let run = UUID()
        do {
            let log = WorkflowActivityLog()
            log.append(entry(runID: run))
        }
        let reloaded = WorkflowActivityLog()
        XCTAssertEqual(reloaded.entries.first?.runID, run)
    }

    // MARK: - Workflow picker choices

    func test_workflowChoices_distinct_newestFirst_keepDeletedWorkflowNames() {
        let a = UUID(), b = UUID()
        // entries[] is newest-first, like the log keeps it.
        let entries = [entry(workflowID: b, name: "Later"),
                       entry(workflowID: a, name: "Kids school"),
                       entry(workflowID: b, name: "Later (old name)")]
        let choices = WorkflowActivityTrace.workflowChoices(entries)
        XCTAssertEqual(choices.map(\.id), [b, a])
        XCTAssertEqual(choices.map(\.name), ["Later", "Kids school"],
                       "the newest receipt's name wins; deleted workflows stay filterable")
    }

    // MARK: - Retention (the pane footer documents this cap)

    func test_retention_capIsBounded_prunesOldestFirst() {
        // The store is the receipt trail the pane renders — bounded, newest
        // kept. (The append/cap mechanics are covered in WorkflowStoreTests;
        // this pins the CONTRACT the footer text states.)
        XCTAssertEqual(WorkflowActivityLog.entryLimit, 500)
        let log = WorkflowActivityLog()
        for i in 0..<(WorkflowActivityLog.entryLimit + 1) {
            log.append(.init(date: Date(), workflowID: UUID(), workflowName: "w",
                             messageID: "m\(i)", subject: "s", from: "f",
                             actions: [], failures: []))
        }
        XCTAssertEqual(log.entries.count, WorkflowActivityLog.entryLimit)
        XCTAssertEqual(log.entries.first?.messageID, "m\(WorkflowActivityLog.entryLimit)")
        XCTAssertEqual(log.entries.last?.messageID, "m1", "oldest (m0) pruned first")
    }
}
