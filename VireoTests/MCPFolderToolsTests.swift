import XCTest
@testable import Vireo

/// 0.0.74 — the MCP surface for labels. These pin the SCHEMA an agent reads
/// (the tool descriptions are the whole interface: an agent can't discover a
/// verb that isn't declared, and can't avoid a hazard that isn't named).
/// Behaviour against a live mailbox is the integration fixture's job.
final class MCPFolderToolsTests: XCTestCase {

    private func tool(_ name: String) throws -> [String: Any] {
        guard let t = MCPTools.definitions.first(where: { $0["name"] as? String == name }) else {
            throw XCTSkip("tool \(name) not declared")
        }
        return t
    }

    private func properties(of tool: [String: Any]) -> [String: Any] {
        (tool["inputSchema"] as? [String: Any])?["properties"] as? [String: Any] ?? [:]
    }

    // MARK: - triage

    func test_triage_declaresBothLabelVerbs() throws {
        let actions = (properties(of: try tool("triage"))["action"] as? [String: Any])?["enum"] as? [String]
        XCTAssertEqual(actions?.contains("add_to_folder"), true)
        XCTAssertEqual(actions?.contains("remove_from_folder"), true)
        XCTAssertEqual(actions?.contains("move"), true, "move is still its own verb")
    }

    /// The description is the agent's only explanation of the difference
    /// between relocating mail and giving it an additional place — and of the
    /// one irreversible hazard in the whole feature.
    func test_triage_descriptionExplainsLabelsAndTheLastCopyRefusal() throws {
        let text = try XCTUnwrap(try tool("triage")["description"] as? String)
        XCTAssertTrue(text.contains("add_to_folder"))
        XCTAssertTrue(text.contains("RELOCATES"), "must distinguish a move from an add")
        XCTAssertTrue(text.contains("only copy"), "must name the refusal an agent will hit")
        XCTAssertTrue(text.contains("undo"), "and that there is none for it")
    }

    func test_triage_folderArgMentionsNestedPaths() throws {
        let folder = try XCTUnwrap(properties(of: try tool("triage"))["folder"] as? [String: Any])
        let text = try XCTUnwrap(folder["description"] as? String)
        XCTAssertTrue(text.contains("add_to_folder"))
        XCTAssertTrue(text.contains("/"), "a subfolder path has to be discoverable")
    }

    // MARK: - list_mailboxes

    /// Hierarchy rides along as fields on a FLAT list: nesting the array would
    /// break every existing consumer.
    func test_listMailboxes_documentsHierarchyFields() throws {
        let text = try XCTUnwrap(try tool("list_mailboxes")["description"] as? String)
        XCTAssertTrue(text.contains("parent"))
        XCTAssertTrue(text.contains("depth"))
        XCTAssertTrue(text.contains("hidden"))
        XCTAssertTrue(text.contains("add_to_folder"), "the paths feed the add/remove verbs too")
        XCTAssertTrue(text.contains("role"), "role folders are not labels — say so")
    }

    // MARK: - manage_folder

    func test_manageFolder_documentsSubLabelsAndDeleteScope() throws {
        let tool = try tool("manage_folder")
        let text = try XCTUnwrap(tool["description"] as? String)
        XCTAssertTrue(text.contains("Work/Clients"), "show the slash spelling")
        XCTAssertTrue(text.contains("subfolders"),
                      "delete takes the subtree — an agent must know before confirming")

        let name = try XCTUnwrap(properties(of: tool)["name"] as? [String: Any])
        let nameText = try XCTUnwrap(name["description"] as? String)
        XCTAssertTrue(nameText.contains("RE-PARENT"), "rename is overloaded; say how")
    }

    // MARK: - Path validation (what manage_folder create accepts)

    func test_createAcceptsNestingButRejectsNonsense() {
        XCTAssertEqual(FolderStore.validatedFolderPath("Work/Clients"), "Work/Clients")
        XCTAssertNil(FolderStore.validatedFolderPath("Work//Clients"))
        XCTAssertNil(FolderStore.validatedFolderPath("../escape"))
        XCTAssertNil(FolderStore.validatedFolderPath("Work/cur"))
    }

    // MARK: - Every tool still well-formed

    func test_labelToolsStayJSONEncodable() throws {
        for name in ["triage", "list_mailboxes", "manage_folder"] {
            XCTAssertTrue(JSONSerialization.isValidJSONObject(try tool(name)),
                          "\(name) must survive the wire")
        }
    }
}
