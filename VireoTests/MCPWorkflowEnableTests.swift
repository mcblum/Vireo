import XCTest
@testable import Vireo

/// The MCP consent-gated enable/disable surface (WORKFLOWS.md §6): the
/// maintainer's ruling that a model may enable a workflow, but never
/// automatically — the MCP must tell the model to ask the user first
/// (`confirm: true` is the relayed yes), and any enable that would expand
/// egress consent (webhook host, model budget) stays Settings-only.
///
/// Isolated via `supportDirectoryOverride` (a bare AppState would load the
/// maintainer's REAL config and these tests would flip live automation on).
@MainActor
final class MCPWorkflowEnableTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("mcp-enable-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        BundledTools.supportDirectoryOverride = tempRoot
        // Existing-install shape (config.json present, empty) — keeps the
        // first-run seed out so the store starts with zero workflows.
        try Data(#"{"servers": [], "accounts": []}"#.utf8)
            .write(to: tempRoot.appendingPathComponent("config.json"))
    }

    override func tearDownWithError() throws {
        BundledTools.supportDirectoryOverride = nil
        try? FileManager.default.removeItem(at: tempRoot)
    }

    private func call(_ name: String, _ args: [String: Any], state: AppState) async throws -> String {
        try await MCPTools.call(name, arguments: args, state: state)
    }

    /// A clean MCP-authored workflow (no webhook, no llm — nothing to grant).
    private func cleanWorkflow(enabled: Bool = false) -> Workflow {
        Workflow(name: "School mail", enabled: enabled, source: .mcp,
                 pendingReview: !enabled, condition: "from:*@school.org",
                 actions: [.archive])
    }

    private func add(_ workflow: Workflow, to state: AppState) {
        state.workflows.append(workflow)
        state.saveConfig()
    }

    private func parse(_ jsonString: String) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(jsonString.utf8)) as? [String: Any])
    }

    // MARK: - enable_workflow: the confirm gate

    func test_enable_withoutConfirm_refusesAndStaysDisabled() async throws {
        let state = AppState()
        let workflow = cleanWorkflow()
        add(workflow, to: state)
        do {
            _ = try await call("enable_workflow", ["id": workflow.id.uuidString], state: state)
            XCTFail("enable without confirm must refuse")
        } catch {
            let message = String(describing: error)
            XCTAssertTrue(message.contains("confirm"),
                          "the refusal must teach the handshake: \(message)")
            XCTAssertTrue(message.contains("ask") || message.contains("yes"),
                          "the refusal must say to ask the user first: \(message)")
        }
        XCTAssertEqual(state.workflows.first?.enabled, false,
                       "a refused enable must not touch the workflow")
    }

    func test_enable_confirmFalse_refuses() async throws {
        let state = AppState()
        let workflow = cleanWorkflow()
        add(workflow, to: state)
        await XCTAssertThrowsErrorAsync(
            try await self.call("enable_workflow",
                                ["id": workflow.id.uuidString, "confirm": false], state: state))
        XCTAssertEqual(state.workflows.first?.enabled, false)
    }

    func test_enable_unknownID_refuses() async throws {
        let state = AppState()
        await XCTAssertThrowsErrorAsync(
            try await self.call("enable_workflow",
                                ["id": UUID().uuidString, "confirm": true], state: state))
    }

    // MARK: - enable_workflow: the clean path

    func test_enable_confirmed_cleanWorkflow_enablesAndClearsPendingReview() async throws {
        let state = AppState()
        let workflow = cleanWorkflow()
        add(workflow, to: state)
        let out = try await call("enable_workflow",
                                 ["id": workflow.id.uuidString, "confirm": true], state: state)
        let result = try parse(out)
        XCTAssertEqual(result["status"] as? String, "enabled")
        XCTAssertNotNil(result["summary"] as? String,
                        "the response carries the plain-English summary the model relayed")
        let stored = try XCTUnwrap(state.workflows.first)
        XCTAssertTrue(stored.enabled)
        XCTAssertFalse(stored.pendingReview, "enable clears the review badge, like Settings")
        let note = try XCTUnwrap(result["note"] as? String)
        XCTAssertTrue(note.contains("apply_workflow"),
                      "the note points at apply_workflow for retroactive runs: \(note)")
        XCTAssertTrue(note.contains("ask"), "…and says to ask the user first: \(note)")
    }

    func test_enable_alreadyEnabled_isAFriendlyNoOp() async throws {
        let state = AppState()
        let workflow = cleanWorkflow(enabled: true)
        add(workflow, to: state)
        let out = try await call("enable_workflow",
                                 ["id": workflow.id.uuidString, "confirm": true], state: state)
        let result = try parse(out)
        XCTAssertEqual(result["status"] as? String, "already enabled")
        XCTAssertEqual(state.workflows.first?.enabled, true)
    }

    // MARK: - enable_workflow: consent stays Settings-only

    func test_enable_unauthorizedWebhookHost_structuredRefusal() async throws {
        let state = AppState()
        let workflow = Workflow(
            name: "Pager", source: .mcp, pendingReview: true, condition: "is:flagged",
            actions: [.webhook(url: "https://hooks.example.com/page",
                               method: "POST", body: nil, headers: nil)])
        add(workflow, to: state)
        let out = try await call("enable_workflow",
                                 ["id": workflow.id.uuidString, "confirm": true], state: state)
        let result = try parse(out)
        XCTAssertEqual(result["refused"] as? Bool, true)
        XCTAssertEqual(result["webhook_consent_needed"] as? [String], ["hooks.example.com"],
                       "the refusal names the exact hosts needing the grant")
        let nextStep = try XCTUnwrap(result["next_step"] as? String)
        XCTAssertTrue(nextStep.contains("Settings"), "the grant lives in Settings: \(nextStep)")
        XCTAssertEqual(state.workflows.first?.enabled, false,
                       "a consent refusal must not enable anything")
    }

    func test_enable_llmActionWithoutBudget_structuredRefusal() async throws {
        let state = AppState()
        let workflow = Workflow(
            name: "Classifier", source: .mcp, pendingReview: true, condition: "is:unread",
            actions: [.llm(prompt: "classify {{subject}}", fields: [], output: "llm",
                           gate: nil, model: "", scope: .message)])
        add(workflow, to: state)
        let out = try await call("enable_workflow",
                                 ["id": workflow.id.uuidString, "confirm": true], state: state)
        let result = try parse(out)
        XCTAssertEqual(result["refused"] as? Bool, true)
        XCTAssertEqual(result["llm_consent_needed"] as? Bool, true)
        XCTAssertNil(result["webhook_consent_needed"], "no webhook in this workflow")
        XCTAssertEqual(state.workflows.first?.enabled, false)
    }

    func test_enable_hostAlreadyAuthorized_enables() async throws {
        let state = AppState()
        state.authorizedWebhookHosts = ["hooks.example.com"]
        let workflow = Workflow(
            name: "Pager", source: .mcp, pendingReview: true, condition: "is:flagged",
            actions: [.webhook(url: "https://hooks.example.com/page",
                               method: "POST", body: nil, headers: nil)])
        add(workflow, to: state)
        let out = try await call("enable_workflow",
                                 ["id": workflow.id.uuidString, "confirm": true], state: state)
        let result = try parse(out)
        XCTAssertEqual(result["status"] as? String, "enabled",
                       "an already-granted host is not a NEW grant — no refusal")
        XCTAssertEqual(state.workflows.first?.enabled, true)
    }

    func test_enable_emptyActions_plainError() async throws {
        let state = AppState()
        let workflow = Workflow(name: "Empty", source: .mcp, condition: "is:unread", actions: [])
        add(workflow, to: state)
        await XCTAssertThrowsErrorAsync(
            try await self.call("enable_workflow",
                                ["id": workflow.id.uuidString, "confirm": true], state: state))
        XCTAssertEqual(state.workflows.first?.enabled, false)
    }

    func test_enable_needsNewerVireo_plainError() async throws {
        let state = AppState()
        let workflow = Workflow(name: "Future", source: .mcp, condition: "is:unread",
                                actions: [.unknown(type: "teleport")])
        add(workflow, to: state)
        await XCTAssertThrowsErrorAsync(
            try await self.call("enable_workflow",
                                ["id": workflow.id.uuidString, "confirm": true], state: state))
        XCTAssertEqual(state.workflows.first?.enabled, false)
    }

    // MARK: - disable_workflow

    func test_disable_flipsOff() async throws {
        let state = AppState()
        let workflow = cleanWorkflow(enabled: true)
        add(workflow, to: state)
        let out = try await call("disable_workflow", ["id": workflow.id.uuidString], state: state)
        let result = try parse(out)
        XCTAssertEqual(result["status"] as? String, "disabled")
        XCTAssertEqual(state.workflows.first?.enabled, false)
    }

    func test_disable_alreadyDisabled_isAFriendlyNoOp() async throws {
        let state = AppState()
        let workflow = cleanWorkflow()
        add(workflow, to: state)
        let out = try await call("disable_workflow", ["id": workflow.id.uuidString], state: state)
        let result = try parse(out)
        XCTAssertEqual(result["status"] as? String, "already disabled")
        XCTAssertEqual(state.workflows.first?.enabled, false)
    }

    func test_disable_unknownID_refuses() async throws {
        let state = AppState()
        await XCTAssertThrowsErrorAsync(
            try await self.call("disable_workflow", ["id": UUID().uuidString], state: state))
    }

    // MARK: - apply_workflow: the new confirm gate

    func test_apply_withoutConfirm_refuses() async throws {
        let state = AppState()
        let workflow = cleanWorkflow(enabled: true)
        add(workflow, to: state)
        do {
            _ = try await call("apply_workflow",
                               ["id": workflow.id.uuidString,
                                "scope": ["max_messages": 10]], state: state)
            XCTFail("apply without confirm must refuse — scope alone is no longer the confirmation")
        } catch {
            let message = String(describing: error)
            XCTAssertTrue(message.contains("confirm"),
                          "the refusal must teach the handshake: \(message)")
        }
    }

    func test_apply_disabledWorkflow_structuredRefusal_beforeTheConfirmGate() async throws {
        // The enabled refusal stays FIRST (structured, relayable) — a missing
        // confirm on a disabled workflow must not degrade it to a thrown error.
        let state = AppState()
        let workflow = cleanWorkflow()
        add(workflow, to: state)
        let out = try await call("apply_workflow",
                                 ["id": workflow.id.uuidString,
                                  "scope": ["max_messages": 10]], state: state)
        let result = try parse(out)
        XCTAssertEqual(result["refused"] as? Bool, true)
        XCTAssertNotNil(result["next_step"] as? String)
    }
}
