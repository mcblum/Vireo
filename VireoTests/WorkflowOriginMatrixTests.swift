import XCTest
@testable import Vireo

/// The five run origins × every engine-behavior property they declare, pinned
/// as ONE table (WORKFLOWS.md §3). The per-origin files each pin their own
/// origin's story (WorkflowManualRunTests, WorkflowReminderTriggerTests);
/// this matrix is the cross-cut: a FUTURE origin can't ride in on defaults —
/// the switch below stops compiling until the new case decides each column.
@MainActor
final class WorkflowOriginMatrixTests: XCTestCase {

    private typealias Origin = AppState.WorkflowRunOrigin

    /// The expected row for each origin. Exhaustive switch, no default —
    /// adding a sixth origin breaks THIS function at compile time, forcing a
    /// conscious row (does it wait on {{summary}}? does it dedupe via the
    /// seen-ring?) instead of inheriting whatever the enum's computed
    /// properties happen to fall through to.
    private static func expectedRow(_ origin: Origin) -> (raw: String, isLiveArrival: Bool, marksSeenRing: Bool) {
        switch origin {
        case .arrival:   return ("arrival",   true,  true)
        case .apply:     return ("apply",     false, true)
        case .scheduled: return ("scheduled", false, true)
        case .manual:    return ("manual",    false, false)
        case .reminder:  return ("reminder",  false, false)
        }
    }

    private static let allOrigins: [Origin] = [.arrival, .apply, .scheduled, .manual, .reminder]

    func test_originMatrix_everyOriginDecidesEveryProperty() {
        for origin in Self.allOrigins {
            let row = Self.expectedRow(origin)
            XCTAssertEqual(origin.rawValue, row.raw,
                           "receipts print the origin verbatim as the badge — short lowercase words")
            XCTAssertEqual(origin.isLiveArrival, row.isLiveArrival,
                           "\(row.raw): only a live arrival may wait on {{summary}} — N × 45s is not a plan for batch origins")
            XCTAssertEqual(origin.marksSeenRing, row.marksSeenRing,
                           "\(row.raw): manual (a macro — the click is the authority) and reminder (an escalation — a re-snooze must escalate again) are the ONLY origins that skip the seen-ring")
        }
        XCTAssertEqual(Set(Self.allOrigins.map(\.rawValue)).count, Self.allOrigins.count,
                       "origin badges must stay distinct")
    }

    func test_onlyArrival_isLive() {
        // The {{summary}}-wait privilege is arrival's alone — derived here
        // from the matrix so the claim reads as one sentence.
        XCTAssertEqual(Self.allOrigins.filter(\.isLiveArrival), [.arrival])
    }

    func test_seenRingSkippers_areExactlyManualAndReminder() {
        XCTAssertEqual(Self.allOrigins.filter { !$0.marksSeenRing }, [.manual, .reminder])
    }

    /// The engine's documented ceilings (WORKFLOWS.md §9.2, the consent-alert
    /// copy, and MCP disclosures all quote these numbers) — changing one must
    /// be a conscious spec edit, not a drive-by.
    func test_engineCaps_matchTheDocumentedContract() {
        XCTAssertEqual(AppState.workflowArrivalCap, 200, "messages considered per workflow per tick")
        XCTAssertEqual(AppState.workflowTickWebhookCap, 50, "webhook firings per arrival tick")
        XCTAssertEqual(AppState.workflowTickLLMCap, 25, "model calls per arrival tick, all workflows")
        XCTAssertEqual(AppState.workflowApplyCap, 2000, "messages per apply/scheduled/manual run")
        XCTAssertEqual(AppState.workflowApplyWebhookCap, 20, "webhook firings per batch run")
        XCTAssertEqual(AppState.workflowApplyLLMCap, 20,
                       "model calls per batch run — “an apply over 2,000 messages runs 20 model calls, the rest skip”")
    }
}
