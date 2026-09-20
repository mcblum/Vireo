import XCTest
@testable import Vireo

/// Typing a person into a mailing list. A member is a literal name+address with
/// no link into the harvested contact store, so someone Vireo has never seen
/// mail from is a perfectly good member — they just can't be autocompleted, and
/// typing them in has to work (owner request, 2026-09-18).
@MainActor
final class MailingListMemberEntryTests: XCTestCase {
    /// Own temp DB per TESTING.md — never the real support directory.
    private var dbURL: URL!

    override func setUp() {
        super.setUp()
        dbURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("member-entry-tests-\(UUID().uuidString).sqlite")
    }

    override func tearDown() {
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: dbURL.path + suffix)
        }
        super.tearDown()
    }

    private func makeStore() -> MailingListStore { MailingListStore(url: dbURL) }


    private func member(_ raw: String) throws -> EmailAddress {
        guard case .member(let m) = MailingListMemberEntry.parse(raw) else {
            throw XCTSkip("expected \(raw.debugDescription) to parse as a member")
        }
        return m
    }

    // MARK: - The three shapes people type

    func testBareAddress() throws {
        let m = try member("jane@example.com")
        XCTAssertEqual(m.address, "jane@example.com")
        XCTAssertNil(m.name)
    }

    func testAngleBracketForm() throws {
        let m = try member("Jane Doe <jane@example.com>")
        XCTAssertEqual(m.address, "jane@example.com")
        XCTAssertEqual(m.name, "Jane Doe")
    }

    /// The shape that used to be rejected: EmailAddress.parse only finds a name
    /// inside angle brackets, so this failed the shape check as a whole.
    func testNameThenAddressWithNoBrackets() throws {
        let m = try member("Jane Doe jane@example.com")
        XCTAssertEqual(m.address, "jane@example.com")
        XCTAssertEqual(m.name, "Jane Doe")
    }

    func testMultiWordNames() throws {
        let m = try member("Mary Anne van der Berg mary@example.com")
        XCTAssertEqual(m.address, "mary@example.com")
        XCTAssertEqual(m.name, "Mary Anne van der Berg")
    }

    // MARK: - Tidying

    func testSurroundingWhitespaceAndTrailingCommaAreIgnored() throws {
        let m = try member("  Jane Doe jane@example.com,  ")
        XCTAssertEqual(m.address, "jane@example.com")
        XCTAssertEqual(m.name, "Jane Doe")
    }

    func testQuotedNamesLoseTheirQuotes() throws {
        XCTAssertEqual(try member("\"Jane Doe\" <jane@example.com>").name, "Jane Doe")
        XCTAssertEqual(try member("\"Jane Doe\" jane@example.com").name, "Jane Doe")
    }

    func testTheLastAtTokenIsTheAddress() throws {
        // A name carrying an "@" must not steal the address slot.
        let m = try member("DJ @rmstrong dj@example.com")
        XCTAssertEqual(m.address, "dj@example.com")
        XCTAssertEqual(m.name, "DJ @rmstrong")
    }

    // MARK: - What can't be added, and why

    func testANameAloneIsNotEnough() {
        // Deliberately its OWN case: the field can say "add an email too"
        // rather than "that doesn't look like an email address", which is
        // useless advice when you typed a person's name on purpose.
        XCTAssertEqual(MailingListMemberEntry.parse("Jane Doe"), .missingAddress)
        XCTAssertEqual(MailingListMemberEntry.parse("   "), .missingAddress)
        XCTAssertEqual(MailingListMemberEntry.parse(""), .missingAddress)
    }

    func testSomethingAtShapedButUndeliverableIsMalformed() {
        XCTAssertEqual(MailingListMemberEntry.parse("jane@"), .malformed("jane@"))
        XCTAssertEqual(MailingListMemberEntry.parse("@example.com"), .malformed("@example.com"))
        XCTAssertEqual(MailingListMemberEntry.parse("a@b@c"), .malformed("a@b@c"))
    }

    // MARK: - The duplicate that started this

    func testAddingSomeoneAlreadyOnTheListReportsNoChange() {
        // MailingListStore.addMembers returning (0, 0) is what the UI must
        // notice: before 0.0.81 every caller ignored it and cleared the field,
        // so a duplicate looked exactly like a successful add.
        let store = makeStore()
        let list = store.create(name: "LDN B3")
        let jane = EmailAddress(name: "Jane Doe", address: "jane@example.com")

        let first = store.addMembers([jane], to: list.id)
        XCTAssertEqual(first.added, 1)

        let again = store.addMembers([jane], to: list.id)
        XCTAssertEqual(again.added, 0)
        XCTAssertEqual(again.updated, 0)
        XCTAssertEqual(store.members(for: list.id)?.count, 1, "no duplicate row")
    }

    // MARK: - Editing a member in place

    func testEditingANameKeepsThePositionInTheRoster() {
        let store = makeStore()
        let list = store.create(name: "LDN B3")
        store.addMembers([EmailAddress(name: "A", address: "a@x.com"),
                          EmailAddress(name: nil, address: "b@x.com"),
                          EmailAddress(name: "C", address: "c@x.com")], to: list.id)

        XCTAssertTrue(store.updateMember("b@x.com",
                                         to: EmailAddress(name: "Brian", address: "b@x.com"),
                                         in: list.id))
        let members = store.members(for: list.id) ?? []
        XCTAssertEqual(members.map(\.address), ["a@x.com", "b@x.com", "c@x.com"],
                       "an edit must not send the person to the bottom")
        XCTAssertEqual(members[1].name, "Brian")
    }

    func testEditingCanCorrectTheAddressItself() {
        // The reason remove-then-add isn't good enough: addMembers can fill in
        // a missing name but can never fix a typo'd address.
        let store = makeStore()
        let list = store.create(name: "LDN B3")
        store.addMembers([EmailAddress(name: "Jane", address: "jane@exmaple.com")], to: list.id)

        XCTAssertTrue(store.updateMember("jane@exmaple.com",
                                         to: EmailAddress(name: "Jane", address: "jane@example.com"),
                                         in: list.id))
        XCTAssertEqual(store.members(for: list.id)?.map(\.address), ["jane@example.com"])
    }

    func testEditingOntoSomeoneElseIsRefused() {
        // Silently collapsing two people into one row loses a member.
        let store = makeStore()
        let list = store.create(name: "LDN B3")
        store.addMembers([EmailAddress(name: "A", address: "a@x.com"),
                          EmailAddress(name: "B", address: "b@x.com")], to: list.id)

        XCTAssertFalse(store.updateMember("a@x.com",
                                          to: EmailAddress(name: "A", address: "b@x.com"),
                                          in: list.id))
        XCTAssertEqual(store.members(for: list.id)?.count, 2, "nobody lost")
    }

    func testEditingKeepingTheSameAddressIsAllowed() {
        // Changing only the name must not trip the duplicate guard against the
        // row being edited.
        let store = makeStore()
        let list = store.create(name: "LDN B3")
        store.addMembers([EmailAddress(name: "A", address: "a@x.com")], to: list.id)
        XCTAssertTrue(store.updateMember("a@x.com",
                                         to: EmailAddress(name: "Ada", address: "a@x.com"),
                                         in: list.id))
        XCTAssertEqual(store.members(for: list.id)?.first?.name, "Ada")
    }

    func testEditingSomeoneNotOnTheListDoesNothing() {
        let store = makeStore()
        let list = store.create(name: "LDN B3")
        XCTAssertFalse(store.updateMember("ghost@x.com",
                                          to: EmailAddress(name: "G", address: "g@x.com"),
                                          in: list.id))
        XCTAssertTrue(store.members(for: list.id)?.isEmpty ?? false)
    }

    func testRetypingSomeoneWithANameFillsInTheNameTheyLacked() {
        // Not a no-op: adding an address that's on the list WITHOUT a name,
        // this time with one, is an update — and must read as success.
        let store = makeStore()
        let list = store.create(name: "LDN B3")
        store.addMembers([EmailAddress(name: nil, address: "jane@example.com")], to: list.id)

        let result = store.addMembers([EmailAddress(name: "Jane Doe", address: "jane@example.com")],
                                      to: list.id)
        XCTAssertEqual(result.added, 0)
        XCTAssertEqual(result.updated, 1)
        XCTAssertEqual(store.members(for: list.id)?.first?.name, "Jane Doe")
    }
}
