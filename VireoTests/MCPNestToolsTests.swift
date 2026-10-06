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
    private var storedSelection: String?

    override func setUpWithError() throws {
        // Selection tests write through sidebarSelection's didSet, which
        // persists to the REAL UserDefaults — save/restore around each test.
        storedSelection = AppDefaults.store.string(forKey: "sidebarSelection")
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
        if let storedSelection {
            AppDefaults.store.set(storedSelection, forKey: "sidebarSelection")
        } else {
            AppDefaults.store.removeObject(forKey: "sidebarSelection")
        }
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

    func test_saveNest_replace_preservesUUID() async throws {
        let state = AppState()
        state.savedSearches = [SavedSearch(name: "Chewy", query: "from:/.*chewy.*/")]
        let uuid = state.savedSearches[0].uuid
        _ = try await call("save_nest",
                           ["name": "Chewy", "query": "folder:*Chewy", "replace": true],
                           state: state)
        XCTAssertEqual(state.savedSearches[0].uuid, uuid,
                       "replace is in-place — identity (and the sidebar id) must survive")
    }

    // MARK: save_nest — rename_to

    func test_saveNest_renameTo_renamesAndPreservesUUID() async throws {
        let state = AppState()
        state.savedSearches = [SavedSearch(name: "Chewy", query: "from:/.*chewy.*/")]
        let uuid = state.savedSearches[0].uuid
        let out = try await call("save_nest",
                                 ["name": "Chewy", "query": "from:*chewy*", "replace": true,
                                  "rename_to": "Pets"],
                                 state: state)
        XCTAssertEqual(state.savedSearches.map(\.name), ["Pets"])
        XCTAssertEqual(state.savedSearches[0].uuid, uuid, "rename never changes identity")
        XCTAssertTrue(out.contains("Chewy") && out.contains("Pets"),
                      "the response must echo old and new names: \(out)")
    }

    func test_saveNest_renameTo_refusesCollision() async throws {
        let state = AppState()
        state.savedSearches = [SavedSearch(name: "Chewy", query: "tag:flagged"),
                               SavedSearch(name: "Pets", query: "tag:unread")]
        do {
            _ = try await call("save_nest",
                               ["name": "Chewy", "query": "from:*chewy*", "replace": true,
                                "rename_to": "Pets"],
                               state: state)
            XCTFail("rename_to onto an existing name must refuse")
        } catch {
            XCTAssertTrue(String(describing: error).contains("Pets"),
                          "the error must name the conflict: \(error)")
        }
        XCTAssertEqual(state.savedSearches.map(\.name), ["Chewy", "Pets"],
                       "a refused rename must not touch either nest")
    }

    func test_saveNest_renameTo_withoutReplace_refuses() async throws {
        let state = AppState()
        await XCTAssertThrowsErrorAsync(
            try await self.call("save_nest",
                                ["name": "New", "query": "tag:flagged", "rename_to": "Newer"],
                                state: state))
        XCTAssertTrue(state.savedSearches.isEmpty, "a refused call must not create anything")
    }

    func test_saveNest_renameTo_keepsSidebarSelectionOnTheNest() async throws {
        let state = AppState()
        state.savedSearches = [SavedSearch(name: "Chewy", query: "tag:flagged")]
        let route = state.savedSearches[0].route
        state.sidebarSelection = route
        _ = try await call("save_nest",
                           ["name": "Chewy", "query": "from:*chewy*", "replace": true,
                            "rename_to": "Pets"],
                           state: state)
        XCTAssertEqual(state.sidebarSelection, route,
                       "the uuid id is rename-stable — selection must not move")
        XCTAssertEqual(state.savedSearches.first(where: { $0.route == state.sidebarSelection })?.name,
                       "Pets", "and it still resolves to the renamed nest")
    }

    // MARK: save_nest — presentation params

    func test_saveNest_create_setsIconColorAndToggles() async throws {
        let state = AppState()
        _ = try await call("save_nest",
                           ["name": "School", "query": "from:*@school.org",
                            "icon": "graduationcap", "color": "teal",
                            "inbox_only": true, "notify": true],
                           state: state)
        let nest = try XCTUnwrap(state.savedSearches.first)
        XCTAssertEqual(nest.icon, "graduationcap")
        XCTAssertEqual(nest.color, "teal")
        XCTAssertTrue(nest.inboxOnly)
        XCTAssertTrue(nest.notify)
    }

    func test_saveNest_invalidIcon_refusesLoudly() async throws {
        let state = AppState()
        do {
            _ = try await call("save_nest",
                               ["name": "N", "query": "tag:flagged", "icon": "not.a.symbol"],
                               state: state)
            XCTFail("an unknown symbol must refuse, not degrade")
        } catch {
            XCTAssertTrue(String(describing: error).contains("not a recognized symbol"),
                          "the refusal must say what's wrong: \(error)")
        }
        XCTAssertTrue(state.savedSearches.isEmpty)
    }

    func test_saveNest_invalidColor_refusesAndListsValidKeys() async throws {
        let state = AppState()
        do {
            _ = try await call("save_nest",
                               ["name": "N", "query": "tag:flagged", "color": "chartreuse"],
                               state: state)
            XCTFail("an unknown palette key must refuse — the UI's silent grey degrade is not an MCP answer")
        } catch {
            let message = String(describing: error)
            XCTAssertTrue(message.contains("teal") && message.contains("violet"),
                          "the error must list the valid keys: \(message)")
        }
        XCTAssertTrue(state.savedSearches.isEmpty)
    }

    func test_saveNest_emptyIconAndColor_clearToDefaults() async throws {
        let state = AppState()
        state.savedSearches = [SavedSearch(name: "N", query: "tag:flagged",
                                           icon: "pawprint", color: "orange")]
        _ = try await call("save_nest",
                           ["name": "N", "query": "tag:flagged", "replace": true,
                            "icon": "", "color": ""],
                           state: state)
        XCTAssertNil(state.savedSearches[0].icon, "\"\" clears to the default bird")
        XCTAssertNil(state.savedSearches[0].color, "\"\" clears to the default grey")
    }

    func test_saveNest_replace_omittedParamsPreserve_providedOnesUpdate() async throws {
        let state = AppState()
        state.savedSearches = [SavedSearch(name: "N", query: "tag:flagged",
                                           icon: "pawprint", color: "orange",
                                           inboxOnly: true, notify: true)]
        _ = try await call("save_nest",
                           ["name": "N", "query": "tag:unread", "replace": true,
                            "color": "blue", "notify": false],
                           state: state)
        let nest = state.savedSearches[0]
        XCTAssertEqual(nest.icon, "pawprint", "omitted icon preserves")
        XCTAssertEqual(nest.color, "blue", "provided color updates")
        XCTAssertTrue(nest.inboxOnly, "omitted inbox_only preserves")
        XCTAssertFalse(nest.notify, "provided notify updates")
    }

    // MARK: save_nest — group (visual sidebar grouping)

    func test_saveNest_withGroup_createsGroupAndMembership() async throws {
        let state = AppState()
        _ = try await call("save_nest",
                           ["name": "Standup", "query": "tag:flagged", "group": "Work"],
                           state: state)
        XCTAssertEqual(state.nestGroups.map(\.name), ["Work"],
                       "a new group name creates the group")
        XCTAssertEqual(state.savedSearches.first?.group, "Work")
        XCTAssertEqual(state.savedSearches.first?.text, "tag:flagged",
                       "grouping is visual only — the definition is untouched")
    }

    func test_saveNest_replace_omittedGroupPreserves_emptyStringClears() async throws {
        let state = AppState()
        state.savedSearches = [SavedSearch(name: "N", query: "tag:flagged", group: "Work")]
        state.nestGroups = [NestGroup(name: "Work")]
        _ = try await call("save_nest",
                           ["name": "N", "query": "tag:unread", "replace": true],
                           state: state)
        XCTAssertEqual(state.savedSearches[0].group, "Work",
                       "omitted group preserves — the established param contract")
        _ = try await call("save_nest",
                           ["name": "N", "query": "tag:unread", "replace": true, "group": ""],
                           state: state)
        XCTAssertNil(state.savedSearches.first(where: { $0.name == "N" })?.group,
                     "\"\" moves the nest back to the top level")
        XCTAssertEqual(state.nestGroups.map(\.name), ["Work"],
                       "the now-empty group still exists (first-class empty groups)")
    }

    func test_saveNest_groupIconAndColor_applyToTheGroup() async throws {
        let state = AppState()
        _ = try await call("save_nest",
                           ["name": "Standup", "query": "tag:flagged", "group": "Work",
                            "group_icon": "briefcase", "group_color": "teal"],
                           state: state)
        XCTAssertEqual(state.nestGroups.first?.icon, "briefcase")
        XCTAssertEqual(state.nestGroups.first?.color, "teal")
    }

    func test_saveNest_invalidGroupIconOrColor_refusesBeforeMutating() async throws {
        let state = AppState()
        await XCTAssertThrowsErrorAsync(
            try await self.call("save_nest",
                                ["name": "N", "query": "tag:flagged", "group": "Work",
                                 "group_icon": "not.a.symbol"],
                                state: state))
        await XCTAssertThrowsErrorAsync(
            try await self.call("save_nest",
                                ["name": "N", "query": "tag:flagged", "group": "Work",
                                 "group_color": "chartreuse"],
                                state: state))
        XCTAssertTrue(state.savedSearches.isEmpty, "a refusal must not half-apply")
        XCTAssertTrue(state.nestGroups.isEmpty)
    }

    func test_saveNest_groupStyleWithoutAnyGroup_refuses() async throws {
        let state = AppState()
        await XCTAssertThrowsErrorAsync(
            try await self.call("save_nest",
                                ["name": "N", "query": "tag:flagged", "group_icon": "briefcase"],
                                state: state))
        XCTAssertTrue(state.savedSearches.isEmpty)
    }

    func test_saveNest_replace_groupStyleLandsOnCurrentGroup() async throws {
        let state = AppState()
        state.savedSearches = [SavedSearch(name: "N", query: "tag:flagged", group: "Work")]
        state.nestGroups = [NestGroup(name: "Work")]
        _ = try await call("save_nest",
                           ["name": "N", "query": "tag:flagged", "replace": true,
                            "group_color": "orange"],
                           state: state)
        XCTAssertEqual(state.nestGroups.first?.color, "orange",
                       "on replace, style without `group` targets the nest's current group")
    }

    func test_listMailboxes_reflectsGroupsAndMembership() async throws {
        let state = AppState()
        state.savedSearches = [SavedSearch(name: "Standup", query: "tag:flagged", group: "Work"),
                               SavedSearch(name: "Chewy", query: "from:chewy")]
        state.nestGroups = [NestGroup(name: "Work", icon: "briefcase", color: "teal"),
                            NestGroup(name: "Empty")]
        let out = try await call("list_mailboxes", [:], state: state)
        let parsed = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(out.utf8)) as? [String: Any])
        let nests = try XCTUnwrap(parsed["nests"] as? [[String: Any]])
        XCTAssertEqual(nests.first(where: { $0["name"] as? String == "Standup" })?["group"] as? String,
                       "Work")
        XCTAssertNil(nests.first(where: { $0["name"] as? String == "Chewy" })?["group"],
                     "top-level nests carry no group key")
        let groups = try XCTUnwrap(parsed["nest_groups"] as? [[String: Any]])
        XCTAssertEqual(groups.map { $0["name"] as? String }, ["Work", "Empty"],
                       "nest_groups lists ALL groups in display order — empty ones included")
        XCTAssertEqual(groups.first?["icon"] as? String, "briefcase")
        XCTAssertEqual(groups.first?["color"] as? String, "teal")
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
        state.sidebarSelection = state.savedSearches[0].route
        _ = try await call("delete_nest", ["name": "Medium", "confirm": true], state: state)
        XCTAssertEqual(state.sidebarSelection, .inbox,
                       "delete must ride the sidebar's own path, selection cleanup included")
    }

    func test_deleteNest_unknownName_refuses() async throws {
        let state = AppState()
        await XCTAssertThrowsErrorAsync(
            try await self.call("delete_nest", ["name": "Nope", "confirm": true], state: state))
    }
}
