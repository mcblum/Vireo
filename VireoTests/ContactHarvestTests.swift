import XCTest
@testable import Vireo

/// The daily whole-store contact harvest (ContactStore.harvest) and the
/// per-sync top-up keep a person's NAME.
///
/// `notmuch address` reports each distinct name/address pairing, newest
/// mail first: "Pete Morrow <pmorrow@…>" from his own mail and a bare
/// "pmorrow@…" from a message that addressed him without one. The harvest
/// kept whichever came first, so a bare sighting in recent mail erased the
/// name — and a contact with no name cannot be found by typing it. 617
/// contacts in one real book were stored nameless although the mail knew
/// their names, 295 of them people the owner writes to (field bug 2026-10-04).
final class ContactHarvestTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    private func harvest(_ rows: [(String?, String)], timesEmailed: [String: Int] = [:]) -> [Contact] {
        ContactStore.harvest(rows.map { EmailAddress(name: $0.0, address: $0.1) },
                             timesEmailed: timesEmailed, now: now)
    }

    // The reported bug.
    func testABareSightingFirstDoesNotEraseTheName() {
        let out = harvest([(nil, "pmorrow@x.example"), ("Pete Morrow", "pmorrow@x.example")])
        XCTAssertEqual(out.map(\.name), ["Pete Morrow"])
    }

    func testAnEmptyNameCountsAsNoName() {
        let out = harvest([("", "pmorrow@x.example"), ("Pete Morrow", "pmorrow@x.example")])
        XCTAssertEqual(out.first?.name, "Pete Morrow")
    }

    // `"a@b.c" <a@b.c>` is a mail client with nothing better to say.
    func testTheAddressRepeatedAsANameCountsAsNoName() {
        let out = harvest([("PMorrow@x.example", "pmorrow@x.example"), ("Pete Morrow", "pmorrow@x.example")])
        XCTAssertEqual(out.first?.name, "Pete Morrow")
    }

    // The newest real name wins; a later variant never replaces it.
    func testTheFirstRealNameIsKept() {
        let out = harvest([("Pete Morrow", "pmorrow@x.example"), ("Peter Q. Morrow", "pmorrow@x.example")])
        XCTAssertEqual(out.first?.name, "Pete Morrow")
    }

    func testOneContactPerAddressWhateverItsCase() {
        let out = harvest([("Pete Morrow", "PMorrow@x.example"), (nil, "pmorrow@x.example")])
        XCTAssertEqual(out.count, 1)
    }

    // MARK: - How often you write to them

    // 100 stays the "you have emailed them" line the trust rules read; the
    // number of your messages they were on rides above it.
    func testPeopleYouHaveWrittenToScoreByHowOften() {
        let out = harvest([(nil, "a@x.example"), (nil, "b@x.example"), (nil, "c@x.example")],
                          timesEmailed: ["b@x.example": 1, "c@x.example": 18])
        XCTAssertEqual(out.map(\.seenCount), [1, 101, 118])
    }

    // Every correspondent used to tie at 100, so "pete" offered the Petes in
    // address order and the one written to 18 times sat 7th of six shown.
    func testThePersonYouWriteToMostLeadsTheirNamesakes() {
        let out = harvest([("Pete Birkeland", "birkeland@x.example"), ("Pete Morrow", "pmorrow@x.example")],
                          timesEmailed: ["birkeland@x.example": 1, "pmorrow@x.example": 18])
        let offered = ContactMatcher(contacts: out.sorted(by: Contact.outranks)).match("pete")
        XCTAssertEqual(offered.map(\.name), ["Pete Morrow", "Pete Birkeland"])
    }

    func testCountsSumAcrossTheNamesOneAddressGoesBy() throws {
        let json = Data(#"""
        [{"name": "Pete Morrow", "address": "PMorrow@x.example", "name-addr": "Pete Morrow <PMorrow@x.example>", "count": 12},
         {"name": "", "address": "pmorrow@x.example", "name-addr": "pmorrow@x.example", "count": 6},
         {"name": "No Count", "address": "nc@x.example", "name-addr": "No Count <nc@x.example>"}]
        """#.utf8)
        XCTAssertEqual(try NotmuchClient.recipientCounts(fromAddressJSON: json),
                       ["pmorrow@x.example": 18, "nc@x.example": 1])
    }

    // MARK: - An upgrade re-harvests at once

    // The fixes above change what the harvest STORES; without this the old
    // cache (names erased, everyone tied at 100) would serve for up to a day
    // after the update and the fix would look like it did nothing.
    func testACacheFromAnOlderHarvestIsRedoneImmediately() {
        let anHourAgo = now.addingTimeInterval(-3600)
        XCTAssertTrue(ContactStore.isFullScanDue(lastFull: anHourAgo, harvestedVersion: 0, now: now))
        XCTAssertFalse(ContactStore.isFullScanDue(lastFull: anHourAgo,
                                                  harvestedVersion: ContactStore.harvestVersion, now: now))
    }

    func testTheDailyScanStillComesDue() {
        XCTAssertTrue(ContactStore.isFullScanDue(lastFull: now.addingTimeInterval(-25 * 3600),
                                                 harvestedVersion: ContactStore.harvestVersion, now: now))
        XCTAssertTrue(ContactStore.isFullScanDue(lastFull: nil,
                                                 harvestedVersion: ContactStore.harvestVersion, now: now))
    }

    // MARK: - The per-sync top-up agrees

    func testTheTopUpReplacesAnAddressStandingInForAName() {
        let existing = [Contact(address: "pmorrow@x.example", name: "pmorrow@x.example", seenCount: 1, lastSeen: now)]
        let merged = AppState.mergedContacts(existing: existing,
                                             found: [EmailAddress(name: "Pete Morrow", address: "pmorrow@x.example")],
                                             emailed: [], now: now)
        XCTAssertEqual(merged.first?.name, "Pete Morrow")
    }

    func testTheTopUpNeverReplacesARealName() {
        let existing = [Contact(address: "pmorrow@x.example", name: "Pete Morrow", seenCount: 1, lastSeen: now)]
        let merged = AppState.mergedContacts(existing: existing,
                                             found: [EmailAddress(name: "pmorrow@x.example", address: "pmorrow@x.example")],
                                             emailed: [], now: now)
        XCTAssertEqual(merged.first?.name, "Pete Morrow")
    }
}
