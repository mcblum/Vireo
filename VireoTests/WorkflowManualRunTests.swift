import XCTest
@testable import Vireo

/// Manual "Run on selection" (WORKFLOWS.md §3 "manual"): eligibility for the
/// context-menu submenu, selection→message-scope resolution (thread → every
/// message in it, never anded with the condition), and the origin plumbing
/// that makes runs repeatable by design (no seen-ring touch). Pure/unit —
/// same style as `WorkflowTriggerScopeTests` and `WorkflowStoreTests`; the
/// engine execution loop itself (`executeWorkflow`) has no existing
/// AppState+notmuch test harness to extend, so the seams it depends on
/// (eligibility, selector, origin behavior) are tested directly instead.
final class WorkflowManualRunEligibilityTests: XCTestCase {

    private func workflow(name: String = "w", enabled: Bool = true,
                          trigger: WorkflowTrigger = .messageReceived,
                          actions: [WorkflowAction] = [.archive]) -> Workflow {
        Workflow(name: name, enabled: enabled, trigger: trigger,
                 condition: "is:unread", actions: actions)
    }

    func test_disabledWorkflowWithActions_isEligible() {
        // The whole point of the trigger: a disabled workflow with actions is
        // "a macro that never auto-fires" — exactly the pattern it exists for.
        let disabled = workflow(name: "Disabled macro", enabled: false)
        XCTAssertEqual(AppState.eligibleForManualRun([disabled]).map(\.name), ["Disabled macro"])
    }

    func test_enabledWorkflowWithActions_isEligible() {
        let enabled = workflow(name: "Enabled macro", enabled: true)
        XCTAssertEqual(AppState.eligibleForManualRun([enabled]).map(\.name), ["Enabled macro"])
    }

    func test_zeroActionWorkflow_isExcluded() {
        let empty = workflow(name: "No actions", actions: [])
        XCTAssertTrue(AppState.eligibleForManualRun([empty]).isEmpty)
    }

    func test_parkedWorkflow_isExcluded() {
        // needsNewerVireo via an unknown trigger...
        let unknownTrigger = workflow(name: "Future trigger", trigger: .unknown("moonPhase"))
        XCTAssertTrue(unknownTrigger.needsNewerVireo)
        // ...and via an unknown action type — either parks it, either way it's
        // never offered (running what we can't faithfully execute is the one
        // thing needsNewerVireo exists to prevent).
        let unknownAction = workflow(name: "Future action", actions: [.unknown(type: "llmSummarize", raw: nil)])
        XCTAssertTrue(unknownAction.needsNewerVireo)
        XCTAssertTrue(AppState.eligibleForManualRun([unknownTrigger, unknownAction]).isEmpty)
    }

    func test_scheduledAndSentWorkflows_areEligibleToo() {
        // Manual run is orthogonal to trigger (WORKFLOWS.md: "it's a run
        // origin, not a trigger") — a scheduled, messageSent, or reminderFired
        // workflow is just as runnable as a manual click as messageReceived is.
        let scheduled = workflow(name: "Nightly sweep", trigger: .scheduled)
        let sent = workflow(name: "Follow-up", trigger: .messageSent)
        let reminder = workflow(name: "Escalation", trigger: .reminderFired)
        XCTAssertEqual(AppState.eligibleForManualRun([scheduled, sent, reminder]).map(\.name),
                       ["Nightly sweep", "Follow-up", "Escalation"])
    }

    func test_mixedList_filtersAndPreservesOrder() {
        let keepA = workflow(name: "A")
        let dropEmpty = workflow(name: "B (empty)", actions: [])
        let keepDisabled = workflow(name: "C (disabled)", enabled: false)
        let dropParked = workflow(name: "D (parked)", trigger: .unknown("x"))
        let result = AppState.eligibleForManualRun([keepA, dropEmpty, keepDisabled, dropParked])
        XCTAssertEqual(result.map(\.name), ["A", "C (disabled)"],
                       "menu order follows config order; ineligible ones are dropped in place")
    }
}

