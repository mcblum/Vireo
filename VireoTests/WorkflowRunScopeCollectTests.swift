import XCTest
@testable import Vireo

/// The run-scoped llm action's COLLECT side (WORKFLOWS.md §4.1, design §6):
/// per-message execution never calls the model — it banks the rendered
/// prompt block on the run's budget, and the flush makes ONE call per
/// collected action at end of run. The banking rules are pure
/// (`AppState.WorkflowRunBudget.collectRunScope`), so the digest contract is
/// tested here without the engine or a model server; the flush's guard chain
/// and receipts are engine I/O (WorkflowEngineLLM.swift) and stay covered by
/// the receipts themselves.
@MainActor
final class WorkflowRunScopeCollectTests: XCTestCase {

    private typealias Budget = AppState.WorkflowRunBudget

    private let fields = [WorkflowLLMField(name: "headline", instruction: "one line")]

    private func workflow(name: String = "digest", budget: Int? = 50) -> Workflow {
        Workflow(name: name, condition: "is:unread", llmBudget: budget, actions: [
            .llm(prompt: "{{subject}}", fields: fields, output: "digest",
                 gate: nil, model: "", scope: .run),
            .notify(priority: .standard, body: "{{digest.headline}}", sound: true),
        ])
    }

    private func freshBudget() -> Budget {
        Budget(webhooks: AppState.workflowApplyWebhookCap, llm: AppState.workflowApplyLLMCap)
    }

    func test_budgetInit_recordsTheCaps_flagsStartClear() {
        let budget = freshBudget()
        XCTAssertEqual(budget.webhooksRemaining, AppState.workflowApplyWebhookCap)
        XCTAssertEqual(budget.llmRemaining, AppState.workflowApplyLLMCap)
        XCTAssertEqual(budget.llmCap, AppState.workflowApplyLLMCap,
                       "the cap is remembered separately so receipts can name it after llmRemaining hits 0")
        XCTAssertFalse(budget.llmCapHit)
        XCTAssertFalse(budget.webhookCapHit)
    }

    func test_singleMatch_theRunIsTheMessage() {
        // One matched message → one banked block, total 1: the flush's ONE
        // call sees exactly that message (a single-match run IS the message).
        let budget = freshBudget()
        let wf = workflow()
        budget.collectRunScope(workflow: wf, actionIndex: 0, fields: fields,
                               output: "digest", model: "", block: "Storm warning")

        XCTAssertEqual(budget.runScopeOrder.count, 1)
        let entry = budget.runScope[budget.runScopeOrder[0]]
        XCTAssertEqual(entry?.blocks, ["Storm warning"])
        XCTAssertEqual(entry?.total, 1)
        XCTAssertEqual(entry?.workflowID, wf.id)
        XCTAssertEqual(entry?.workflowName, "digest")
        XCTAssertEqual(entry?.llmBudget, 50,
                       "budget snapshots at collect time — a config edit mid-run can't race the flush")
        XCTAssertEqual(entry?.output, "digest")
        XCTAssertEqual(entry?.fields, fields)
    }

    func test_collectingNever_spendsTheRunCap() {
        // Banking a block is free — the ONE model call spends at flush, so a
        // 25-message run with a run-scoped action still costs 1, not 25.
        let budget = freshBudget()
        let wf = workflow()
        for i in 1...5 {
            budget.collectRunScope(workflow: wf, actionIndex: 0, fields: fields,
                                   output: "digest", model: "", block: "m\(i)")
        }
        XCTAssertEqual(budget.llmRemaining, AppState.workflowApplyLLMCap,
                       "collect is not a call — nothing spent until the flush")
    }

