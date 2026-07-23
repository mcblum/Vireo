import XCTest
@testable import Vireo

/// The assistant's LIVE queue — the state behind the list's "waiting" dot and
/// "working on it" glyph (`LLMActivityLog.queued` / `.processing`).
///
/// The invariant these pin: a dot must never outlive the pass that put it there.
/// Every pass claims a batch and clears it on EVERY exit — including the
/// mid-pass `break` when the model box drops — because a row stuck showing
/// "waiting" for work nobody is going to do is worse than no indicator at all.
/// Hermetic via `supportDirectoryOverride` (the log persists to Application
/// Support; a bare init would read the maintainer's real verdict store).
@MainActor
final class AssistantQueueTests: XCTestCase {

    private var tempSupport: URL!

    override func setUp() {
        super.setUp()
        tempSupport = FileManager.default.temporaryDirectory
            .appendingPathComponent("assistant-queue-\(UUID().uuidString)")
        BundledTools.supportDirectoryOverride = tempSupport
    }

    override func tearDown() {
        BundledTools.supportDirectoryOverride = nil
        if let tempSupport { try? FileManager.default.removeItem(at: tempSupport) }
        super.tearDown()
    }

    func test_enqueueClaimsTheBatch() {
        let log = LLMActivityLog()
        log.enqueue(["a@x", "b@x"])
        XCTAssertEqual(log.queued, ["a@x", "b@x"])
        XCTAssertTrue(log.processing.isEmpty)
    }

    func test_beginProcessingMovesOutOfTheQueue() {
        // A message is in exactly one live state at a time — never both dots at once.
        let log = LLMActivityLog()
        log.enqueue(["a@x", "b@x"])
        log.beginProcessing("a@x")
        XCTAssertEqual(log.queued, ["b@x"])
        XCTAssertEqual(log.processing, ["a@x"])
    }

    func test_endProcessingLeavesNoLiveState() {
        let log = LLMActivityLog()
        log.enqueue(["a@x"])
        log.beginProcessing("a@x")
        log.endProcessing("a@x")
        XCTAssertTrue(log.queued.isEmpty)
        XCTAssertTrue(log.processing.isEmpty)
    }

    /// The mid-pass halt: the model box goes away, the loop breaks, and the
    /// remaining claimed rows are NOT going to be scanned by this pass.
    func test_clearQueueDropsEverythingStillClaimed() {
        let log = LLMActivityLog()
        log.enqueue(["a@x", "b@x", "c@x"])
        log.beginProcessing("a@x")
        log.clearQueue()
        XCTAssertTrue(log.queued.isEmpty)
        XCTAssertTrue(log.processing.isEmpty)
    }

    func test_resetClearsTheQueueToo() {
        let log = LLMActivityLog()
        log.enqueue(["a@x"])
        log.beginProcessing("a@x")
        log.reset()
        XCTAssertTrue(log.queued.isEmpty)
        XCTAssertTrue(log.processing.isEmpty)
    }

    /// The queue is session-only by design: a relaunch must not restore dots for
    /// a pass that died with the process.
    func test_queueIsNotPersisted() {
        let log = LLMActivityLog()
        log.enqueue(["a@x"])
        let reloaded = LLMActivityLog()   // re-reads llm-verdicts.json
        XCTAssertTrue(reloaded.queued.isEmpty)
    }

    /// Every live-state change bumps `revision` — that's the signal the message
    /// list debounces on to rebuild badges. Without it the dot never appears.
    func test_liveStateChangesBumpRevision() {
        let log = LLMActivityLog()
        let start = log.revision
        log.enqueue(["a@x"])
        XCTAssertGreaterThan(log.revision, start, "enqueue must notify observers")
        let afterEnqueue = log.revision
        log.beginProcessing("a@x")
        XCTAssertGreaterThan(log.revision, afterEnqueue, "beginProcessing must notify observers")
        let afterBegin = log.revision
        log.endProcessing("a@x")
        XCTAssertGreaterThan(log.revision, afterBegin, "endProcessing must notify observers")
    }

    /// A no-op claim must not churn the list: `enqueue([])` on an empty queue and
    /// `clearQueue()` with nothing claimed both happen on every quiet sync.
    func test_noOpsDoNotBumpRevision() {
        let log = LLMActivityLog()
        let start = log.revision
        log.enqueue([])
        log.clearQueue()
        XCTAssertEqual(log.revision, start)
    }
}