/// Selection → message-scope resolution: a thread selection expands to every
/// message in that thread (the same resolution `AppState.selector(threads:)`
/// gives the other context-menu triage verbs), and is NEVER anded with the
/// workflow's condition — the selection IS the scope (macro semantics).
final class WorkflowManualRunSelectorTests: XCTestCase {

    func test_singleThread_wrapsOneClause() {
        XCTAssertEqual(AppState.manualRunSelector(threadIDs: ["t1"]), "(thread:t1)")
    }

    func test_multipleThreads_orTogether_inSelectionOrder() {
        XCTAssertEqual(AppState.manualRunSelector(threadIDs: ["t1", "t2", "t3"]),
                       "(thread:t1 or thread:t2 or thread:t3)")
    }

    func test_emptySelection_isNil() {
        XCTAssertNil(AppState.manualRunSelector(threadIDs: []), "nothing selected → nothing to run")
    }

    func test_selectorIsPure_hasNoConditionInput() {
        // There is deliberately no `condition` parameter on this function at
        // all — the type signature itself is the proof that a manual run
        // never re-asks the workflow's condition; the selection is the whole
        // scope, unlike `workflowMatchSelector` which always compiles one in.
        let selector = AppState.manualRunSelector(threadIDs: ["t1"])
        XCTAssertEqual(selector, "(thread:t1)")
    }
}

/// The origin plumbing that makes manual runs repeatable BY DESIGN: unlike
/// every other origin, `.manual` never marks the per-workflow seen-ring, so
/// running the same workflow twice on the same selection acts twice. This
/// property is the entire mechanism — `runWorkflowOnSelection` never calls
/// `workflowState.markSeen` at all (see WorkflowManualRun.swift), so proving
/// the origin's declared behavior here is the direct test of that decision.
final class WorkflowRunOriginTests: XCTestCase {

    func test_manual_rawValueIsShortLowercase() {
        // Activity receipts print `entry.origin` verbatim as the badge text
        // (WorkflowsSettings.swift) — must stay a short lowercase word like
        // its siblings ("arrival", "apply", "scheduled").
        XCTAssertEqual(AppState.WorkflowRunOrigin.manual.rawValue, "manual")
    }

    func test_manual_isNotALiveArrival_neverWaitsOnSummary() {
        // A manual run is a synchronous user gesture — it must not block on
        // the assistant's {{summary}} the way a live arrival does.
        XCTAssertFalse(AppState.WorkflowRunOrigin.manual.isLiveArrival)
    }

    func test_manual_skipsTheSeenRing_arrivalStyleOriginsMark() {
        // (No longer the ONLY skipper — `.reminder` skips too, for its own
        // reason; the full origin × property table lives in
        // WorkflowOriginMatrixTests.)
        XCTAssertFalse(AppState.WorkflowRunOrigin.manual.marksSeenRing,
                       "manual runs are repeatable by design — the click is the authority")
        XCTAssertTrue(AppState.WorkflowRunOrigin.arrival.marksSeenRing)
        XCTAssertTrue(AppState.WorkflowRunOrigin.apply.marksSeenRing)
        XCTAssertTrue(AppState.WorkflowRunOrigin.scheduled.marksSeenRing)
    }

    func test_manual_isBatchRunInActivityLog() {
        // The badge in Settings ▸ Workflows shows for anything that isn't a
        // live arrival — a manual run's receipt gets the "manual" badge like
        // "apply"/"scheduled" get theirs.
        let entry = WorkflowActivityLog.Entry(date: Date(), workflowID: UUID(), workflowName: "w",
                                              messageID: "m1", subject: "s", from: "f",
                                              actions: ["archive"], failures: [],
                                              origin: AppState.WorkflowRunOrigin.manual.rawValue)
        XCTAssertTrue(entry.isBatchRun)
        XCTAssertEqual(entry.origin, "manual")
    }
}
