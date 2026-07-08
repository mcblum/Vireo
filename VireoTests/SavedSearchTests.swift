import XCTest
@testable import Vireo

/// Saved searches: config round-trip (they must survive relaunch) and the
/// tolerant decode of configs written before the feature existed.
final class SavedSearchTests: XCTestCase {

    func test_sidebarID_isNameKeyed() {
        XCTAssertEqual(SavedSearch(name: "Big attachments", query: "tag:attachment").id,
                       "saved:Big attachments")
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
