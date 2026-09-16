import XCTest
@testable import Vireo

/// Tests for `BadgePolicy.shouldShowInList` — the noise-reduction rule (0.0.76
/// design pass): routine outcomes (`.ok`/`.trusted`) must never draw a mark in
/// the message list, no matter how many rows are showing at once; everything
/// else — an exception worth flagging, or a live in-progress state — keeps
/// showing one. Pinned here independent of the view so the rule can't silently
/// drift back to "badge everything" the way it did before this pass.
final class BadgePolicyTests: XCTestCase {

    func test_routineOutcomesShowNoMarkInList() {
        XCTAssertFalse(BadgePolicy.shouldShowInList(.ok))
        XCTAssertFalse(BadgePolicy.shouldShowInList(.trusted))
    }

    func test_snippetOnlyShowsNoMark() {
        // A body-preview snippet never had a verdict to show in the first place.
        XCTAssertFalse(BadgePolicy.shouldShowInList(.summaryOnly))
    }

    func test_exceptionsKeepTheirMark() {
        for kind: AssistantBadge.Kind in [.wouldFlag, .spam, .error, .summarized] {
            XCTAssertTrue(BadgePolicy.shouldShowInList(kind), "\(kind) should keep its mark")
        }
    }

    func test_liveStatesKeepTheirMark() {
        // The queue dot / working glyph are transient and asked-for, not routine noise.
        XCTAssertTrue(BadgePolicy.shouldShowInList(.queued))
        XCTAssertTrue(BadgePolicy.shouldShowInList(.working))
    }

    /// `AssistantBadge.hasMark` must defer entirely to the policy — this is the
    /// integration point the view actually reads.
    func test_hasMarkMatchesPolicyForEveryKind() {
        let activity = LLMActivity(date: Date(), from: "a@b.com", subject: "s", model: "test",
                                   verdict: "ham", confidence: 0.5, category: nil, reason: nil,
                                   latencyMs: 1)
        XCTAssertEqual(AssistantBadge(activity, isTrusted: false)?.hasMark, false)   // .ok
        XCTAssertEqual(AssistantBadge(activity, isTrusted: true)?.hasMark, false)    // .trusted
        XCTAssertEqual(AssistantBadge(snippet: "preview").hasMark, false)            // .summaryOnly

        let spamApplied = LLMActivity(date: Date(), from: "a@b.com", subject: "s", model: "test",
                                      verdict: "spam", confidence: 0.9, category: nil, reason: nil,
                                      latencyMs: 1, applied: true)
        XCTAssertEqual(AssistantBadge(spamApplied)?.hasMark, true)                   // .spam
        XCTAssertEqual(AssistantBadge(working: true, summary: "").hasMark, true)     // .working
        XCTAssertEqual(AssistantBadge(working: false, summary: "").hasMark, true)    // .queued
    }
}
