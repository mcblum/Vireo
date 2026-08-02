import XCTest
@testable import Vireo

/// Nest groups (visual sidebar grouping over Nests): the NestGroup model's
/// config round-trip + tolerant decode, the SavedSearch `group` membership
/// field, and the pure membership/order arithmetic (`reorderedSavedSearches`,
/// `adoptedNestGroups`) — all persistence-shape tests, no AppState needed.
final class NestGroupModelTests: XCTestCase {

    func test_sidebarID_isPrefixed() {
        XCTAssertEqual(NestGroup(name: "Work things").id, "nestgroup:Work things",
                       "the prefix keeps group selections out of every other id namespace")
    }

    func test_configRoundTrip_preservesGroupsInOrder() throws {
        let cfg = MailConfig(servers: [], accounts: [],
                             nestGroups: [NestGroup(name: "Work", icon: "briefcase", color: "teal"),
                                          NestGroup(name: "Home")])
        let decoded = try ConfigFile.parse(ConfigFile.jsonString(cfg))
        XCTAssertEqual(decoded.nestGroups.map(\.name), ["Work", "Home"],
                       "array order IS the display order")
        XCTAssertEqual(decoded.nestGroups.first?.icon, "briefcase")
        XCTAssertEqual(decoded.nestGroups.first?.color, "teal")
        XCTAssertNil(decoded.nestGroups.last?.icon, "unstyled groups decode to the stock look")
        XCTAssertNil(decoded.nestGroups.last?.color)
    }

