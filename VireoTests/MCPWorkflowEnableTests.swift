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
                                actions: [.unknown(type: "teleport", raw: nil)])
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

    // MARK: - delete_workflow: the confirm gate (owner ruling 2026-08-02 —
    // the user may have edited an agent-created workflow since; agents ask
    // before destroying anything)

    func test_delete_withoutConfirm_refusesAndKeepsWorkflow() async throws {
        let state = AppState()
        let workflow = cleanWorkflow()
        add(workflow, to: state)
        do {
            _ = try await call("delete_workflow", ["id": workflow.id.uuidString], state: state)
            XCTFail("delete without confirm must refuse")
        } catch {
            XCTAssertTrue(String(describing: error).contains("confirm"),
                          "the refusal must teach the fix: \(error)")
        }
        XCTAssertEqual(state.workflows.count, 1, "a refused delete must not touch the workflow")
    }

    func test_delete_confirmed_deletes() async throws {
        let state = AppState()
        let workflow = cleanWorkflow()
        add(workflow, to: state)
        _ = try await call("delete_workflow",
                           ["id": workflow.id.uuidString, "confirm": true], state: state)
        XCTAssertTrue(state.workflows.isEmpty)
    }

    func test_delete_userWorkflow_refusesBeforeTheConfirmGate() async throws {
        // Provenance outranks confirm: a user-created workflow refuses even
        // WITH confirm — Settings is the only delete path for those.
        let state = AppState()
        var workflow = cleanWorkflow()
        workflow.source = .user
        add(workflow, to: state)
        await XCTAssertThrowsErrorAsync(
            try await self.call("delete_workflow",
                                ["id": workflow.id.uuidString, "confirm": true], state: state))
        XCTAssertEqual(state.workflows.count, 1)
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

/// The trash/spam guard IN the compiled selector (RULED 2026-08-01): what
/// `workflowMatchSelector` actually emits — the string upsert validation
/// compiles, test_workflow/apply_workflow evaluate, and every automatic
/// trigger fires on. Isolated AppState + a real (temp) maildir scan, so the
/// trash/junk-ROLE paths flow from the same FolderStore derivation production
/// uses.
@MainActor
final class MCPWorkflowTrashSpamSelectorTests: XCTestCase {
    private var tempRoot: URL!
    private let account = Account(displayName: "T", address: "t@x.example",
                                  username: "t@x.example", server: "srv",
                                  maildir: "acct", keychainService: "test.t@x.example")

    override func setUpWithError() throws {
        // Resolve the tmp root FIRST (the VaultKeeperTests lesson): the
        // enumerator returns /private/… resolved paths, and an unresolved
        // /var/folders/… maildirRootOverride silently scans to ZERO folders.
        let resolvedTmp: String = {
            guard let real = realpath(NSTemporaryDirectory(), nil) else { return NSTemporaryDirectory() }
            defer { free(real) }
            return String(cString: real)
        }()
        tempRoot = URL(fileURLWithPath: resolvedTmp, isDirectory: true)
            .appendingPathComponent("mcp-trashspam-tests-\(UUID().uuidString)")
        // A scannable maildir: folder = any dir with a `cur` child.
        for folder in ["INBOX", "Trash", "Spam"] {
            try FileManager.default.createDirectory(
                at: tempRoot.appendingPathComponent("mail/acct/\(folder)/cur"),
                withIntermediateDirectories: true)
        }
        MbsyncConfig.maildirRootOverride = tempRoot.appendingPathComponent("mail").path
        BundledTools.supportDirectoryOverride = tempRoot
        try Data(#"{"servers": [], "accounts": []}"#.utf8)
            .write(to: tempRoot.appendingPathComponent("config.json"))
    }

    override func tearDownWithError() throws {
        MbsyncConfig.maildirRootOverride = nil
        BundledTools.supportDirectoryOverride = nil
        try? FileManager.default.removeItem(at: tempRoot)
    }

    /// An isolated AppState whose FolderStore has REALLY scanned the temp
    /// maildir. The production cache warms fire-and-forget by design (never
    /// block on a folder scan) — `warmFolderCache` is the awaitable test seam
    /// that lets us resume only after the paths exist.
    private func stateWithScannedFolders() async throws -> AppState {
        let state = AppState()
        state.accounts.append(account)
        await state.folderStore.warmFolderCache(for: account)
        XCTAssertEqual(state.trashFolderPaths(), ["acct/Trash"])
        XCTAssertEqual(state.junkFolderPaths(), ["acct/Spam"])
        return state
    }

    func test_selector_withoutOptIn_excludesTrashAndSpamFolders() async throws {
        let state = try await stateWithScannedFolders()
        let wf = Workflow(name: "w", condition: "from:*chewy*", actions: [.archive])
        let selector = state.workflowMatchSelector(wf)
        XCTAssertTrue(selector.contains("not (folder:\"acct/Trash\" or folder:\"acct/Spam\")"),
                      "the resurrection guard must be in the compiled selector: \(selector)")
    }

    func test_selector_withInTrash_liftsTheGuardAndScopesToTrash() async throws {
        let state = try await stateWithScannedFolders()
        let wf = Workflow(name: "w", condition: "from:*chewy* in:trash", actions: [.archive])
        let selector = state.workflowMatchSelector(wf)
        XCTAssertFalse(selector.contains("not (folder:\"acct/Trash\""),
                       "in:trash is the explicit opt-in — no guard: \(selector)")
        XCTAssertTrue(selector.contains("(folder:\"acct/Trash\" or tag:deleted)"),
                      "the condition itself scopes to the trash folders: \(selector)")
    }

    func test_selector_withWithSpam_liftsTheGuardAndTheSpamStrip() async throws {
        let state = try await stateWithScannedFolders()
        let wf = Workflow(name: "w", condition: "from:boss@x.com with:spam", actions: [.flag])
        let selector = state.workflowMatchSelector(wf)
        XCTAssertFalse(selector.contains("not (folder:\"acct/Trash\""), "with:spam opts out of the guard")
        XCTAssertFalse(selector.contains(" and not tag:spam"),
                       "the reveal tautology must survive excluding()'s wrap: \(selector)")
    }

    func test_nestSavedWithWithSpam_storesTheRevealInItsCompiledQuery() async throws {
        // The maintainer's nest case: `from:boss@x.com with:spam` pinned to the
        // sidebar. Nests store the COMPILED string, and the unread counter /
        // message list wrap it with excluding() — the reveal must be IN the
        // stored query and must keep the wrap from re-stripping spam.
        let state = try await stateWithScannedFolders()
        _ = try await MCPTools.call("save_nest",
                                    arguments: ["name": "Boss", "query": "from:boss@x.com with:spam"],
                                    state: state)
        let nest = try XCTUnwrap(state.savedSearches.first(where: { $0.name == "Boss" }))
        XCTAssertTrue(nest.query.contains("(tag:spam or not tag:spam)"), nest.query)
        XCTAssertFalse(NotmuchClient.excluding(.freeText(nest.query)).contains(" and not tag:spam"),
                       "the counter's wrap must not hide the nest's own spam-filed mail")
    }
}
