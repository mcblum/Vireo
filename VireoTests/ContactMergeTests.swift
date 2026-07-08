import XCTest
@testable import Vireo

/// `AppState.mergedContacts` — the incremental contacts top-up that replaced
/// the whole-index rescan after every sync. New correspondents append, known
/// ones promote/backfill, nothing is lost.
final class ContactMergeTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func contact(_ address: String, name: String? = nil, seen: Int = 1) -> Contact {
        Contact(address: address, name: name, seenCount: seen, lastSeen: Date(timeIntervalSince1970: 0))
    }

    func test_newAddresses_append_withEmailedRank() {
        let merged = AppState.mergedContacts(
            existing: [contact("old@x.com", seen: 100)],
            found: [EmailAddress(name: "New", address: "new@y.com"),
                    EmailAddress(name: "Pal", address: "pal@z.com")],
            emailed: ["pal@z.com"], now: now)
        XCTAssertEqual(merged.count, 3)
        XCTAssertEqual(merged.first { $0.address == "new@y.com" }?.seenCount, 1)
        XCTAssertEqual(merged.first { $0.address == "pal@z.com" }?.seenCount, 100)
    }

    func test_existing_promoteWhenNewlyEmailed_neverDemote() {
        let merged = AppState.mergedContacts(
            existing: [contact("a@x.com", seen: 1), contact("b@x.com", seen: 100)],
            found: [EmailAddress(name: nil, address: "a@x.com"),
                    EmailAddress(name: nil, address: "b@x.com")],
            emailed: ["a@x.com"], now: now)
        XCTAssertEqual(merged.first { $0.address == "a@x.com" }?.seenCount, 100)   // promoted
        XCTAssertEqual(merged.first { $0.address == "b@x.com" }?.seenCount, 100)   // kept
        XCTAssertEqual(merged.count, 2)   // no duplicates
    }

    func test_emptyName_backfills_existingName_kept() {
        let merged = AppState.mergedContacts(
            existing: [contact("a@x.com"), contact("b@x.com", name: "Original B")],
            found: [EmailAddress(name: "Anna", address: "A@X.com"),      // case-insensitive match
                    EmailAddress(name: "Impostor", address: "b@x.com")],
            emailed: [], now: now)
        XCTAssertEqual(merged.first { $0.address == "a@x.com" }?.name, "Anna")
        XCTAssertEqual(merged.first { $0.address == "b@x.com" }?.name, "Original B")
    }
}
