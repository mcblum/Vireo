import XCTest
@testable import Vireo

/// The MCP template surface (list_templates / upsert_template / delete_template
/// + compose_draft's `template` param): an agent can stock the whole template
/// library over MCP, while the FILL flow stays human — no tool ever fills a
/// blank or sends.
///
/// Isolated via `supportDirectoryOverride` (a bare AppState would load the
/// maintainer's REAL config and these tests would edit live templates).
/// TemplateStore paths derive from the support directory, so body files land
/// in the temp dir automatically.
@MainActor
final class MCPTemplateToolsTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("mcp-template-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        BundledTools.supportDirectoryOverride = tempRoot
        // Existing-install shape (config.json present, empty) — the store
        // starts with zero templates.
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

    private func decode(_ raw: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
                      "tool output must be a JSON object: \(raw)")
    }

    private func bodyFileURL(_ id: UUID) -> URL {
        tempRoot.appendingPathComponent("Templates").appendingPathComponent("\(id.uuidString).body")
    }

    // MARK: list_templates

    func test_listTemplates_emptyLibrary() async throws {
        let state = AppState()
        let out = try decode(try await call("list_templates", [:], state: state))
        XCTAssertEqual(out["count"] as? Int, 0)
        XCTAssertEqual((out["templates"] as? [[String: Any]])?.count, 0)
        XCTAssertEqual(out["folders"] as? [String], [])
    }

    // MARK: upsert_template — create

    func test_upsertTemplate_createsAndRoundTripsBody() async throws {
        let state = AppState()
        let out = try decode(try await call("upsert_template",
                                            ["name": "Intro", "body": "Hello {{Name}},\nWelcome!",
                                             "subject": "Intro: {{Name}}", "trigger": "hi",
                                             "to": ["a@b.c", "Jane <j@b.c>"]],
                                            state: state))
        XCTAssertEqual(out["status"] as? String, "created")
        XCTAssertEqual(state.templates.count, 1)
        let tpl = try XCTUnwrap(state.templates.first)
        XCTAssertEqual(tpl.name, "Intro")
        XCTAssertEqual(tpl.subject, "Intro: {{Name}}")
        XCTAssertEqual(tpl.trigger, "hi")
        XCTAssertEqual(tpl.to, "a@b.c, Jane <j@b.c>", "arrays join to the model's comma form")
        // Body round-trips through the live cache…
        let back = try XCTUnwrap(state.templateBody(id: tpl.id))
        XCTAssertEqual(back.string, "Hello {{Name}},\nWelcome!")
        // …with the editor's body attributes (a bare NSAttributedString is
        // unreadable in dark mode — the SignatureTests fidelity idiom).
        XCTAssertEqual(back.attribute(.pmBlock, at: 0, effectiveRange: nil) as? String,
                       BlockStyle.body.rawValue)
        // …and the keyed-archive file is on disk NOW (not debounced away).
        XCTAssertTrue(FileManager.default.fileExists(atPath: bodyFileURL(tpl.id).path))
        let fromDisk = try XCTUnwrap(TemplateStore().loadBody(for: tpl.id))
        XCTAssertEqual(fromDisk.string, "Hello {{Name}},\nWelcome!")
        XCTAssertEqual(fromDisk.attribute(.pmBlock, at: 0, effectiveRange: nil) as? String,
                       BlockStyle.body.rawValue, "custom attributes must survive the archive")
    }

    func test_upsertTemplate_duplicateName_refusesWithoutReplace() async throws {
        let state = AppState()
        _ = try await call("upsert_template", ["name": "Intro", "body": "v1"], state: state)
        do {
            _ = try await call("upsert_template", ["name": "Intro", "body": "v2"], state: state)
            XCTFail("duplicate name without replace must refuse — never silently unique-ify")
        } catch {
            XCTAssertTrue(String(describing: error).contains("replace"),
                          "the refusal must teach the fix: \(error)")
        }
        XCTAssertEqual(state.templates.count, 1, "refusal must not create anything")
        XCTAssertEqual(state.templateBody(id: state.templates[0].id)?.string, "v1")
    }

    func test_upsertTemplate_createWithMissingBody_refuses() async throws {
        let state = AppState()
        await XCTAssertThrowsErrorAsync(
            try await self.call("upsert_template", ["name": "Bare"], state: state))
        XCTAssertTrue(state.templates.isEmpty)
    }

    // MARK: upsert_template — update

    func test_upsertTemplate_replace_updatesBodyAndMeta_preservesID() async throws {
        let state = AppState()
        _ = try await call("upsert_template",
                           ["name": "Intro", "body": "v1", "subject": "Old", "trigger": "hi"],
                           state: state)
        let id = state.templates[0].id
        let out = try decode(try await call("upsert_template",
                                            ["name": "Intro", "replace": true,
                                             "body": "v2 {{Topic}}", "subject": "New"],
                                            state: state))
        XCTAssertEqual(out["status"] as? String, "updated")
        XCTAssertEqual(state.templates.count, 1)
        let tpl = state.templates[0]
        XCTAssertEqual(tpl.id, id, "replace is in-place — identity must survive")
        XCTAssertEqual(tpl.subject, "New", "provided meta updates")
        XCTAssertEqual(tpl.trigger, "hi", "omitted meta preserves")
        XCTAssertEqual(state.templateBody(id: id)?.string, "v2 {{Topic}}")
        // The flush matters: the debounced editor save must be on disk when
        // the tool returns.
        let fromDisk = try XCTUnwrap(TemplateStore().loadBody(for: id))
        XCTAssertEqual(fromDisk.string, "v2 {{Topic}}")
        // The response echoes the NEW derivation — the agent's feedback loop.
        let fields = try XCTUnwrap(out["fields"] as? [[String: Any]])
        XCTAssertEqual(fields.map { $0["name"] as? String }, ["Topic"])
    }

    func test_upsertTemplate_updateByID_omittedBodyKeeps() async throws {
        let state = AppState()
        _ = try await call("upsert_template", ["name": "Intro", "body": "keep me"], state: state)
        let id = state.templates[0].id
        _ = try await call("upsert_template",
                           ["name": "Intro", "id": id.uuidString, "subject": "Just meta"],
                           state: state)
        XCTAssertEqual(state.templateBody(id: id)?.string, "keep me",
                       "body omitted on update = keep the current body")
        XCTAssertEqual(state.templates[0].subject, "Just meta")
    }

    func test_upsertTemplate_renameTo_renames_andPreservesID() async throws {
        let state = AppState()
        _ = try await call("upsert_template", ["name": "Intro", "body": "v1"], state: state)
        let id = state.templates[0].id
        let out = try decode(try await call("upsert_template",
                                            ["name": "Intro", "replace": true, "rename_to": "Welcome"],
                                            state: state))
        XCTAssertEqual(state.templates.map(\.name), ["Welcome"])
        XCTAssertEqual(state.templates[0].id, id, "rename never changes identity")
        XCTAssertEqual(out["name"] as? String, "Welcome", "the response echoes the final name")
    }

    func test_upsertTemplate_renameTo_refusesCollision() async throws {
        let state = AppState()
        _ = try await call("upsert_template", ["name": "Intro", "body": "a"], state: state)
        _ = try await call("upsert_template", ["name": "Welcome", "body": "b"], state: state)
        do {
            _ = try await call("upsert_template",
                               ["name": "Intro", "replace": true, "rename_to": "Welcome"],
                               state: state)
            XCTFail("rename_to onto an existing name must refuse LOUDLY — renameTemplate's silent no-op is not an MCP answer")
        } catch {
            XCTAssertTrue(String(describing: error).contains("Welcome"),
                          "the error must name the conflict: \(error)")
        }
        XCTAssertEqual(Set(state.templates.map(\.name)), ["Intro", "Welcome"],
                       "a refused rename must not touch either template")
    }

    func test_upsertTemplate_renameTo_withoutTarget_refuses() async throws {
        let state = AppState()
        await XCTAssertThrowsErrorAsync(
            try await self.call("upsert_template",
                                ["name": "New", "body": "b", "rename_to": "Newer"],
                                state: state))
        XCTAssertTrue(state.templates.isEmpty, "a refused call must not create anything")
    }

    func test_upsertTemplate_unknownID_errors() async throws {
        let state = AppState()
        await XCTAssertThrowsErrorAsync(
            try await self.call("upsert_template",
                                ["name": "X", "id": UUID().uuidString, "body": "b"],
                                state: state))
        await XCTAssertThrowsErrorAsync(
            try await self.call("upsert_template",
                                ["name": "X", "id": "not-a-uuid", "body": "b"],
                                state: state))
    }

    // MARK: folders

    func test_upsertTemplate_folder_createsAndMoves_reflectedInList() async throws {
        let state = AppState()
        _ = try await call("upsert_template",
                           ["name": "Pitch", "body": "b", "folder": "Sales"],
                           state: state)
        XCTAssertEqual(state.templates[0].folder, "Sales")
        XCTAssertEqual(state.templateFolders, ["Sales"], "a new folder is created on the way")
        let out = try decode(try await call("list_templates", [:], state: state))
        XCTAssertEqual(out["folders"] as? [String], ["Sales"])
        let row = try XCTUnwrap((out["templates"] as? [[String: Any]])?.first)
        XCTAssertEqual(row["folder"] as? String, "Sales")
        // Folder update: "" moves back to top level; the folder itself stays
        // (a folder is first-class once created).
        _ = try await call("upsert_template",
                           ["name": "Pitch", "replace": true, "folder": ""],
                           state: state)
        XCTAssertNil(state.templates[0].folder)
        XCTAssertEqual(state.templateFolders, ["Sales"])
    }

    // MARK: fields derivation (the agent's feedback loop)

    func test_fieldsDerivation_typedTokensAndEmbeddedBlanks() async throws {
        let state = AppState()
        _ = try await call("upsert_template",
                           ["name": "Other", "body": "Fine print {{Extra}}"], state: state)
        let out = try decode(try await call(
            "upsert_template",
            ["name": "Main",
             "body": "Hi {{Name}}, pick {{Pick:choice:A|B}} by {{When:date:short}}.\n{{embed:Other}}\nAlso {{to.first}} and {{date}} auto-resolve."],
            state: state))
        let fields = try XCTUnwrap(out["fields"] as? [[String: Any]])
        XCTAssertEqual(fields.map { $0["name"] as? String }, ["Name", "Pick", "When", "Extra"],
                       "embeds splice BEFORE derivation (their blanks join); auto names are never fields")
        XCTAssertEqual(fields[0]["kind"] as? String, "text")
        XCTAssertEqual(fields[1]["kind"] as? String, "choice")
        XCTAssertEqual(fields[1]["options"] as? [String], ["A", "B"])
        XCTAssertEqual(fields[2]["kind"] as? String, "date")
        XCTAssertEqual(fields[2]["date_format"] as? String, "short")
        // list_templates shows the EXPANDED body — the embed token is gone.
        let list = try decode(try await call("list_templates", [:], state: state))
        let main = try XCTUnwrap((list["templates"] as? [[String: Any]])?
            .first { $0["name"] as? String == "Main" })
        let body = try XCTUnwrap(main["body"] as? String)
        XCTAssertTrue(body.contains("Fine print {{Extra}}"), "the embed splices in: \(body)")
        XCTAssertFalse(body.contains("{{embed:"), "no literal embed token remains: \(body)")
    }

    // MARK: delete_template

    func test_deleteTemplate_withoutConfirm_refusesAndKeeps() async throws {
        let state = AppState()
        _ = try await call("upsert_template", ["name": "Intro", "body": "v1"], state: state)
        await XCTAssertThrowsErrorAsync(
            try await self.call("delete_template", ["name": "Intro", "confirm": false], state: state))
        await XCTAssertThrowsErrorAsync(
            try await self.call("delete_template", ["name": "Intro"], state: state))
        XCTAssertEqual(state.templates.count, 1, "a refused delete must not touch the template")
    }

    func test_deleteTemplate_confirmed_removesTemplateAndBodyFile_echoesBody() async throws {
        let state = AppState()
        _ = try await call("upsert_template",
                           ["name": "Intro", "body": "Hello {{Name}}", "folder": "Sales"],
                           state: state)
        let id = state.templates[0].id
        XCTAssertTrue(FileManager.default.fileExists(atPath: bodyFileURL(id).path))
        let out = try decode(try await call("delete_template",
                                            ["id": id.uuidString, "confirm": true], state: state))
        XCTAssertTrue(state.templates.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: bodyFileURL(id).path),
                       "the body file is why delete is genuinely destructive — it must go")
        XCTAssertEqual(out["deleted"] as? String, "Intro")
        XCTAssertEqual(out["body"] as? String, "Hello {{Name}}",
                       "the echoed body is the transcript's undo")
        XCTAssertEqual(out["folder"] as? String, "Sales")
    }

    func test_deleteTemplate_unknownNameOrID_errors() async throws {
        let state = AppState()
        await XCTAssertThrowsErrorAsync(
            try await self.call("delete_template", ["name": "Nope", "confirm": true], state: state))
        await XCTAssertThrowsErrorAsync(
            try await self.call("delete_template", ["id": UUID().uuidString, "confirm": true],
                                state: state))
        await XCTAssertThrowsErrorAsync(
            try await self.call("delete_template", ["confirm": true], state: state))
    }

    // MARK: compose_draft + template

    /// The tool's job ends at a correctly-staged draft: recipients/subject from
    /// the args, the newDraft() body construction, and `pendingTemplateID` set.
    /// The insertion itself needs a live editor — ComposeView's onAppear
    /// consumes the pending id through the SAME `insertTemplate` path the
    /// slash menu uses, which the shipped template-insertion tests already
    /// cover; instantiating ComposeView headlessly is neither possible nor
    /// the seam.
    func test_composeDraft_withTemplate_stagesPendingInsert() async throws {
        let state = AppState()
        state.accounts = [Account(displayName: "P", address: "me@example.com",
                                  username: "me@example.com", server: "S",
                                  maildir: "m", keychainService: "Vireo")]
        _ = try await call("upsert_template", ["name": "Intro", "body": "Hello {{Name}}"],
                           state: state)
        let tplID = state.templates[0].id
        let out = try decode(try await call("compose_draft",
                                            ["template": "Intro", "to": ["a@b.c"],
                                             "subject": "Hi"],
                                            state: state))
        XCTAssertEqual(out["ok"] as? Bool, true)
        let fields = try XCTUnwrap(out["fields"] as? [[String: Any]])
        XCTAssertEqual(fields.map { $0["name"] as? String }, ["Name"],
                       "the response tells the agent which blanks the USER will fill")
        let draft = try XCTUnwrap(state.composeDraft, "the draft must be presented")
        XCTAssertEqual(draft.pendingTemplateID, tplID)
        XCTAssertEqual(draft.to.map(\.address), ["a@b.c"])
        XCTAssertEqual(draft.subject, "Hi")
        XCTAssertNotNil(draft.prefillFurniturePlain, "newDraft()'s prefill baseline must be marked")
    }

    func test_composeDraft_templateByID_resolves() async throws {
        let state = AppState()
        state.accounts = [Account(displayName: "P", address: "me@example.com",
                                  username: "me@example.com", server: "S",
                                  maildir: "m", keychainService: "Vireo")]
        _ = try await call("upsert_template", ["name": "Intro", "body": "b"], state: state)
        let id = state.templates[0].id
        _ = try await call("compose_draft", ["template": id.uuidString], state: state)
        XCTAssertEqual(state.composeDraft?.pendingTemplateID, id)
        XCTAssertTrue(state.composeDraft?.to.isEmpty ?? false,
                      "no `to` with a template is legal — the template's prefill applies at insertion")
    }

    func test_composeDraft_templatePlusBody_refuses() async throws {
        let state = AppState()
        state.accounts = [Account(displayName: "P", address: "me@example.com",
                                  username: "me@example.com", server: "S",
                                  maildir: "m", keychainService: "Vireo")]
        _ = try await call("upsert_template", ["name": "Intro", "body": "b"], state: state)
        await XCTAssertThrowsErrorAsync(
            try await self.call("compose_draft",
                                ["template": "Intro", "body": "extra text"], state: state))
        XCTAssertNil(state.composeDraft, "a refused call must not open a draft")
    }

    func test_composeDraft_unknownTemplate_errors() async throws {
        let state = AppState()
        state.accounts = [Account(displayName: "P", address: "me@example.com",
                                  username: "me@example.com", server: "S",
                                  maildir: "m", keychainService: "Vireo")]
        await XCTAssertThrowsErrorAsync(
            try await self.call("compose_draft", ["template": "Nope"], state: state))
        XCTAssertNil(state.composeDraft)
    }

    func test_composeDraft_withoutTemplate_stillRequiresTo() async throws {
        let state = AppState()
        state.accounts = [Account(displayName: "P", address: "me@example.com",
                                  username: "me@example.com", server: "S",
                                  maildir: "m", keychainService: "Vireo")]
        await XCTAssertThrowsErrorAsync(
            try await self.call("compose_draft", ["subject": "Hi"], state: state))
    }
}
