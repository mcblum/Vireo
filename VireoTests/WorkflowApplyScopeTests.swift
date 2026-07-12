import XCTest
@testable import Vireo

/// The MCP `test_workflow` / `apply_workflow` scope object (WORKFLOWS.md
/// §MCP): parsing/validation/clamping, and how it composes with a
/// workflow's condition — pure/unit, same style as
/// `WorkflowManualRunSelectorTests` (no AppState/notmuch harness exists, so
/// the seams these tools depend on are tested directly).
final class WorkflowApplyScopeTests: XCTestCase {

    func test_emptyScope_isEmpty() {
        XCTAssertTrue(WorkflowApplyScope().isEmpty)
    }

    func test_anyBoundSet_isNotEmpty() {
        XCTAssertFalse(WorkflowApplyScope(maxMessages: 10).isEmpty)
        XCTAssertFalse(WorkflowApplyScope(newerThanDays: 4).isEmpty)
        XCTAssertFalse(WorkflowApplyScope(messageIDs: ["m1"]).isEmpty)
    }

    func test_emptyMessageIDsArray_stillCountsAsEmpty() {
        XCTAssertTrue(WorkflowApplyScope(messageIDs: []).isEmpty,
                      "an explicitly-empty list names no bound")
    }

    // MARK: - conditionedCondition (newer_than_days → the `newer:Nd` sugar)

    func test_conditionedCondition_noScope_unchanged() {
        XCTAssertEqual(WorkflowApplyScope.conditionedCondition("is:unread", scope: nil), "is:unread")
    }

    func test_conditionedCondition_noDaysBound_unchanged() {
        let scope = WorkflowApplyScope(messageIDs: ["m1"])
        XCTAssertEqual(WorkflowApplyScope.conditionedCondition("is:unread", scope: scope), "is:unread")
    }

    func test_conditionedCondition_newerThanDays_foldsInTheSugar() {
        let scope = WorkflowApplyScope(newerThanDays: 4)
        XCTAssertEqual(WorkflowApplyScope.conditionedCondition("from:*@school.org", scope: scope),
                       "(from:*@school.org) newer:4d")
    }

    // MARK: - narrowed (message_ids → an ANDed id clause on the COMPILED selector)

    func test_narrowed_noScope_unchanged() {
        XCTAssertEqual(WorkflowApplyScope.narrowed("tag:unread", scope: nil), "tag:unread")
    }

    func test_narrowed_noIDsBound_unchanged() {
        let scope = WorkflowApplyScope(maxMessages: 5)
        XCTAssertEqual(WorkflowApplyScope.narrowed("tag:unread", scope: scope), "tag:unread")
    }

    func test_narrowed_messageIDs_andsAnIdClauseOntoTheSelector() {
        let scope = WorkflowApplyScope(messageIDs: ["a@x.com", "b@y.com"])
        XCTAssertEqual(WorkflowApplyScope.narrowed("tag:unread", scope: scope),
                       "(tag:unread) and (id:\"a@x.com\" or id:\"b@y.com\")",
                       "an explicit id list still has to pass the condition — narrows, never widens")
    }

    func test_maxMessages_isNeverPartOfTheSelector() {
        // maxMessages is a LIMIT ceiling, not a match filter — proven by the
        // fact neither selector-composing function's signature can even see
        // it change the string when it's the only bound set.
        let scope = WorkflowApplyScope(maxMessages: 10)
        XCTAssertEqual(WorkflowApplyScope.narrowed("tag:unread", scope: scope), "tag:unread")
        XCTAssertEqual(WorkflowApplyScope.conditionedCondition("tag:unread", scope: scope), "tag:unread")
    }
}

/// `MCPTools` scope parsing (the MCP-boundary validation: required-ness,
/// positivity, cap clamping) plus the pure decision/formatting seams
/// `apply_workflow`/`test_workflow` share.
@MainActor
final class MCPToolsWorkflowScopeTests: XCTestCase {

    // MARK: - parseWorkflowScope

    func test_missingScope_optionalCase_returnsNil() throws {
        XCTAssertNil(try MCPTools.parseWorkflowScope(nil, requireBound: false))
    }

    func test_missingScope_requiredCase_throws() {
        XCTAssertThrowsError(try MCPTools.parseWorkflowScope(nil, requireBound: true))
    }

    func test_emptyScopeObject_alwaysThrows_evenWhenNotRequired() {
        // A `{}` scope object names zero bounds either way — that's always
        // invalid, required or not (there is nothing to narrow by).
        XCTAssertThrowsError(try MCPTools.parseWorkflowScope([String: Any](), requireBound: false))
        XCTAssertThrowsError(try MCPTools.parseWorkflowScope([String: Any](), requireBound: true))
    }

