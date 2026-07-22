import XCTest
@testable import Vireo

/// Tests for the assistant panel's per-message detail scope: the entry-resolution
/// priority (banner pop-out pin → collapsed focus → list selection, first id WITH
/// a recorded verdict wins) and the verdict→action-chip oracle.
final class AssistantMessageDetailTests: XCTestCase {

    private func entry(_ mid: String, verdict: String = "spam") -> LLMActivity {
        LLMActivity(date: Date(), from: "a@b.com", subject: "s", messageID: mid,
                    model: "test", verdict: verdict, confidence: 0.5, category: nil,
                    reason: "because", latencyMs: 1)
    }

    // MARK: resolveEntry priority

    func test_overrideBeatsFocusAndSelection() {
        let byMessage = ["pinned": entry("pinned"), "focused": entry("focused"), "selected": entry("selected")]
        let resolved = AssistantMessageDetailView.resolveEntry(
            ids: ["pinned", "focused", "selected"], byMessage: byMessage)
        XCTAssertEqual(resolved?.messageID, "pinned")
    }

    func test_focusBeatsSelection() {
        let byMessage = ["focused": entry("focused"), "selected": entry("selected")]
        let resolved = AssistantMessageDetailView.resolveEntry(
            ids: [nil, "focused", "selected"], byMessage: byMessage)
        XCTAssertEqual(resolved?.messageID, "focused")
    }

    func test_idWithoutEntryIsSkipped_notBlanking() {
        // The focused message was never reviewed, but the selected thread's entry
        // exists — the panel must fall through, not show an empty detail.
        let byMessage = ["selected": entry("selected")]
        let resolved = AssistantMessageDetailView.resolveEntry(
            ids: [nil, "focused-unreviewed", "selected"], byMessage: byMessage)
        XCTAssertEqual(resolved?.messageID, "selected")
    }

    func test_noMatchingEntryIsNil() {
        XCTAssertNil(AssistantMessageDetailView.resolveEntry(
            ids: [nil, "x", "y"], byMessage: ["z": entry("z")]))
        XCTAssertNil(AssistantMessageDetailView.resolveEntry(ids: [nil, nil, nil],
                                                             byMessage: ["z": entry("z")]))
    }

    // MARK: detail action chips (mirrors the feed rows' chip set)

    func test_actionsPerVerdict() {
        XCTAssertEqual(VerdictKind.ok.detailActions(outcome: nil), [.markSpam])
        XCTAssertEqual(VerdictKind.wouldFlag.detailActions(outcome: nil), [.markSpam, .notSpam])
        XCTAssertEqual(VerdictKind.spam.detailActions(outcome: nil), [.notSpam])
        XCTAssertEqual(VerdictKind.abstain.detailActions(outcome: nil), [.markSpam, .rescan])
        XCTAssertEqual(VerdictKind.error.detailActions(outcome: nil), [.retry])
    }

    func test_noActionsForTrustedOrSummary() {
        XCTAssertEqual(VerdictKind.trusted.detailActions(outcome: nil), [])
        XCTAssertEqual(VerdictKind.summary.detailActions(outcome: nil), [])
    }

    func test_outcomeSuppressesAllActions() {
        // Handled outside the assistant (deleted/archived/moved) — no chips,
        // whatever the verdict was.
        for kind: VerdictKind in [.ok, .wouldFlag, .spam, .abstain, .error] {
            XCTAssertEqual(kind.detailActions(outcome: "Deleted"), [], "\(kind)")
        }
    }
}
