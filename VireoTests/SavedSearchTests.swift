import XCTest
@testable import Vireo

/// Saved searches: config round-trip (they must survive relaunch) and the
/// tolerant decode of configs written before the feature existed.
final class SavedSearchTests: XCTestCase {

    func test_sidebarID_isUUIDKeyed() {
        let saved = SavedSearch(name: "Big attachments", query: "tag:attachment")
        XCTAssertEqual(saved.id, "saved:\(saved.uuid.uuidString)",
                       "the name is a label — identity (and the sidebar id) is the uuid")
    }

    func test_legacyEntriesWithoutUUID_mintDistinctIdentities() throws {
        let decoded = try ConfigFile.parse(
            #"{"servers": [], "accounts": [], "savedSearches": [{"name": "A", "query": "tag:flagged"}, {"name": "B", "query": "tag:unread"}]}"#)
        let uuids = decoded.savedSearches.map(\.uuid)
        XCTAssertEqual(Set(uuids).count, 2, "each legacy entry mints its own uuid")
        XCTAssertTrue(decoded.savedSearches.allSatisfy(\.uuidWasMinted),
                      "minted identities are flagged so loadConfig persists them promptly")
    }

    func test_explicitUUID_roundTripsUnchanged() throws {
        let uuid = UUID()
        let json = #"{"servers": [], "accounts": [], "savedSearches": [{"uuid": ""# + uuid.uuidString +
            #"", "name": "N", "query": "tag:flagged"}]}"#
        let decoded = try ConfigFile.parse(json)
        XCTAssertEqual(decoded.savedSearches.first?.uuid, uuid)
        XCTAssertFalse(decoded.savedSearches.first?.uuidWasMinted ?? true)
    }

    func test_configRoundTrip_preservesUUID() throws {
        // Encode must be UNCONDITIONAL — a minted uuid that doesn't round-trip
        // means the sidebar id changes every launch.
        let saved = SavedSearch(name: "N", query: "tag:flagged")
        let cfg = MailConfig(servers: [], accounts: [], savedSearches: [saved])
        let decoded = try ConfigFile.parse(ConfigFile.jsonString(cfg))
        XCTAssertEqual(decoded.savedSearches.first?.uuid, saved.uuid)
    }

    func test_configRoundTrip_preservesSavedSearches() throws {
        let saved = SavedSearch(name: "Sender w/ attachments",
                                query: "from:some@sender.com tag:attachment date:..2026-01-04")
        let cfg = MailConfig(servers: [], accounts: [], savedSearches: [saved])
        let decoded = try ConfigFile.parse(ConfigFile.jsonString(cfg))
        XCTAssertEqual(decoded.savedSearches, [saved])
    }

    func test_oldConfigWithoutKey_decodesToEmpty() throws {
        let decoded = try ConfigFile.parse(#"{"servers": [], "accounts": []}"#)
        XCTAssertEqual(decoded.savedSearches, [])
    }

    func test_structuredDefinition_roundTrips() throws {
        // The chips/text/ops must survive config round-trip — selecting the
        // mailbox reloads them into the bar for editing.
        let saved = SavedSearch(name: "School",
                                query: "(from:/a/ or from:/b/) tag:attachment",
                                chips: [SearchChip(field: "from", value: "*@a.org"),
                                        SearchChip(field: "from", value: "*@b.org", negated: true)],
                                text: "rates",
                                groupOps: ["from": "and"])
        let cfg = MailConfig(servers: [], accounts: [], savedSearches: [saved])
        let decoded = try ConfigFile.parse(ConfigFile.jsonString(cfg)).savedSearches
        XCTAssertEqual(decoded, [saved])
    }

    func test_iconAndColor_roundTrip() throws {
        // Nest icons: the symbol + palette key must survive config round-trip.
        let saved = SavedSearch(name: "School", query: "from:*@school.org",
                                icon: "graduationcap", color: "teal")
        let cfg = MailConfig(servers: [], accounts: [], savedSearches: [saved])
        let decoded = try ConfigFile.parse(ConfigFile.jsonString(cfg)).savedSearches
        XCTAssertEqual(decoded.first?.icon, "graduationcap")
        XCTAssertEqual(decoded.first?.color, "teal")
    }

    func test_entryWithoutIcon_decodesToNil() throws {
        // Entries saved before Nest icons existed: icon/color absent → nil
        // (renders as the default bird in the default grey).
        let decoded = try ConfigFile.parse(
            #"{"servers": [], "accounts": [], "savedSearches": [{"name": "Old", "query": "tag:flagged"}]}"#)
        XCTAssertNil(decoded.savedSearches.first?.icon)
        XCTAssertNil(decoded.savedSearches.first?.color)
    }

    func test_accountAndGroupIconStyle_roundTrip() throws {
        // Accounts and groups carry the same optional icon/color as nests.
        var account = Account(displayName: "Personal", address: "a@b.com",
                              username: "a@b.com", server: "s", maildir: "m",
                              keychainService: "k", authMethod: .password)
        account.icon = "cat"; account.color = "amber"
        let group = MailGroup(name: "Home", accounts: ["a@b.com"],
                              icon: "house", color: "green")
        let cfg = MailConfig(servers: [], accounts: [account], groups: [group])
        let decoded = try ConfigFile.parse(ConfigFile.jsonString(cfg))
        XCTAssertEqual(decoded.accounts.first?.icon, "cat")
        XCTAssertEqual(decoded.accounts.first?.color, "amber")
        XCTAssertEqual(decoded.groups.first?.icon, "house")
        XCTAssertEqual(decoded.groups.first?.color, "green")
        // Absent keys (older configs) decode to nil — the stock look.
        let legacy = try ConfigFile.parse(
            #"{"servers": [], "accounts": [], "groups": [{"name": "Old", "accounts": []}]}"#)
        XCTAssertNil(legacy.groups.first?.icon)
        XCTAssertNil(legacy.groups.first?.color)
    }

    func test_legacyEntry_decodesWithEmptyDefinition() throws {
        // Entries saved before the structured form: name+query only. They load
        // as raw query text in the bar; re-saving upgrades them.
        let decoded = try ConfigFile.parse(
            #"{"servers": [], "accounts": [], "savedSearches": [{"name": "Old", "query": "tag:flagged"}]}"#)
        XCTAssertEqual(decoded.savedSearches.first?.name, "Old")
        XCTAssertEqual(decoded.savedSearches.first?.query, "tag:flagged")
        XCTAssertEqual(decoded.savedSearches.first?.chips, [])
        XCTAssertEqual(decoded.savedSearches.first?.groupOps, [:])
        // inboxOnly arrived in 0.0.20 — absent key means the old all-mail scope.
        XCTAssertEqual(decoded.savedSearches.first?.inboxOnly, false)
    }

    func test_inboxOnly_roundTrips() throws {
        let decoded = try ConfigFile.parse(
            #"{"servers": [], "accounts": [], "savedSearches": [{"name": "N", "query": "tag:flagged", "inboxOnly": true}]}"#)
        XCTAssertEqual(decoded.savedSearches.first?.inboxOnly, true)
    }
}

/// The uuid migration seams on AppState: minted identities persist promptly,
/// a legacy name-keyed selection remaps onto the uuid id, and renaming the
/// selected nest no longer strands the active-search state.
///
/// Isolated via `supportDirectoryOverride`; the real UserDefaults
/// "sidebarSelection" key is saved/restored (the didSet persists there).
@MainActor
final class SavedSearchUUIDMigrationTests: XCTestCase {
    private var tempRoot: URL!
    private var storedSelection: String?

    override func setUpWithError() throws {
        storedSelection = AppDefaults.store.string(forKey: "sidebarSelection")
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("nest-uuid-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        BundledTools.supportDirectoryOverride = tempRoot
        // A pre-uuid config: the nest entry has no "uuid" key.
        try Data(#"{"servers": [], "accounts": [], "savedSearches": [{"name": "Old", "query": "tag:flagged"}]}"#.utf8)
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

    func test_loadConfig_persistsMintedUUIDs() throws {
        let state = AppState()
        let uuid = try XCTUnwrap(state.savedSearches.first?.uuid)
        // The migration save rides the store writer's queue (#21); let it land
        // before reading the raw file (CI read the pre-migration bytes, pipeline 3939).
        StoreWriter.shared.drainSynchronously()
        // The migration save materialized the minted uuid on disk.
        let onDisk = try ConfigFile.parse(String(
            decoding: Data(contentsOf: tempRoot.appendingPathComponent("config.json")),
            as: UTF8.self))
        XCTAssertEqual(onDisk.savedSearches.first?.uuid, uuid)
        XCTAssertEqual(onDisk.savedSearches.first?.uuidWasMinted, false,
                       "re-decoding the migrated config must not mint again")
    }

    func test_legacyNameKeyedSelection_remapsToUUIDID_andActivates() throws {
        let state = AppState()
        let nest = try XCTUnwrap(state.savedSearches.first)
        // A selection stored by a pre-uuid Vireo (init lands on the inbox, so
        // drive loadConfig's migration directly — same code path as launch).
        state.sidebarSelection = .saved("Old")   // the legacy name-keyed form
        state.loadConfig()
        XCTAssertEqual(state.sidebarSelection, nest.route, "name-keyed selection remaps onto the uuid id")
        XCTAssertEqual(state.activeSavedSearchName, "Old", "the remapped nest is ACTIVE, not just selected")
    }

    func test_unknownLegacySelection_fallsBackToInbox() {
        let state = AppState()
        state.sidebarSelection = .saved("Nope")
        state.loadConfig()
        XCTAssertEqual(state.sidebarSelection, .inbox)
    }

    func test_renamingSelectedNest_keepsSelectionAndActiveState() throws {
        let state = AppState()
        let nest = try XCTUnwrap(state.savedSearches.first)
        state.sidebarSelection = nest.route   // didSet loads it as active
        XCTAssertEqual(state.activeSavedSearchName, "Old")
        state.renameSavedSearch("Old", to: "New")
        XCTAssertEqual(state.sidebarSelection, nest.route,
                       "the uuid id is rename-stable — no selection rewrite needed")
        XCTAssertEqual(state.activeSavedSearchName, "New",
                       "active state follows the rename (the old name-keyed state went stale here)")
        XCTAssertFalse(state.activeSavedSearchIsDirty)
    }
}
