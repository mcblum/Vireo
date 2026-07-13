import XCTest
@testable import Vireo

/// The 0.0.39 MCP surface completion, driven through the real pipeline: each
/// tool call goes through `MCPTools.call` against the harness's live AppState,
/// exactly as the MCP server dispatches it.
final class MCPSurfaceE2ETests: XCTestCase {

    private var harness: E2EHarness!

    override func setUpWithError() throws {
        try XCTSkipUnless(IMAPFixture.isEnabled, IMAPFixture.skipMessage)
    }

    @MainActor
    override func tearDown() async throws {
        await harness?.shutdown()
        harness = nil
    }

    @MainActor
    private func makeHarness() throws {
        harness = try E2EHarness(chatHandler: { _ in FakeOllama.verdict(spam: false) })
    }

    private func call(_ name: String, _ args: [String: Any] = [:]) async throws -> [String: Any] {
        let out = try await MCPTools.call(name, arguments: args, state: harness.state)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(out.utf8)) as? [String: Any])
    }

    // MARK: - raw_message

    @MainActor
    func test_rawMessage_returnsSource() async throws {
        try makeHarness()
        let mid = "\(IMAPFixture.uniqueID("e2e-raw"))@vireo.test"
        try harness.seed(messageID: mid, subject: "Raw source target")
        await harness.syncAndWait()

        let result = try await call("raw_message", ["message_id": mid])
        let source = try XCTUnwrap(result["source"] as? String)
        XCTAssertTrue(source.contains("Subject: Raw source target"))
        XCTAssertTrue(source.contains("Message-ID: <\(mid)>"))
        XCTAssertEqual(result["truncated"] as? Bool, false)
    }

    // MARK: - reminders

    @MainActor
    func test_reminder_setListCancel_roundTrip() async throws {
        try makeHarness()
        let mid = "\(IMAPFixture.uniqueID("e2e-remind"))@vireo.test"
        try harness.seed(messageID: mid, subject: "Remind me")
        await harness.syncAndWait()

        let set = try await call("set_reminder",
                                 ["message_id": mid, "kind": "reminder", "in_minutes": 90])
        XCTAssertEqual(set["ok"] as? Bool, true)

        let list = try await call("list_reminders")
        let rows = try XCTUnwrap(list["reminders"] as? [[String: Any]])
        let row = try XCTUnwrap(rows.first { $0["message_id"] as? String == mid })
        XCTAssertEqual(row["kind"] as? String, "reminder")
        XCTAssertEqual(row["subject"] as? String, "Remind me")

        let cancelled = try await call("cancel_reminder",
                                       ["reminder_id": row["reminder_id"] as? String ?? ""])
        XCTAssertEqual(cancelled["ok"] as? Bool, true)
        let after = try await call("list_reminders")
        XCTAssertEqual((after["reminders"] as? [[String: Any]])?.count, 0)
    }

    @MainActor
    func test_setReminder_rejectsPastTime() async throws {
        try makeHarness()
        await XCTAssertThrowsErrorAsync(
            try await MCPTools.call("set_reminder",
                                    arguments: ["message_id": "x@y", "kind": "snooze",
                                                "at": "2020-01-01T00:00:00Z"],
                                    state: harness.state))
    }

    // MARK: - drafts

    @MainActor
    func test_drafts_listOpenDiscard_withConfirmGate() async throws {
        try makeHarness()
        let draft = ComposeDraft()
        draft.subject = "Half-written thought"
        draft.to = [EmailAddress(name: nil, address: "friend@example.com")]
        harness.state.minimizedDrafts.append(draft)

        let list = try await call("list_drafts")
        let rows = try XCTUnwrap(list["drafts"] as? [[String: Any]])
        let row = try XCTUnwrap(rows.first { $0["subject"] as? String == "Half-written thought" })
        let id = try XCTUnwrap(row["draft_id"] as? String)

        // Open brings it into the composer.
        _ = try await call("open_draft", ["draft_id": id])
        XCTAssertEqual(harness.state.composeDraft?.id.uuidString, id)

        // Discard without confirm is refused; with confirm it's gone everywhere.
        await XCTAssertThrowsErrorAsync(
            try await MCPTools.call("discard_draft", arguments: ["draft_id": id, "confirm": false],
                                    state: harness.state))
        _ = try await call("discard_draft", ["draft_id": id, "confirm": true])
        XCTAssertNil(harness.state.composeDraft)
        let after = try await call("list_drafts")
        XCTAssertEqual((after["drafts"] as? [[String: Any]])?.count, 0)
    }

    // MARK: - folders

    @MainActor
    func test_manageFolder_createOnServer_destructiveNeedsConfirm() async throws {
        try makeHarness()
        await harness.syncAndWait()   // warm the folder cache
        let name = "E2EMCP\(IMAPFixture.uniqueID("f").suffix(6))"

        let created = try await call("manage_folder",
                                     ["action": "create", "account": "vireo@vireo.test", "name": name])
        XCTAssertEqual(created["ok"] as? Bool, true)
        try await harness.poll("folder visible on the server") {
            (try? IMAPFixture.imapctl("list"))?.contains(name) == true
        }

        // delete without confirm → structured refusal mentioning confirm.
        do {
            _ = try await MCPTools.call("manage_folder",
                                        arguments: ["action": "delete", "account": "vireo@vireo.test",
                                                    "folder": name],
                                        state: harness.state)
            XCTFail("delete without confirm must refuse")
        } catch {
            XCTAssertTrue("\(error)".contains("confirm"))
        }
    }

    // MARK: - run_workflow

    @MainActor
    func test_runWorkflow_refusesDisabled_runsEnabled() async throws {
        let tag = "e2e-mcp-run"
        let disabled = Workflow(name: "MCP disabled", enabled: false,
                                condition: "tag:inbox", actions: [.markRead])
        let enabled = Workflow(name: "MCP macro", enabled: true,
                               condition: "tag:inbox",
                               actions: [.tag(add: [tag], remove: [], freeform: false)])
        try makeHarness()
        harness.state.workflows = [disabled, enabled]

        let mid = "\(IMAPFixture.uniqueID("e2e-mcprun"))@vireo.test"
        try harness.seed(messageID: mid, subject: "Macro me")
        await harness.syncAndWait()

        // Disabled → structured refusal pointing at Settings (the consent gate).
        do {
            _ = try await MCPTools.call("run_workflow",
                                        arguments: ["id": disabled.id.uuidString, "message_ids": [mid]],
                                        state: harness.state)
            XCTFail("a disabled workflow must refuse")
        } catch {
            XCTAssertTrue("\(error)".contains("Settings"))
        }

        // Enabled → acts on the conversation; repeatable by design.
        let result = try await call("run_workflow",
                                    ["id": enabled.id.uuidString, "message_ids": [mid]])
        XCTAssertEqual(result["ok"] as? Bool, true)
        XCTAssertEqual(result["messages_acted_on"] as? Int, 1)
        try await harness.poll("the macro's tag") {
            await self.harness.count("id:\(mid) and tag:\(tag)") == 1
        }
    }
}

/// XCTAssertThrowsError has no async form; this is the standard shim.
func XCTAssertThrowsErrorAsync<T>(_ expression: @autoclosure () async throws -> T,
                                  file: StaticString = #filePath, line: UInt = #line) async {
    do {
        _ = try await expression()
        XCTFail("expected an error", file: file, line: line)
    } catch {}
}