    func test_oldConfigWithoutKey_decodesToEmpty() throws {
        let decoded = try ConfigFile.parse(#"{"servers": [], "accounts": []}"#)
        XCTAssertEqual(decoded.nestGroups, [])
    }

    func test_emptyGroup_isFirstClass_survivesRoundTrip() throws {
        // A member-less group still persists and renders (the
        // createTemplateFolder precedent) — it must not be pruned by encode.
        let cfg = MailConfig(servers: [], accounts: [], nestGroups: [NestGroup(name: "Empty")])
        let decoded = try ConfigFile.parse(ConfigFile.jsonString(cfg))
        XCTAssertEqual(decoded.nestGroups.map(\.name), ["Empty"])
    }

    // MARK: SavedSearch.group (membership)

    func test_savedSearchGroup_roundTrips() throws {
        let saved = SavedSearch(name: "Standup", query: "from:*@work.com", group: "Work")
        let cfg = MailConfig(servers: [], accounts: [], savedSearches: [saved])
        let decoded = try ConfigFile.parse(ConfigFile.jsonString(cfg)).savedSearches
        XCTAssertEqual(decoded.first?.group, "Work")
        XCTAssertEqual(decoded, [saved], "== includes group — a moved nest must not compare equal to its old self")
    }

    func test_savedSearchWithoutGroup_decodesToNil_andOmitsTheKey() throws {
        // Tolerant decode: pre-groups entries have no "group" key.
        let decoded = try ConfigFile.parse(
            #"{"servers": [], "accounts": [], "savedSearches": [{"name": "Old", "query": "tag:flagged"}]}"#)
        XCTAssertNil(decoded.savedSearches.first?.group)
        // Encode-when-set: an ungrouped nest writes NO "group" key (the
        // icon/color encodeIfPresent shape). "groupOps" also starts with
        // "group", so match the exact pretty-printed key form.
        let json = ConfigFile.jsonString(
            MailConfig(servers: [], accounts: [],
                       savedSearches: [SavedSearch(name: "N", query: "tag:flagged")]))
        XCTAssertFalse(json.contains("\"group\" :"), "nil group must not serialize: \(json)")
    }

    // MARK: adoptedNestGroups (pure)

    func test_adopt_appendsOrphanMemberships_keepsExistingOrder() {
        let adopted = AppState.adoptedNestGroups(
            [NestGroup(name: "Work", icon: "briefcase")],
            members: [SavedSearch(name: "A", query: "q", group: "Home"),
                      SavedSearch(name: "B", query: "q", group: "Work"),
                      SavedSearch(name: "C", query: "q")])
        XCTAssertEqual(adopted.map(\.name), ["Work", "Home"],
                       "existing entries keep order and style; orphans append")
        XCTAssertEqual(adopted.first?.icon, "briefcase")
    }

    // MARK: reorderedSavedSearches (pure — the reorderedTemplates twin)

    private let nests = [
        SavedSearch(name: "A", query: "qa"),
        SavedSearch(name: "B", query: "qb"),
        SavedSearch(name: "W1", query: "q1", group: "Work"),
        SavedSearch(name: "W2", query: "q2", group: "Work"),
    ]

    func test_moveIntoGroup_appendsToSection_andSetsMembership() throws {
        let out = try XCTUnwrap(AppState.reorderedSavedSearches(nests, moving: "A",
                                                                toGroup: "Work", atIndex: nil))
        XCTAssertEqual(out.map(\.name), ["B", "W1", "W2", "A"])
        XCTAssertEqual(out.last?.group, "Work")
        XCTAssertEqual(out.last?.query, "qa", "grouping never touches the query")
    }

    func test_moveToTopLevel_clearsMembership() throws {
        let out = try XCTUnwrap(AppState.reorderedSavedSearches(nests, moving: "W1",
                                                                toGroup: nil, atIndex: nil))
        XCTAssertNil(out.first(where: { $0.name == "W1" })?.group)
        // After B, not after W2 — the array keeps sections contiguous, so a
        // nest leaving a group lands at the END OF THE TOP-LEVEL SECTION.
        XCTAssertEqual(out.map(\.name), ["A", "B", "W1", "W2"],
                       "cleared membership appends to the top-level section")
    }

    func test_reorderWithinSection_downward_adjustsForOwnRemoval() throws {
        // Insertion slot 2 in the pre-removal top level = after B once A is out.
        let out = try XCTUnwrap(AppState.reorderedSavedSearches(nests, moving: "A",
                                                                toGroup: nil, atIndex: 2))
        XCTAssertEqual(out.map(\.name), ["B", "A", "W1", "W2"])
    }

    func test_reorderWithinGroup_bySlot() throws {
        let out = try XCTUnwrap(AppState.reorderedSavedSearches(nests, moving: "W2",
                                                                toGroup: "Work", atIndex: 0))
        XCTAssertEqual(out.map(\.name), ["A", "B", "W2", "W1"])
    }

    func test_noOpMove_returnsNil() {
        XCTAssertNil(AppState.reorderedSavedSearches(nests, moving: "W1",
                                                     toGroup: "Work", atIndex: nil),
                     "same group, no slot = nothing to do")
        XCTAssertNil(AppState.reorderedSavedSearches(nests, moving: "Nope",
                                                     toGroup: nil, atIndex: 0),
                     "unknown nest = nil")
    }

    func test_emptyStringGroup_meansTopLevel() throws {
        let out = try XCTUnwrap(AppState.reorderedSavedSearches(nests, moving: "W1",
                                                                toGroup: "  ", atIndex: nil))
        XCTAssertNil(out.first(where: { $0.name == "W1" })?.group,
                     "a blank group name normalizes to top level (the Template.folder rule)")
    }
}

/// The AppState intents (create/rename/delete/style/move) and the
/// `nestgroup:` union query resolution — isolated via
/// `supportDirectoryOverride` (TESTING.md: a bare AppState loads the
/// maintainer's REAL config), with the persisted sidebarSelection
/// saved/restored around each test (its didSet writes UserDefaults).
@MainActor
final class NestGroupStateTests: XCTestCase {
    private var tempRoot: URL!
    private var storedSelection: String?

    override func setUpWithError() throws {
        storedSelection = UserDefaults.standard.string(forKey: "sidebarSelection")
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("nest-group-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        BundledTools.supportDirectoryOverride = tempRoot
        try Data(#"{"servers": [], "accounts": []}"#.utf8)
            .write(to: tempRoot.appendingPathComponent("config.json"))
    }

    override func tearDownWithError() throws {
        if let storedSelection {
            UserDefaults.standard.set(storedSelection, forKey: "sidebarSelection")
        } else {
            UserDefaults.standard.removeObject(forKey: "sidebarSelection")
        }
        BundledTools.supportDirectoryOverride = nil
        try? FileManager.default.removeItem(at: tempRoot)
    }

    /// Two grouped nests + one top-level, the standing fixture.
    private func seeded() -> AppState {
        let state = AppState()
        state.savedSearches = [
            SavedSearch(name: "Standup", query: "tag:flagged", group: "Work"),
            SavedSearch(name: "Reports", query: "tag:unread", group: "Work"),
            SavedSearch(name: "Chewy", query: "from:chewy"),
        ]
        state.nestGroups = [NestGroup(name: "Work")]
        return state
    }

    func test_create_refusesBlankAndCaseInsensitiveDuplicate() {
        let state = seeded()
        XCTAssertFalse(state.createNestGroup(named: "   "))
        XCTAssertFalse(state.createNestGroup(named: "work"),
                       "dup guard is case-insensitive")
        XCTAssertTrue(state.createNestGroup(named: "Home"))
        XCTAssertEqual(state.nestGroups.map(\.name), ["Work", "Home"])
    }

    func test_rename_remapsMembership_andSelection() {
        let state = seeded()
        state.sidebarSelection = "nestgroup:Work"
        state.renameNestGroup("Work", to: "Job")
        XCTAssertEqual(state.nestGroups.map(\.name), ["Job"])
        XCTAssertEqual(state.savedSearches.filter { $0.group == "Job" }.count, 2,
                       "name-keyed membership follows the rename")
        XCTAssertEqual(state.sidebarSelection, "nestgroup:Job",
                       "a selected group follows its rename (the pre-uuid renameSavedSearch shape)")
    }

    func test_rename_refusesDuplicate_caseInsensitive() {
        let state = seeded()
        _ = state.createNestGroup(named: "Home")
        state.renameNestGroup("Home", to: "work")
        XCTAssertEqual(state.nestGroups.map(\.name), ["Work", "Home"],
                       "a refused rename touches nothing")
    }

    func test_delete_returnsMembersToTopLevel_neverDeletesNests() {
        let state = seeded()
        state.sidebarSelection = "nestgroup:Work"
        state.deleteNestGroup("Work")
        XCTAssertTrue(state.nestGroups.isEmpty)
        XCTAssertEqual(state.savedSearches.count, 3, "nests always survive their group")
        XCTAssertTrue(state.savedSearches.allSatisfy { $0.group == nil })
        XCTAssertEqual(state.sidebarSelection, "inbox")
    }

    func test_setStyle_andClear() {
        let state = seeded()
        state.setNestGroupStyle("Work", icon: "briefcase", color: "teal")
        XCTAssertEqual(state.nestGroups.first?.icon, "briefcase")
        XCTAssertEqual(state.nestGroups.first?.color, "teal")
        state.setNestGroupStyle("Work", icon: nil, color: nil)
        XCTAssertNil(state.nestGroups.first?.icon, "nil clears to the stock look")
        XCTAssertNil(state.nestGroups.first?.color)
    }

    func test_moveNestGroup_reordersStrip() {
        let state = seeded()
        _ = state.createNestGroup(named: "Home")
        state.moveNestGroup(named: "Home", toIndex: 0)
        XCTAssertEqual(state.nestGroups.map(\.name), ["Home", "Work"])
    }

    func test_moveSavedSearch_canonicalizesGroupCase() {
        let state = seeded()
        state.moveSavedSearch(named: "Chewy", toGroup: "work")
        XCTAssertEqual(state.savedSearches.first(where: { $0.name == "Chewy" })?.group, "Work",
                       "an existing group matched case-insensitively is reused, never duplicated")
        XCTAssertEqual(state.nestGroups.map(\.name), ["Work"])
    }

    func test_moveSavedSearch_adoptsUnknownGroup() {
        let state = seeded()
        state.moveSavedSearch(named: "Chewy", toGroup: "Pets")
        XCTAssertEqual(state.nestGroups.map(\.name), ["Work", "Pets"],
                       "moving into a new name creates the group (adopt + append)")
        XCTAssertEqual(state.savedSearches.first(where: { $0.name == "Chewy" })?.group, "Pets")
    }

    func test_loadConfig_adoptsOrphanMembership() throws {
        // A hand-edited config: membership names a group with no entry.
        try Data(#"{"servers": [], "accounts": [], "savedSearches": [{"name": "N", "query": "tag:flagged", "group": "Ghost"}]}"#.utf8)
            .write(to: tempRoot.appendingPathComponent("config.json"))
        let state = AppState()
        XCTAssertEqual(state.nestGroups.map(\.name), ["Ghost"],
                       "orphan memberships adopt a group entry so the nest still renders")
    }

    // MARK: nestgroup: → union query

    func test_groupSelection_unionsMemberCompiledQueries() {
        let state = seeded()
        let q = state.query(forSidebarID: "nestgroup:Work").string
        XCTAssertTrue(q.contains("tag:flagged") && q.contains("tag:unread"),
                      "both members' stored compiled queries must appear: \(q)")
        XCTAssertTrue(q.contains(" OR "), "the group view is the members' union: \(q)")
    }

    func test_groupUnion_respectsMemberInboxOnly() {
        let state = seeded()
        state.savedSearches[0].inboxOnly = true
        let q = state.query(forSidebarID: "nestgroup:Work").string
        XCTAssertTrue(q.contains("tag:inbox"),
                      "an Inbox Only member keeps its narrowing inside its union arm: \(q)")
    }

    func test_emptyGroup_resolvesToNeverMatching_notInbox() {
        let state = seeded()
        _ = state.createNestGroup(named: "Empty")
        let q = state.query(forSidebarID: "nestgroup:Empty").string
        XCTAssertEqual(q, "id:vireo-empty-nest-group",
                       "an existing member-less group shows an EMPTY list (the Reminders idiom), not the inbox")
    }

    func test_staleGroupSelection_fallsBackToInbox() {
        let state = seeded()
        XCTAssertEqual(state.query(forSidebarID: "nestgroup:Gone").string, "tag:inbox",
                       "a deleted group's id follows the stale-selection rule")
    }

    func test_groupIDs_areNeverSpamOrTrashContexts() {
        XCTAssertFalse(QueryBuilder.isSpamContext("nestgroup:Work", junkPaths: ["a/Junk"]))
        XCTAssertFalse(QueryBuilder.isTrashContext("nestgroup:Work", trashPaths: ["a/Trash"]))
    }
}
