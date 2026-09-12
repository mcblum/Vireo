import XCTest
@testable import Vireo

/// The `reminderFired` trigger (WORKFLOWS.md §3 "reminderFired"): eligibility
/// filtering, the fired-message→matching-workflows decision (Mail.app rules
/// semantics on ONE message), and the `.reminder` run origin's declared
/// semantics (never waits on `{{summary}}`, never marks the arrival seen-ring
/// — an escalation, not an arrival guard). Pure/unit — same style as
/// `WorkflowTriggerScopeTests` and `WorkflowManualRunTests`: the engine wake
/// itself (`AppState.wake`/`runReminderFiredWorkflows`) has no existing
/// notmuch integration harness to extend, so the seams it depends on
/// (eligibility, the decision list, origin behavior) are tested directly.
final class WorkflowReminderTriggerEligibilityTests: XCTestCase {

    private func workflow(name: String = "w", enabled: Bool = true,
                          trigger: WorkflowTrigger = .reminderFired,
                          stopProcessing: Bool = false,
                          actions: [WorkflowAction] = [.archive]) -> Workflow {
        Workflow(name: name, enabled: enabled, trigger: trigger,
                 condition: "from:*@client.example.com", stopProcessing: stopProcessing,
                 actions: actions)
    }

    func test_onlyEnabled_unparked_reminderFiredWorkflows_areActive() {
        let good = workflow(name: "Escalation")
        let disabled = workflow(name: "Disabled", enabled: false)
        let otherTrigger = workflow(name: "Nightly sweep", trigger: .scheduled)
        let parked = workflow(name: "Future action", actions: [.unknown(type: "llmSummarize", raw: nil)])
        let result = AppState.activeReminderWorkflows([good, disabled, otherTrigger, parked])
        XCTAssertEqual(result.map(\.name), ["Escalation"])
    }

    func test_preservesConfigOrder() {
        let a = workflow(name: "A")
        let b = workflow(name: "B")
        let c = workflow(name: "C")
        XCTAssertEqual(AppState.activeReminderWorkflows([c, a, b]).map(\.name), ["C", "A", "B"])
    }
}

/// The pure fired-message→run-list decision: Mail.app rules semantics
/// (`stopProcessing`) applied to the ONE message a reminder fired on. The
/// caller supplies which workflow ids matched (from notmuch); this function
/// never touches notmuch itself.
final class WorkflowReminderFiredRunListTests: XCTestCase {

    private func workflow(_ name: String, stopProcessing: Bool = false) -> Workflow {
        Workflow(id: UUID(), name: name, trigger: .reminderFired,
                 condition: "q", stopProcessing: stopProcessing, actions: [.archive])
    }

    func test_onlyMatchedWorkflowsRun() {
        let a = workflow("A"); let b = workflow("B"); let c = workflow("C")
        let run = AppState.reminderFiredRunList([a, b, c], matching: [b.id])
        XCTAssertEqual(run.map(\.name), ["B"])
    }

    func test_noMatches_yieldsEmptyRun() {
        let a = workflow("A")
        XCTAssertTrue(AppState.reminderFiredRunList([a], matching: []).isEmpty)
    }

    func test_matchesRunInArrayOrder() {
        let a = workflow("A"); let b = workflow("B"); let c = workflow("C")
        let run = AppState.reminderFiredRunList([a, b, c], matching: [c.id, a.id])
        XCTAssertEqual(run.map(\.name), ["A", "C"], "array order, not match-set order")
    }

    func test_stopProcessing_shortCircuitsLaterMatches() {
        let a = workflow("A", stopProcessing: true)
        let b = workflow("B")
        let c = workflow("C")
        let run = AppState.reminderFiredRunList([a, b, c], matching: [a.id, b.id, c.id])
        XCTAssertEqual(run.map(\.name), ["A"], "A's stopProcessing skips B and C even though both matched")
    }

    func test_stopProcessing_onlyAppliesAfterAMatch() {
        // A doesn't match — its stopProcessing is irrelevant; B and C still run.
        let a = workflow("A", stopProcessing: true)
        let b = workflow("B")
        let c = workflow("C")
        let run = AppState.reminderFiredRunList([a, b, c], matching: [b.id, c.id])
        XCTAssertEqual(run.map(\.name), ["B", "C"])
    }

    func test_nonStoppingMatchesAllRun() {
        let a = workflow("A"); let b = workflow("B"); let c = workflow("C")
        let run = AppState.reminderFiredRunList([a, b, c], matching: [a.id, b.id, c.id])
        XCTAssertEqual(run.map(\.name), ["A", "B", "C"])
    }
}

/// The `.reminder` run origin's declared semantics — an escalation, not an
/// arrival guard: never waits on `{{summary}}` (the mail is old; a summary
/// either already exists or never will in time), and never marks the arrival
/// seen-ring (a re-snoozed reminder that fires again later must be able to
/// escalate again).
final class WorkflowReminderRunOriginTests: XCTestCase {

    func test_reminder_rawValueIsShortLowercase() {
        // Activity receipts print `entry.origin` verbatim as the badge text
        // (WorkflowsSettings.swift) — must stay a short lowercase word like
        // its siblings ("arrival", "apply", "scheduled", "manual").
        XCTAssertEqual(AppState.WorkflowRunOrigin.reminder.rawValue, "reminder")
    }

    func test_reminder_isNotALiveArrival_neverWaitsOnSummary() {
        // The reminded mail is old — its summary either already exists or
        // isn't coming; a reminder-fired run must not block on it the way a
        // live arrival does.
        XCTAssertFalse(AppState.WorkflowRunOrigin.reminder.isLiveArrival)
    }

    func test_reminder_neverMarksTheSeenRing() {
        // Same exception as `manual`, for a different reason: a manual run is
        // a macro (the click is the authority); a reminder-fired run is an
        // escalation (a re-snoozed reminder that wakes again must be able to
        // escalate again) — either way, it never touches the arrival
        // watermark/ring.
        XCTAssertFalse(AppState.WorkflowRunOrigin.reminder.marksSeenRing)
        XCTAssertFalse(AppState.WorkflowRunOrigin.manual.marksSeenRing)
        XCTAssertTrue(AppState.WorkflowRunOrigin.arrival.marksSeenRing)
        XCTAssertTrue(AppState.WorkflowRunOrigin.apply.marksSeenRing)
        XCTAssertTrue(AppState.WorkflowRunOrigin.scheduled.marksSeenRing)
    }

    func test_reminder_isBatchRunInActivityLog() {
        // The badge in Settings ▸ Workflows shows for anything that isn't a
        // live arrival — a reminder-fired receipt gets a badge like
        // "apply"/"scheduled"/"manual" get theirs.
        let entry = WorkflowActivityLog.Entry(date: Date(), workflowID: UUID(), workflowName: "w",
                                              messageID: "m1", subject: "s", from: "f",
                                              actions: ["webhook hooks.slack.com"], failures: [],
                                              origin: AppState.WorkflowRunOrigin.reminder.rawValue)
        XCTAssertTrue(entry.isBatchRun)
        XCTAssertEqual(entry.origin, "reminder")
    }
}
