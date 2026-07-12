import XCTest
@testable import Vireo

/// The assistant pipeline's correctness guards (see AssistantGuards.swift +
/// LLMActivityLog): user decisions are inviolable, one classification per
/// message (not per file), drafts/own mail stay out of the pipeline, and the
/// persisted verdict store is the durable watermark. Pure seams — no notmuch,
/// no model, no AppState harness.
@MainActor
final class AssistantGuardTests: XCTestCase {

    // MARK: - llm tag write selector (user decisions inviolable, notmuch side)

    func test_automaticTagWriteIsGuardedByUserTag() {
        XCTAssertEqual(AppState.llmTagSelector(messageID: "m@x", userDecided: false),
                       "id:\"m@x\" and not tag:llm-user")
    }

    func test_userTagWriteIsUnconditional() {
        XCTAssertEqual(AppState.llmTagSelector(messageID: "m@x", userDecided: true), "id:\"m@x\"")
    }

    // MARK: - LLMActivityLog: user decisions inviolable (store side)

    private var tempSupport: URL!

    override func setUp() {
        super.setUp()
        tempSupport = FileManager.default.temporaryDirectory
            .appendingPathComponent("assistant-guards-\(UUID().uuidString)")
        BundledTools.supportDirectoryOverride = tempSupport
    }

    override func tearDown() {
        BundledTools.supportDirectoryOverride = nil
        if let tempSupport { try? FileManager.default.removeItem(at: tempSupport) }
        super.tearDown()
    }

    private func verdict(_ v: String, mid: String = "m@x", summary: String? = nil) -> LLMActivity {
        LLMActivity(date: Date(), from: "a@b.com", subject: "s", messageID: mid,
                    model: "test", verdict: v, confidence: 0.9, category: nil,
                    reason: nil, latencyMs: 1, applied: false, summary: summary)
    }

    func test_modelCannotReflagUserHamAsSpam() {
        let log = LLMActivityLog()
        log.record(verdict("spam"))
        log.setUserDecision(messageID: "m@x", spam: false)   // user: NOT spam
        log.record(verdict("spam"))                          // model tries again
        XCTAssertEqual(log.byMessage["m@x"]?.verdict, "ham")
        XCTAssertEqual(log.byMessage["m@x"]?.userDecided, true)
    }

    func test_modelCannotUnflagUserSpam() {
        let log = LLMActivityLog()
        log.record(verdict("ham"))
        log.setUserDecision(messageID: "m@x", spam: true)    // user: IS spam
        log.record(verdict("ham"))                           // model disagrees later
        XCTAssertEqual(log.byMessage["m@x"]?.verdict, "spam")
        XCTAssertEqual(log.byMessage["m@x"]?.userDecided, true)
    }

    func test_userDecisionUpsertsWhenNeverReviewed() {
        // The store is the durable watermark (tags die with a maildir wipe), so a
        // user decision must be persisted even for mail the assistant never saw.
        let log = LLMActivityLog()
        log.setUserDecision(messageID: "fresh@x", spam: false)
        XCTAssertEqual(log.byMessage["fresh@x"]?.verdict, "ham")
        XCTAssertEqual(log.byMessage["fresh@x"]?.userDecided, true)
        XCTAssertEqual(log.byMessage["fresh@x"]?.resolved, true)
    }

    func test_userDecisionSurvivesReload() {
        let first = LLMActivityLog()
        first.setUserDecision(messageID: "m@x", spam: false)
        let reloaded = LLMActivityLog()   // re-reads llm-verdicts.json
        XCTAssertEqual(reloaded.byMessage["m@x"]?.verdict, "ham")
        XCTAssertEqual(reloaded.byMessage["m@x"]?.userDecided, true)
    }

    func test_summaryIsAdoptedOntoUserDecidedEntry() {
        // A later automatic pass may still contribute a summary — additive only;
        // the verdict stays the user's.
        let log = LLMActivityLog()
        log.record(verdict("spam"))
        log.setUserDecision(messageID: "m@x", spam: false)
        log.record(verdict("spam", summary: "Weekly recipes newsletter"))
        XCTAssertEqual(log.byMessage["m@x"]?.verdict, "ham")
        XCTAssertEqual(log.byMessage["m@x"]?.summary, "Weekly recipes newsletter")
    }

    func test_normalReviewStillReplaces() {
        // Without a user decision, a re-review replaces the entry as before.
        let log = LLMActivityLog()
        log.record(verdict("ham"))
        log.record(verdict("spam"))
        XCTAssertEqual(log.byMessage["m@x"]?.verdict, "spam")
    }
}
