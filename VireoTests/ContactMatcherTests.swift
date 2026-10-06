import XCTest
@testable import Vireo

/// To-field autocomplete ordering (ContactMatcher).
///
/// The matcher accepted any contact whose name or address held the typed
/// letters IN ORDER, anywhere, then showed the first six by rank. On a real
/// 20k-contact book "pete" matched 968 people and Pete Morrow sat at #176 —
/// behind "Diego Alexander Agudelo" and a mattress newsletter — so someone
/// you write to "couldn't be found by just typing" (field bug 2026-10-04).
/// How WELL the text matches now orders the list before rank does.
final class ContactMatcherTests: XCTestCase {

    private func contact(_ name: String?, _ address: String, seen: Int = 100) -> Contact {
        Contact(address: address, name: name, seenCount: seen,
                lastSeen: Date(timeIntervalSince1970: 1_700_000_000))
    }

    private func names(_ query: String, in contacts: [Contact], limit: Int = 8) -> [String] {
        ContactMatcher(contacts: contacts.sorted(by: Contact.outranks))
            .match(query, limit: limit)
            .map { $0.name ?? $0.address }
    }

    // MARK: - Match quality beats rank

    // The reported bug: scattered letters must not outrank a name that starts
    // with what was typed, however often the scattered one is seen.
    func testANameStartingWithTheTextBeatsScatteredLetters() {
        let crowd = [
            contact("Diego Alexander Agudelo", "diego.agudelo@pretend.example"),   // p…e…t…e in the address
            contact("Parker J Pfister", "parker@pfister.example"),
            contact("Pete Morrow", "pmorrow@ahahockey.example", seen: 1),
        ]
        XCTAssertEqual(names("pete", in: crowd).first, "Pete Morrow")
    }

    func testAWholeWordBeatsALongerWordStartingTheSame() {
        let crowd = [contact("Peter Holm", "holm@x.example"), contact("Pete Morrow", "pmorrow@x.example")]
        XCTAssertEqual(names("pete", in: crowd), ["Pete Morrow", "Peter Holm"])
    }

    // A whole-word match is a tiebreak among people you write to, not a pass
    // over them: "pet" must not put a vet clinic you never emailed ahead of
    // the Peters and Petes you do.
    func testAStrangersWholeWordDoesNotBeatSomeoneYouWriteTo() {
        let crowd = [contact("Westgate Pet Clinic", "info@westgate.example", seen: 1),
                     contact("Peter Gillette", "pg@x.example", seen: 167)]
        XCTAssertEqual(names("pet", in: crowd), ["Peter Gillette", "Westgate Pet Clinic"])
    }

    func testEveryTypedWordMustStartAWord() {
        let crowd = [
            contact("Peter McKown", "mckown@x.example"),
            contact("Nils-Peter Morley", "npm@x.example"),
            contact("Pete Morrow", "pmorrow@x.example"),
        ]
        XCTAssertEqual(names("pete mo", in: crowd).prefix(2), ["Pete Morrow", "Nils-Peter Morley"])
    }

    func testWordOrderDoesNotMatter() {
        XCTAssertEqual(names("morrow pete", in: [contact("Pete Morrow", "pmorrow@x.example")]), ["Pete Morrow"])
    }

    func testSurnameFindsThePerson() {
        let crowd = [
            contact("Pamela Goddard-Crowe", "mobile.reports@workflow.example"),   // m…o…r…r…o…w scattered
            contact("Pete Morrow", "pmorrow@x.example"),
        ]
        XCTAssertEqual(names("morrow", in: crowd).first, "Pete Morrow")
    }

    func testTheStartOfAnAddressCounts() {
        let crowd = [contact("Paola Manfredi", "paola@x.example"), contact("Pete Morrow", "pmorrow@x.example")]
        XCTAssertEqual(names("pmor", in: crowd).first, "Pete Morrow")
    }

    // A domain is not a name: typing "co" must not put every .com address
    // level with the people called Connor.
    func testADomainMatchRanksBelowANameMatch() {
        let crowd = [contact("Zed Young", "zed@corp.example"), contact("Connor Diaz", "cd@x.example", seen: 1)]
        XCTAssertEqual(names("co", in: crowd), ["Connor Diaz", "Zed Young"])
    }

    func testAContiguousRunBeatsScatteredLetters() {
        let crowd = [contact("Tom Orr Owen", "t@x.example"), contact("Sam Tomorrow", "s@x.example", seen: 1)]
        XCTAssertEqual(names("orrow", in: crowd).first, "Sam Tomorrow")
    }

    // MARK: - What stays

    func testScatteredLettersStillFindSomeoneWhenNothingBetterDoes() {
        XCTAssertEqual(names("ptmrw", in: [contact("Pete Morrow", "pmorrow@x.example")]), ["Pete Morrow"])
    }

    func testWithinOneQualityTheMoreFamiliarPersonLeads() {
        let crowd = [contact("Pete Larson", "pl@x.example", seen: 1), contact("Pete Morrow", "pmorrow@x.example")]
        XCTAssertEqual(names("pete", in: crowd), ["Pete Morrow", "Pete Larson"])
    }

    func testTheLimitHolds() {
        let crowd = (1...20).map { contact("Pete Number\($0)", "p\($0)@x.example") }
        XCTAssertEqual(names("pete", in: crowd, limit: 6).count, 6)
    }

    func testNoTextOffersTheMostFamiliarPeople() {
        let crowd = [contact("Rare", "r@x.example", seen: 1), contact("Often", "o@x.example")]
        XCTAssertEqual(names("", in: crowd, limit: 1), ["Often"])
    }

    // MARK: - One order, every launch

    // 4,390 contacts tie on rank in a real book; their order came from a
    // Dictionary, so the six that surfaced changed from run to run.
    func testEquallyRankedPeopleKeepOneOrder() {
        let a = contact("B Person", "b@x.example"), b = contact("A Person", "a@x.example")
        XCTAssertEqual([a, b].sorted(by: Contact.outranks).map(\.address), ["a@x.example", "b@x.example"])
        XCTAssertEqual([b, a].sorted(by: Contact.outranks).map(\.address), ["a@x.example", "b@x.example"])
    }

    func testAHigherRankStillLeads() {
        let often = contact("Z", "z@x.example"), rare = contact("A", "a@x.example", seen: 1)
        XCTAssertEqual([rare, often].sorted(by: Contact.outranks).map(\.address), ["z@x.example", "a@x.example"])
    }
}
