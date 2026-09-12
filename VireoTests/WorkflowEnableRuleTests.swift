import XCTest
@testable import Vireo

/// `WorkflowEnableRule` — the ONE rulebook for what blocks a workflow's
/// enable, shared by Settings ▸ Workflows' toggle and MCP's
/// `enable_workflow`. Pure decisions, tested without an AppState harness
/// (the `applyWorkflowRefusal` / `carriedLLMBudget` habit).
final class WorkflowEnableRuleTests: XCTestCase {

    private let webhook = WorkflowAction.webhook(
        url: "https://hooks.example.com/x", method: "POST", body: nil, headers: nil)
    private let llm = WorkflowAction.llm(
        prompt: "classify {{subject}}", fields: [], output: "llm",
        gate: nil, model: "", scope: .message)

    private func workflow(actions: [WorkflowAction],
                          trigger: WorkflowTrigger = .messageReceived,
                          llmBudget: Int? = nil) -> Workflow {
        Workflow(name: "w", trigger: trigger, condition: "is:unread",
                 llmBudget: llmBudget, actions: actions)
    }

    // MARK: - hard blockers

    func test_emptyActions_blocks() {
        let b = WorkflowEnableRule.blockers(for: workflow(actions: []), authorizedHosts: [])
        XCTAssertTrue(b.emptyActions)
        XCTAssertFalse(b.isClear)
        XCTAssertFalse(b.needsConsent, "nothing-to-run is a hard blocker, not a consent ask")
    }

    func test_needsNewerVireo_blocks() {
        let unknownAction = workflow(actions: [.unknown(type: "teleport", raw: nil)])
        var b = WorkflowEnableRule.blockers(for: unknownAction, authorizedHosts: [])
        XCTAssertTrue(b.needsNewerVireo)
        XCTAssertFalse(b.isClear)

        let unknownTrigger = workflow(actions: [.archive], trigger: .unknown("moonPhase"))
        b = WorkflowEnableRule.blockers(for: unknownTrigger, authorizedHosts: [])
        XCTAssertTrue(b.needsNewerVireo, "an unknown trigger parks the workflow too")
        XCTAssertFalse(b.isClear)
    }

    // MARK: - webhook-host consent

    func test_unauthorizedWebhookHost_isAConsentBlocker() {
        let b = WorkflowEnableRule.blockers(for: workflow(actions: [webhook]),
                                            authorizedHosts: [])
        XCTAssertEqual(b.missingHosts, ["hooks.example.com"])
        XCTAssertTrue(b.needsConsent)
        XCTAssertFalse(b.isClear)
    }

    func test_authorizedWebhookHost_isClear() {
        let b = WorkflowEnableRule.blockers(for: workflow(actions: [webhook]),
                                            authorizedHosts: ["hooks.example.com"])
        XCTAssertTrue(b.missingHosts.isEmpty)
        XCTAssertFalse(b.needsConsent)
        XCTAssertTrue(b.isClear)
    }

    // MARK: - model-budget consent (budget presence IS consent)

    func test_llmActionWithoutBudget_isAConsentBlocker() {
        let b = WorkflowEnableRule.blockers(for: workflow(actions: [llm]),
                                            authorizedHosts: [])
        XCTAssertTrue(b.needsLLMBudget)
        XCTAssertTrue(b.needsConsent)
        XCTAssertFalse(b.isClear)
    }

    func test_llmActionWithBudget_isClear() {
        let b = WorkflowEnableRule.blockers(for: workflow(actions: [llm], llmBudget: 50),
                                            authorizedHosts: [])
        XCTAssertFalse(b.needsLLMBudget)
        XCTAssertTrue(b.isClear)
    }

    // MARK: - the clear case

    func test_plainActions_areClear() {
        let b = WorkflowEnableRule.blockers(for: workflow(actions: [.archive, .markRead]),
                                            authorizedHosts: [])
        XCTAssertTrue(b.isClear)
        XCTAssertFalse(b.needsConsent)
        XCTAssertTrue(b.missingHosts.isEmpty)
        XCTAssertFalse(b.needsLLMBudget)
        XCTAssertFalse(b.emptyActions)
        XCTAssertFalse(b.needsNewerVireo)
    }

    func test_blockersCompose_consentAndHardCanCoexist() {
        // A newer-Vireo workflow that ALSO names an unauthorized host: both
        // facts are reported — the caller decides which message to lead with.
        let w = workflow(actions: [webhook, .unknown(type: "teleport", raw: nil)])
        let b = WorkflowEnableRule.blockers(for: w, authorizedHosts: [])
        XCTAssertTrue(b.needsNewerVireo)
        XCTAssertEqual(b.missingHosts, ["hooks.example.com"])
        XCTAssertFalse(b.isClear)
    }
}
