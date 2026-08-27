import XCTest
import SQLite3
@testable import Vireo

/// The mailing-list store: CRUD, upsert dedupe, name uniquing, persistence
/// round-trips through a fresh store over the same DB file, and the pure
/// send-time expansion. Isolated per TESTING.md — every store gets its own
/// temp DB, never the real support directory.
@MainActor
final class MailingListStoreTests: XCTestCase {
    private var dbURL: URL!

    override func setUp() {
        super.setUp()
        dbURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("mailing-lists-tests-\(UUID().uuidString).sqlite")
    }

    override func tearDown() {
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: dbURL.path + suffix)
        }
        super.tearDown()
    }

    private func makeStore() -> MailingListStore { MailingListStore(url: dbURL) }

    private func jane(_ name: String? = "Jane") -> EmailAddress {
        EmailAddress(name: name, address: "jane@x.com")
    }

    // MARK: - CRUD

    func test_createRenameDelete() async {
        let store = makeStore()
        let list = store.create(name: "Book Club")
        XCTAssertEqual(store.lists.map(\.name), ["Book Club"])

        store.rename(list.id, to: "Book Club 2026")
        XCTAssertEqual(store.list(id: list.id)?.name, "Book Club 2026")

        store.delete(list.id)
        XCTAssertTrue(store.lists.isEmpty)
        await store.flushPendingWrites()
    }

    func test_createUniquesNames() async {
        let store = makeStore()
        store.create(name: "Book Club")
        let second = store.create(name: "book club")
        XCTAssertEqual(second.name, "book club 2")
        await store.flushPendingWrites()
    }

    func test_addMembersUpsertsCaseInsensitively() async {
        let store = makeStore()
        let list = store.create(name: "Book Club")

        var result = store.addMembers([jane(), EmailAddress(name: nil, address: "bob@x.com")], to: list.id)
        XCTAssertEqual(result.added, 2)
        XCTAssertEqual(result.updated, 0)

        // Re-import: same addresses (one case-shifted, one renamed) — no dupes.
        result = store.addMembers([EmailAddress(name: "Jane D.", address: "JANE@X.COM"),
                                   EmailAddress(name: nil, address: "bob@x.com")], to: list.id)
        XCTAssertEqual(result.added, 0)
        XCTAssertEqual(result.updated, 1)
        let members = store.members(for: list.id)
        XCTAssertEqual(members?.count, 2)
        XCTAssertEqual(members?.first?.name, "Jane D.")     // name updated in place
        XCTAssertEqual(members?.first?.address, "jane@x.com") // original casing kept
        await store.flushPendingWrites()
    }

    func test_removeMember() async {
        let store = makeStore()
        let list = store.create(name: "Book Club")
        store.addMembers([jane()], to: list.id)
        store.removeMember("JANE@x.com", from: list.id)
        XCTAssertEqual(store.members(for: list.id), [])
        await store.flushPendingWrites()
    }

    func test_membersForDeletedListIsNil() {
        let store = makeStore()
        XCTAssertNil(store.members(for: UUID()))
    }

    // MARK: - Persistence

    func test_roundTripThroughFreshStore() async {
        let store = makeStore()
        let list = store.create(name: "Book Club")
        store.addMembers([jane(), EmailAddress(name: nil, address: "bob@x.com")], to: list.id)
        await store.flushPendingWrites()

        let reloaded = makeStore()
        await reloaded.prewarmTask?.value
        XCTAssertEqual(reloaded.lists.count, 1)
        XCTAssertEqual(reloaded.list(id: list.id)?.name, "Book Club")
        XCTAssertEqual(reloaded.members(for: list.id),
                       [jane(), EmailAddress(name: nil, address: "bob@x.com")])   // order preserved
    }

    func test_deletePersists() async {
        let store = makeStore()
        let list = store.create(name: "Book Club")
        store.addMembers([jane()], to: list.id)
        store.delete(list.id)
        await store.flushPendingWrites()

        let reloaded = makeStore()
        await reloaded.prewarmTask?.value
        XCTAssertTrue(reloaded.lists.isEmpty)
    }

    // MARK: - Matching

    func test_matchIsFuzzyOnName() {
        let store = makeStore()
        store.create(name: "Book Club")
        store.create(name: "Neighbors")
        XCTAssertEqual(store.match("bkc").map(\.list.name), ["Book Club"])
        XCTAssertEqual(store.match("neigh").map(\.list.name), ["Neighbors"])
        XCTAssertTrue(store.match("").isEmpty)
    }

    func test_matchHitsKeywordAliasesAndReportsWhich() {
        let store = makeStore()
        let team = store.create(name: "LDN 2026-2027 B3")
        store.setKeywords(team.id, fromText: "hockey, lightning")
        let hits = store.match("hock")
        XCTAssertEqual(hits.map(\.list.name), ["LDN 2026-2027 B3"])
        XCTAssertEqual(hits.first?.keyword, "hockey")   // the row shows WHY it matched
        // A name hit reports no keyword — the name speaks for itself.
        XCTAssertNil(store.match("ldn").first?.keyword)
    }

    // MARK: - Keywords + folders persist

    func test_keywordsAndFolderRoundTripThroughFreshStore() async {
        let store = makeStore()
        let team = store.create(name: "LDN 2026-2027 B3")
        store.setKeywords(team.id, fromText: " hockey ,lightning,, ")
        store.setFolder(team.id, folder: "Sports")
        await store.flushPendingWrites()

        let reloaded = makeStore()
        await reloaded.prewarmTask?.value
        XCTAssertEqual(reloaded.list(id: team.id)?.keywords, ["hockey", "lightning"])
        XCTAssertEqual(reloaded.list(id: team.id)?.folder, "Sports")
    }

    func test_folderRenameAndDeleteKeepLists() {
        let store = makeStore()
        let a = store.create(name: "A"), b = store.create(name: "B")
        store.setFolder(a.id, folder: "Sports")
        store.setFolder(b.id, folder: "Sports")
        XCTAssertEqual(store.folders, ["Sports"])   // auto-registered once

        store.renameFolder("Sports", to: "Teams")
        XCTAssertEqual(store.folders, ["Teams"])
        XCTAssertEqual(store.list(id: a.id)?.folder, "Teams")

        store.deleteFolder("Teams")
        XCTAssertTrue(store.folders.isEmpty)
        XCTAssertEqual(store.lists.count, 2)          // dissolving deletes nothing
        XCTAssertNil(store.list(id: b.id)?.folder)
    }

    func test_emptyFolderNameMeansTopLevel() {
        let store = makeStore()
        let a = store.create(name: "A")
        store.setFolder(a.id, folder: "  ")
        XCTAssertNil(store.list(id: a.id)?.folder)
    }

    // MARK: - Folder registry + ordering (the templateFolders model)

    func test_emptyFolderExistsAndPersists() async {
        let store = makeStore()
        store.create(name: "A")
        store.createFolder("Empty")
        XCTAssertEqual(store.folders, ["Empty"])
        await store.flushPendingWrites()

        let reloaded = makeStore()
        await reloaded.prewarmTask?.value
        XCTAssertEqual(reloaded.folders, ["Empty"])   // no members required
    }

    func test_createFolderUniquesCaseInsensitively() {
        let store = makeStore()
        XCTAssertEqual(store.createFolder("Sports"), "Sports")
        XCTAssertEqual(store.createFolder("sports"), "Sports")   // returns the existing one
        XCTAssertEqual(store.folders, ["Sports"])
        XCTAssertNil(store.createFolder("   "))
    }

    func test_moveFolderReordersStrip() {
        let store = makeStore()
        store.createFolder("A"); store.createFolder("B"); store.createFolder("C")
        store.moveFolder("C", toIndex: 0)
        XCTAssertEqual(store.folders, ["C", "A", "B"])
        store.moveFolder("C", toIndex: 3)             // pre-removal end slot
        XCTAssertEqual(store.folders, ["A", "B", "C"])
    }

    func test_listOrderSurvivesRelaunch() async {
        let store = makeStore()
        let a = store.create(name: "A"), b = store.create(name: "B"), c = store.create(name: "C")
        store.moveList(c.id, toFolder: nil, atIndex: 0)   // drag C above A
        XCTAssertEqual(store.lists.map(\.name), ["C", "A", "B"])
        await store.flushPendingWrites()

        let reloaded = makeStore()
        await reloaded.prewarmTask?.value
        XCTAssertEqual(reloaded.lists.map(\.name), ["C", "A", "B"])
        _ = (a, b)
    }

    func test_moveListIntoFolderAppendsAndOrdersCanonically() {
        let store = makeStore()
        let a = store.create(name: "A"), b = store.create(name: "B"), c = store.create(name: "C")
        store.createFolder("F")
        store.moveList(a.id, toFolder: "F")
        store.moveList(c.id, toFolder: "F")
        // Canonical array order: top level first, then folder members in order.
        XCTAssertEqual(store.lists.map(\.name), ["B", "A", "C"])
        XCTAssertEqual(store.lists.filter { $0.folder == "F" }.map(\.name), ["A", "C"])
        _ = b
    }

    func test_reorderedListsMatchesTemplateSlotSemantics() {
        // Pre-removal slot semantics: dragging A (index 0) to slot 2 within
        // its own section lands it AFTER B (the templates arithmetic).
        let a = MailingList(id: UUID(), name: "A", members: [])
        let b = MailingList(id: UUID(), name: "B", members: [])
        let c = MailingList(id: UUID(), name: "C", members: [])
        let out = MailingListStore.reorderedLists([a, b, c], moving: a.id,
                                                  toFolder: nil, atIndex: 2)
        XCTAssertEqual(out?.map(\.name), ["B", "A", "C"])
        // No-op guard: same folder, no slot → nil.
        XCTAssertNil(MailingListStore.reorderedLists([a, b], moving: a.id,
                                                     toFolder: nil, atIndex: nil))
    }

    // MARK: - v1 → v2 migration (pre-alias DBs gain the columns)

    func test_v1DatabaseMigratesAndKeepsData() async {
        // Hand-build a v1 file: the 0.0.69 first-wave schema, no keywords/folder.
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbURL.path, &handle), SQLITE_OK)
        let v1 = """
        CREATE TABLE lists (id TEXT PRIMARY KEY, name TEXT NOT NULL, position INTEGER NOT NULL DEFAULT 0);
        CREATE TABLE members (list_id TEXT NOT NULL, address TEXT NOT NULL, name TEXT,
                              position INTEGER NOT NULL DEFAULT 0, PRIMARY KEY (list_id, address));
        PRAGMA user_version = 1;
        INSERT INTO lists (id, name) VALUES ('11111111-1111-1111-1111-111111111111', 'Book Club');
        INSERT INTO members (list_id, address, name) VALUES ('11111111-1111-1111-1111-111111111111', 'jane@x.com', 'Jane');
        """
        XCTAssertEqual(sqlite3_exec(handle, v1, nil, nil, nil), SQLITE_OK)
        sqlite3_close(handle)

        let store = makeStore()
        await store.prewarmTask?.value
        let id = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
        XCTAssertEqual(store.list(id: id)?.name, "Book Club")
        XCTAssertEqual(store.members(for: id), [jane("Jane")])
        // The migrated columns are writable.
        store.setKeywords(id, fromText: "reading")
        store.setFolder(id, folder: "Social")
        await store.flushPendingWrites()
        let reloaded = makeStore()
        await reloaded.prewarmTask?.value
        XCTAssertEqual(reloaded.list(id: id)?.keywords, ["reading"])
        XCTAssertEqual(reloaded.list(id: id)?.folder, "Social")
    }

    // MARK: - Member-add autocomplete (pure)

    func test_memberSuggestionsMatchAndExcludeExistingMembers() {
        let contacts = [Contact(address: "jane@x.com", name: "Jane Doe", seenCount: 100, lastSeen: .now),
                        Contact(address: "janet@x.com", name: "Janet Smith", seenCount: 1, lastSeen: .now)]
        let existing = [EmailAddress(name: "Jane", address: "JANE@X.COM")]   // case-shifted member
        let out = MailingListsSettings.memberSuggestions("jan", contacts: contacts, existing: existing)
        XCTAssertEqual(out.map(\.address), ["janet@x.com"])
        XCTAssertTrue(MailingListsSettings.memberSuggestions("  ", contacts: contacts, existing: []).isEmpty)
    }

    func test_memberSuggestionsBackfillPastExcludedTopMatches() {
        // All top matches already on the list — the over-fetch must surface
        // the next candidates instead of returning an empty dropdown.
        let contacts = (1...8).map {
            Contact(address: "person\($0)@x.com", name: "Person \($0)", seenCount: 9 - $0, lastSeen: .now)
        }
        let existing = (1...5).map { EmailAddress(name: nil, address: "person\($0)@x.com") }
        let out = MailingListsSettings.memberSuggestions("person", contacts: contacts,
                                                         existing: existing, limit: 5)
        XCTAssertEqual(out.map(\.address), ["person6@x.com", "person7@x.com", "person8@x.com"])
    }

    // MARK: - Expansion (pure)

    func test_expandAppendsMembersAndDedupes() {
        let listID = UUID()
        let members = [jane(), EmailAddress(name: "Bob", address: "bob@x.com")]
        let base = [EmailAddress(name: nil, address: "JANE@X.COM")]   // already chipped by hand
        let out = MailingListExpansion.expand(base, refs: [MailingListRef(id: listID, name: "Book Club")],
                                              resolve: { $0 == listID ? members : nil })
        XCTAssertEqual(out.map(\.address), ["JANE@X.COM", "bob@x.com"])
    }

    func test_expandDedupesAcrossLists() {
        let a = UUID(), b = UUID()
        let out = MailingListExpansion.expand([], refs: [MailingListRef(id: a, name: "A"),
                                                         MailingListRef(id: b, name: "B")],
                                              resolve: { _ in [self.jane()] })
        XCTAssertEqual(out, [jane()])
    }

    func test_expandSkipsMissingLists_unresolvedReportsThem() {
        let gone = MailingListRef(id: UUID(), name: "Gone")
        XCTAssertEqual(MailingListExpansion.expand([], refs: [gone], resolve: { _ in nil }), [])
        XCTAssertEqual(MailingListExpansion.unresolved([gone], resolve: { _ in nil }), [gone])
        XCTAssertEqual(MailingListExpansion.unresolved([gone], resolve: { _ in [] }), [])
    }
}
