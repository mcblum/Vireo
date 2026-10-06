import XCTest
@testable import Vireo

/// The conversation header's recipient caption (ConversationView.recipientLine):
/// "to you", "to Katy + 3" — and, since 0.0.86, who was COPIED. The caption
/// used to read the To header only, so a reply-all to one person with 18
/// people on Cc said "to Luan" and looked like a private reply.
final class ConversationRecipientLineTests: XCTestCase {

    private let mine: Set<String> = ["matt@example.com"]

    private func person(_ name: String) -> EmailAddress {
        EmailAddress(name: name, address: "\(name.lowercased().replacingOccurrences(of: " ", with: "."))@example.com")
    }

    private func line(to: [EmailAddress], cc: [EmailAddress] = []) -> String {
        ConversationView.recipientLine(to: to, cc: cc, mine: mine)
    }

    // MARK: - To only (unchanged)

    func testOwnAddressReadsAsYou() {
        XCTAssertEqual(line(to: [EmailAddress(name: "Matt Blum", address: "Matt@Example.com")]), "to you")
    }

    func testTwoRecipientsAreBothNamed() {
        XCTAssertEqual(line(to: [person("Katy Smith"), person("Sam Jones")]), "to Katy, Sam")
    }

    func testMoreThanTwoCollapseToACount() {
        XCTAssertEqual(line(to: [person("Katy Smith"), person("Sam Jones"), person("Lee Park"), person("Ana Cruz")]),
                       "to Katy + 3")
    }

    func testNoRecipientsIsEmpty() {
        XCTAssertEqual(line(to: []), "")
    }

    // MARK: - Cc

    // The reported case: one To, a crowd on Cc.
    func testACrowdOnCcIsCounted() {
        let cc = (1...18).map { person("Person\($0) X") }
        XCTAssertEqual(line(to: [person("Luan Chan")], cc: cc), "to Luan · cc Person1 + 17")
    }

    func testOneOrTwoCopiedAreNamed() {
        XCTAssertEqual(line(to: [person("Luan Chan")], cc: [person("Katy Smith")]), "to Luan · cc Katy")
        XCTAssertEqual(line(to: [person("Luan Chan")], cc: [person("Katy Smith"), person("Sam Jones")]),
                       "to Luan · cc Katy, Sam")
    }

    func testBeingCopiedYourselfReadsAsYou() {
        XCTAssertEqual(line(to: [person("Luan Chan")], cc: [EmailAddress(name: "Matt Blum", address: "matt@example.com")]),
                       "to Luan · cc you")
    }

    // A message with only Cc recipients still says who got it.
    func testCcWithoutToStandsAlone() {
        XCTAssertEqual(line(to: [], cc: [person("Katy Smith")]), "cc Katy")
    }
}