    func test_maxMessages_clampsToTheApplyCap() throws {
        let scope = try MCPTools.parseWorkflowScope(["max_messages": 50_000], requireBound: true)
        XCTAssertEqual(scope?.maxMessages, AppState.workflowApplyCap,
                       "an agent naming an absurd max_messages gets the real ceiling back, not an error")
    }

    func test_maxMessages_belowCap_passesThrough() throws {
        let scope = try MCPTools.parseWorkflowScope(["max_messages": 23], requireBound: true)
        XCTAssertEqual(scope?.maxMessages, 23)
    }

    func test_maxMessages_zeroOrNegative_throws() {
        XCTAssertThrowsError(try MCPTools.parseWorkflowScope(["max_messages": 0], requireBound: true))
        XCTAssertThrowsError(try MCPTools.parseWorkflowScope(["max_messages": -5], requireBound: true))
    }

    func test_newerThanDays_positiveInt_parses() throws {
        let scope = try MCPTools.parseWorkflowScope(["newer_than_days": 4], requireBound: true)
        XCTAssertEqual(scope?.newerThanDays, 4)
    }

    func test_newerThanDays_zeroOrNegative_throws() {
        XCTAssertThrowsError(try MCPTools.parseWorkflowScope(["newer_than_days": 0], requireBound: true))
    }

    func test_messageIDs_parsesAndFiltersBlanks() throws {
        let scope = try MCPTools.parseWorkflowScope(["message_ids": ["m1", "", "m2"]], requireBound: true)
        XCTAssertEqual(scope?.messageIDs, ["m1", "m2"])
    }

    func test_messageIDs_allBlank_throws() {
        XCTAssertThrowsError(try MCPTools.parseWorkflowScope(["message_ids": [""]], requireBound: true))
    }

    func test_messageIDs_wrongType_throws() {
        XCTAssertThrowsError(try MCPTools.parseWorkflowScope(["message_ids": "not-an-array"], requireBound: true))
    }

    func test_multipleBounds_combineIntoOneScope() throws {
        let scope = try MCPTools.parseWorkflowScope(
            ["max_messages": 10, "newer_than_days": 4], requireBound: true)
        XCTAssertEqual(scope?.maxMessages, 10)
        XCTAssertEqual(scope?.newerThanDays, 4)
    }

    // MARK: - applyWorkflowRefusal (the enabled-only consent ruling)

    private func workflow(enabled: Bool) -> Workflow {
        Workflow(name: "w", enabled: enabled, condition: "is:unread", actions: [.archive])
    }

    func test_disabledWorkflow_isRefused() {
        let refusal = MCPTools.applyWorkflowRefusal(for: workflow(enabled: false))
        XCTAssertNotNil(refusal)
        XCTAssertEqual(refusal?["refused"] as? Bool, true)
        XCTAssertNotNil(refusal?["next_step"] as? String)
    }

    func test_enabledWorkflow_isNotRefused() {
        XCTAssertNil(MCPTools.applyWorkflowRefusal(for: workflow(enabled: true)))
    }

    // MARK: - effectiveApplyCap / capDisclosureNote

    func test_effectiveApplyCap_noScope_isTheStandingCap() {
        XCTAssertEqual(MCPTools.effectiveApplyCap(scope: nil), AppState.workflowApplyCap)
    }

    func test_effectiveApplyCap_narrowerMaxMessages_wins() {
        let scope = WorkflowApplyScope(maxMessages: 23)
        XCTAssertEqual(MCPTools.effectiveApplyCap(scope: scope), 23)
    }

    func test_capDisclosureNote_underCap_isNil() {
        XCTAssertNil(MCPTools.capDisclosureNote(matched: 23, cap: 2000),
                     "no truncation, no note — silence is fine when nothing was dropped")
    }

    func test_capDisclosureNote_overCap_disclosesBothNumbers() {
        let note = MCPTools.capDisclosureNote(matched: 3412, cap: 2000)
        XCTAssertNotNil(note)
        XCTAssertTrue(note!.contains("3412"), "the true matched count must be stated, never hidden")
        XCTAssertTrue(note!.contains("2000"), "and what actually ran")
    }

    func test_capDisclosureNote_exactlyAtCap_isNil() {
        XCTAssertNil(MCPTools.capDisclosureNote(matched: 2000, cap: 2000),
                     "matched == cap is not truncation")
    }
}