    func test_sameAction_accumulatesBlocksInMessageOrder() {
        let budget = freshBudget()
        let wf = workflow()
        for subject in ["first", "second", "third"] {
            budget.collectRunScope(workflow: wf, actionIndex: 0, fields: fields,
                                   output: "digest", model: "", block: subject)
        }
        XCTAssertEqual(budget.runScopeOrder.count, 1, "one action → one entry, however many messages")
        let entry = budget.runScope[budget.runScopeOrder[0]]
        XCTAssertEqual(entry?.blocks, ["first", "second", "third"])
        XCTAssertEqual(entry?.total, 3)
    }

    func test_blocksCapAtRunBlockLimit_totalKeepsCounting_promptDisclosesOverflow() {
        let budget = freshBudget()
        let wf = workflow()
        for i in 1...(WorkflowLLM.runBlockLimit + 3) {
            budget.collectRunScope(workflow: wf, actionIndex: 0, fields: fields,
                                   output: "digest", model: "", block: "m\(i)")
        }
        let entry = budget.runScope[budget.runScopeOrder[0]]!
        XCTAssertEqual(entry.blocks.count, WorkflowLLM.runBlockLimit,
                       "the digest prompt carries at most \(WorkflowLLM.runBlockLimit) blocks")
        XCTAssertEqual(entry.total, WorkflowLLM.runBlockLimit + 3,
                       "…but the run still counts every match, so the prompt can disclose the overflow")
        let prompt = WorkflowLLM.runPrompt(blocks: entry.blocks, totalMatches: entry.total)
        XCTAssertTrue(prompt.hasSuffix("… and 3 more messages not shown."),
                      "the model is told what it can't see — got: …\(prompt.suffix(40))")
    }

    func test_blockContent_truncatesAtRunBlockCap() {
        let budget = freshBudget()
        let wf = workflow()
        budget.collectRunScope(workflow: wf, actionIndex: 0, fields: fields,
                               output: "digest", model: "",
                               block: String(repeating: "x", count: WorkflowLLM.runBlockCap + 500))
        let entry = budget.runScope[budget.runScopeOrder[0]]
        XCTAssertEqual(entry?.blocks[0].count, WorkflowLLM.runBlockCap,
                       "a run-scoped block is capped at collect time — 25 × 200KB newsletters is not a prompt")
    }

    func test_distinctActions_keepSeparateEntries_inFirstSeenOrder() {
        // Two run-scoped llm actions (even in the same workflow) never share a
        // digest — keyed by workflow × actionIndex, ordered by first collect.
        let budget = freshBudget()
        let wf = workflow()
        budget.collectRunScope(workflow: wf, actionIndex: 2, fields: [],
                               output: "second", model: "", block: "b")
        budget.collectRunScope(workflow: wf, actionIndex: 0, fields: fields,
                               output: "digest", model: "qwen2.5:7b", block: "a")
        budget.collectRunScope(workflow: wf, actionIndex: 2, fields: [],
                               output: "second", model: "", block: "b2")

        XCTAssertEqual(budget.runScopeOrder.count, 2)
        let first = budget.runScope[budget.runScopeOrder[0]]
        let second = budget.runScope[budget.runScopeOrder[1]]
        XCTAssertEqual(first?.output, "second", "order is first-collected, not action-array")
        XCTAssertEqual(first?.blocks, ["b", "b2"])
        XCTAssertEqual(second?.output, "digest")
        XCTAssertEqual(second?.model, "qwen2.5:7b",
                       "the model override is snapshotted with the rest of the action config")
    }

    func test_unapprovedWorkflow_stillCollects_theFlushGuardDecides() {
        // Collection is deliberately guard-free: the §5 consent chain runs
        // ONCE at flush (llmBudget nil ⇒ the flush skips with a receipt), so
        // the nil budget must survive the snapshot rather than dropping the
        // entry silently here.
        let budget = freshBudget()
        budget.collectRunScope(workflow: workflow(budget: nil), actionIndex: 0,
                               fields: fields, output: "digest", model: "", block: "m")
        XCTAssertEqual(budget.runScope[budget.runScopeOrder[0]]?.llmBudget, nil,
                       "nil budget rides to the flush, where it fails closed with its own receipt")
    }
}
