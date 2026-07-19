import XCTest
@testable import Vireo

/// The arrival-tick overlap fix (field find 2026-07-16): a workflow tick that
/// lands while a pass is running must queue a follow-up, not vanish — the
/// running pass captured its DB revision before this tick's mail was indexed,
/// so dropping the tick left the arrival waiting for the NEXT changed sync
/// (a GlitchTip alert filed 6 minutes late behind a screening backfill).
///
/// Isolated via `supportDirectoryOverride` so the engine never sees the real
/// config/store (a bare AppState would load the developer's live workflows
/// and could fire real actions from the test host — the .37 lesson).
@MainActor
final class WorkflowTickCoalesceTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("workflow-coalesce-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        BundledTools.supportDirectoryOverride = tempRoot
        // An EXISTING-install shape (config.json present, empty): keeps the
        // first-run New Mail seed (FirstRunSeed) out — this suite needs a
        // store with no active workflows so passes stay quick and flag-only.
        try Data(#"{"servers": [], "accounts": []}"#.utf8)
            .write(to: tempRoot.appendingPathComponent("config.json"))
    }

    override func tearDownWithError() throws {
        BundledTools.supportDirectoryOverride = nil
        try? FileManager.default.removeItem(at: tempRoot)
    }

    func test_overlappedTickQueuesFollowUp() async {
        let state = AppState()
        state.workflowRunInFlight = true
        XCTAssertFalse(state.workflowRerunRequested)
        await state.runWorkflows()
        XCTAssertTrue(state.workflowRerunRequested,
                      "a tick that hits the in-flight guard must request a re-run")
        XCTAssertTrue(state.workflowRunInFlight,
                      "the guard path must not clear the running pass's flag")
    }

    func test_uncontestedRunClearsBothFlags() async {
        let state = AppState()
        XCTAssertTrue(state.workflows.isEmpty, "isolated store must have no workflows")
        state.workflowRerunRequested = true   // stale request from a dead pass
        await state.runWorkflows()            // no active workflows → quick pass
        XCTAssertFalse(state.workflowRunInFlight)
        XCTAssertFalse(state.workflowRerunRequested,
                       "a completed run must consume any queued follow-up")
    }
}
