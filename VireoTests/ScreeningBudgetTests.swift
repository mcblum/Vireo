import XCTest
@testable import Vireo

/// The `screenSenders` per-pass budget (perf wave 2026-07-19): the first-run
/// backfill walks the index in 1,000-message chunks, but at most
/// `screenChunksPerPass` chunks per sync pass — the `screened` watermark is the
/// resume point, so the next tick continues where the budget stopped. These
/// pin the pure continue/stop policy the loop runs on.
final class ScreeningBudgetTests: XCTestCase {

    private let chunk = 1000

    func test_fullChunksUnderBudget_continue() {
        for done in 1..<SpamPipeline.screenChunksPerPass {
            XCTAssertTrue(SpamPipeline.shouldContinueScreening(
                chunksDone: done, lastChunkCount: chunk, chunkSize: chunk),
                "chunk \(done) of a full backlog should keep going")
        }
    }

    func test_budgetSpent_stopsEvenWithWorkRemaining() {
        // The 5th full chunk means more work exists — the pass still stops
        // (incremental across syncs, not one minutes-long IO storm).
        XCTAssertFalse(SpamPipeline.shouldContinueScreening(
            chunksDone: SpamPipeline.screenChunksPerPass,
            lastChunkCount: chunk, chunkSize: chunk))
    }

    func test_shortChunk_stopsEarly_caughtUp() {
        // A partial chunk = the backlog is drained; no budget needed to stop.
        XCTAssertFalse(SpamPipeline.shouldContinueScreening(
            chunksDone: 1, lastChunkCount: 137, chunkSize: chunk))
        XCTAssertFalse(SpamPipeline.shouldContinueScreening(
            chunksDone: 1, lastChunkCount: 0, chunkSize: chunk))
    }

    func test_nextPass_resumes() {
        // A fresh pass resets its chunk counter — the same backlog that hit the
        // budget last tick screens again this tick (resume, not abandon).
        XCTAssertTrue(SpamPipeline.shouldContinueScreening(
            chunksDone: 1, lastChunkCount: chunk, chunkSize: chunk))
    }

    func test_budgetShape() {
        // 5 chunks × 1,000 messages: big enough to finish a normal mailbox in a
        // few passes, small enough that a first sync stays responsive.
        XCTAssertEqual(SpamPipeline.screenChunksPerPass, 5)
    }
}