/// How an MCP scope composes with each TRIGGER's store slice — the algebra
/// `workflowScopedMatchSelector` chains for `test_workflow`/`apply_workflow`:
/// fold `newer_than_days` into the condition, apply the trigger scope, AND
/// the id list onto the WHOLE result. Order is the guarantee: a scope can
/// only ever narrow the slice a real firing would see, never widen it —
/// for every trigger, not just `messageReceived`.
@MainActor
final class WorkflowScopeTriggerCompositionTests: XCTestCase {

    private let sent = #"folder:"acct/Sent""#

    func test_idScope_narrowsEveryTriggerSlice_neverWidens() {
        let scope = WorkflowApplyScope(messageIDs: ["m1@x.com", "m2@y.com"])
        let idClause = #"(id:"m1@x.com" or id:"m2@y.com")"#
        // trigger → its scoped slice for condition "q" (pinned individually
        // in WorkflowTriggerScopeTests; composed with the id clause here).
        // Every automatic slice refuses drafts (ruled 2026-07-12) — an id
        // scope naming a draft still can't act on it.
        let cases: [(WorkflowTrigger, String)] = [
            (.messageReceived, "(q) and not (\(sent)) and not tag:draft"),
            (.messageSent,     "(q) and (\(sent)) and not tag:draft"),
            (.scheduled,       "(q) and not tag:draft"),
            (.reminderFired,   "(q) and not tag:draft"),
            (.unknown("moonPhase"), AppState.workflowMatchNothing),
        ]
        for (trigger, slice) in cases {
            let scoped = AppState.workflowScopedSelector(compiledCondition: "q",
                                                         trigger: trigger, sentClause: sent)
            XCTAssertEqual(WorkflowApplyScope.narrowed(scoped, scope: scope),
                           "(\(slice)) and \(idClause)",
                           "\(trigger.rawValue): ids AND onto the whole trigger slice — an id the condition or slice excludes still can't act")
        }
    }

    func test_idScope_cannotResurrect_aSentTriggerWithNoSentFolder() {
        // Before any sent folder has synced, messageSent matches NOTHING —
        // an explicit id list must not widen that back open (fail-closed
        // survives scoping).
        let scoped = AppState.workflowScopedSelector(compiledCondition: "q",
                                                     trigger: .messageSent, sentClause: "")
        XCTAssertEqual(WorkflowApplyScope.narrowed(scoped, scope: .init(messageIDs: ["m1"])),
                       "(\(AppState.workflowMatchNothing)) and (id:\"m1\")")
    }

    func test_newerThanDays_foldsIntoTheCondition_insideTheTriggerScope() {
        // conditionedCondition runs FIRST (it rides the translator like any
        // other condition term), so the day bound lands inside the trigger
        // scope's parens — the sent clause still applies to the whole thing.
        let conditioned = WorkflowApplyScope.conditionedCondition("q", scope: .init(newerThanDays: 7))
        XCTAssertEqual(AppState.workflowScopedSelector(compiledCondition: conditioned,
                                                       trigger: .messageSent, sentClause: sent),
                       "((q) newer:7d) and (\(sent)) and not tag:draft")
    }

    func test_applyRefusal_isTriggerIndependent() {
        // The enabled-only consent gate (WORKFLOWS.md §MCP) holds for every
        // trigger type — no wake source is a path around the enable alert.
        let triggers: [WorkflowTrigger] = [.messageReceived, .messageSent,
                                           .scheduled, .reminderFired, .unknown("moonPhase")]
        for trigger in triggers {
            let disabled = Workflow(name: "w", enabled: false, trigger: trigger,
                                    condition: "q", actions: [.archive])
            XCTAssertNotNil(MCPTools.applyWorkflowRefusal(for: disabled),
                            "\(trigger.rawValue): apply requires user-enable, full stop")
            let enabled = Workflow(name: "w", enabled: true, trigger: trigger,
                                   condition: "q", actions: [.archive])
            XCTAssertNil(MCPTools.applyWorkflowRefusal(for: enabled))
        }
    }

    func test_scopeCeilings_messageCapAndModelCap_areIndependentKnobs() {
        // A scope's max_messages narrows only the MESSAGE ceiling; the
        // model-call ceiling of any batch run stays the fixed per-run cap —
        // "an apply over 2,000 messages runs 20 model calls, the rest skip"
        // (design §5). No scope field can raise or lower it.
        XCTAssertEqual(MCPTools.effectiveApplyCap(scope: .init(maxMessages: 10)), 10)
        XCTAssertEqual(AppState.workflowApplyLLMCap, 20)
        XCTAssertLessThan(AppState.workflowApplyLLMCap, AppState.workflowApplyCap,
                          "the model cap binds long before the message cap by design")
    }
}
