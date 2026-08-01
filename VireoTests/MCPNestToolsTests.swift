import XCTest
@testable import Vireo

/// The MCP nest surface: save_nest's create / refuse-duplicate / replace-in-place
/// behaviors and delete_nest's confirm gate. Born from a real agent session that
/// could CREATE nests over MCP but had no way to update or remove one — the
/// "update the Medium/Chewy nests to folder filters" flow dead-ended on
/// save_nest's duplicate refusal.
///
/// Isolated via `supportDirectoryOverride` (a bare AppState would load the
/// maintainer's REAL config and these tests would edit live sidebar nests).
@MainActor
final class MCPNestToolsTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("mcp-nest-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        BundledTools.supportDirectoryOverride = tempRoot
        // Existing-install shape (config.json present, empty) — keeps the
        // first-run seed out so the store starts with zero nests.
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

    // MARK: save_nest — create

    func test_saveNest_createsAndPersistsFriendlyText() async throws {
        let state = AppState()
        _ = try await call("save_nest", ["name": "Chewy", "query": "from:*chewy*"], state: state)
        XCTAssertEqual(state.savedSearches.count, 1)
        let nest = try XCTUnwrap(state.savedSearches.first)
        XCTAssertEqual(nest.name, "Chewy")
        XCTAssertEqual(nest.text, "from:*chewy*", "friendly text is the editable definition")
        XCTAssertFalse(nest.query.isEmpty, "compiled notmuch snapshot must be stored")
    }

    func test_saveNest_duplicateWithoutReplace_refusesAndPointsAtReplace() async throws {
        let state = AppState()
        _ = try await call("save_nest", ["name": "Chewy", "query": "from:*chewy*"], state: state)
        do {
            _ = try await call("save_nest", ["name": "Chewy", "query": "folder:*Chewy"], state: state)
            XCTFail("duplicate name without replace must refuse")
        } catch {
            let message = String(describing: error)
            XCTAssertTrue(message.contains("replace"), "the refusal must teach the fix: \(message)")
        }
        XCTAssertEqual(state.savedSearches.first?.text, "from:*chewy*", "refusal must not touch the nest")
    }

    // MARK: save_nest — replace

    func test_saveNest_replace_updatesDefinitionInPlace_keepsPresentation() async throws {
        let state = AppState()
        // A user-shaped nest: styled, inbox-only, structured chips, not last in the list.
        state.savedSearches = [
            SavedSearch(name: "Chewy", query: "from:/.*chewy.*/",
                        chips: [], text: "from:*chewy*",
                        icon: "pawprint", color: "orange", inboxOnly: true, notify: true),
            SavedSearch(name: "Other", query: "tag:flagged"),
        ]
        state.savedSearches[0].chips = [SearchChip(field: "from", value: "*chewy*")]
        state.savedSearches[0].groupOps = ["from": "or"]

        let out = try await call("save_nest",
                                 ["name": "Chewy", "query": "folder:*Chewy", "replace": true],
                                 state: state)

        XCTAssertEqual(state.savedSearches.map(\.name), ["Chewy", "Other"],
                       "replace must keep the sidebar position, not remove+append")
        let nest = state.savedSearches[0]
        XCTAssertEqual(nest.text, "folder:*Chewy")
        XCTAssertTrue(nest.query.localizedCaseInsensitiveContains("folder"), "compiled query must be rebuilt")
        XCTAssertTrue(nest.chips.isEmpty, "stale chips described the OLD query — they must clear")
        XCTAssertTrue(nest.groupOps.isEmpty)
        XCTAssertEqual(nest.icon, "pawprint", "presentation survives a definition change")
        XCTAssertEqual(nest.color, "orange")
        XCTAssertTrue(nest.inboxOnly)
        XCTAssertTrue(nest.notify)
        XCTAssertTrue(out.contains("from:*chewy*"), "the response must echo the old definition: \(out)")
    }

    func test_saveNest_replaceOnMissingName_justCreates() async throws {
        let state = AppState()
        _ = try await call("save_nest",
                           ["name": "Medium", "query": "folder:*Medium", "replace": true],
                           state: state)
        XCTAssertEqual(state.savedSearches.map(\.name), ["Medium"],
                       "replace on a missing name is an upsert, not an error")
    }

    // MARK: delete_nest

    func test_deleteNest_withoutConfirm_refusesAndKeepsNest() async throws {
        let state = AppState()
        state.savedSearches = [SavedSearch(name: "Medium", query: "from:/.*@medium\\.com/")]
        await XCTAssertThrowsErrorAsync(
            try await self.call("delete_nest", ["name": "Medium", "confirm": false], state: state))
        await XCTAssertThrowsErrorAsync(
            try await self.call("delete_nest", ["name": "Medium"], state: state))
        XCTAssertEqual(state.savedSearches.count, 1, "a refused delete must not touch the nest")
    }

    func test_deleteNest_confirmed_removesAndEchoesDefinition() async throws {
        let state = AppState()
        state.savedSearches = [SavedSearch(name: "Medium", query: "from:/.*@medium\\.com/",
                                           text: "from:*medium.com")]
        let out = try await call("delete_nest", ["name": "Medium", "confirm": true], state: state)
        XCTAssertTrue(state.savedSearches.isEmpty)
        XCTAssertTrue(out.contains("from:*medium.com"),
                      "the echoed definition is the transcript's undo: \(out)")
    }

    func test_deleteNest_selectedInSidebar_selectionFallsBackToInbox() async throws {
        let state = AppState()
        state.savedSearches = [SavedSearch(name: "Medium", query: "tag:flagged")]
        state.sidebarSelection = "saved:Medium"
        _ = try await call("delete_nest", ["name": "Medium", "confirm": true], state: state)
        XCTAssertEqual(state.sidebarSelection, "inbox",
                       "delete must ride the sidebar's own path, selection cleanup included")
    }

    func test_deleteNest_unknownName_refuses() async throws {
        let state = AppState()
        await XCTAssertThrowsErrorAsync(
            try await self.call("delete_nest", ["name": "Nope", "confirm": true], state: state))
    }
}
