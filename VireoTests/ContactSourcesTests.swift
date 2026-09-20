import XCTest
@testable import Vireo

/// Autocomplete draws on three sources (0.0.81): people harvested from your
/// mail, people in the macOS address book, and people you added yourself.
/// They merge by address, so someone who is all three is ONE row — carrying
/// the best name available and the correspondence rank that actually earns
/// its place in the list.
final class ContactSourcesTests: XCTestCase {

    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("contact-sources-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func contact(_ address: String, _ name: String?, _ source: Contact.Source,
                         seen: Int = 0, at: Date = Date(timeIntervalSince1970: 1_000_000)) -> Contact {
        Contact(address: address, name: name, seenCount: seen, lastSeen: at, source: source)
    }

    // MARK: - Which name wins

    func testATypedNameBeatsTheAddressBookAndTheMailHeader() {
        let mine = contact("jane@example.com", "Jane from hockey", .userCreated)
        let book = contact("jane@example.com", "Jane Doe", .addressBook)
        let mail = contact("jane@example.com", "jane.doe", .harvested)

        XCTAssertEqual(mail.merged(with: book).name, "Jane Doe", "the address book beats a header")
        XCTAssertEqual(book.merged(with: mine).name, "Jane from hockey", "what you typed beats both")
        XCTAssertEqual(mine.merged(with: mail).name, "Jane from hockey")
    }

    func testMergeIsOrderIndependent() {
        let book = contact("jane@example.com", "Jane Doe", .addressBook)
        let mail = contact("jane@example.com", "jane.doe", .harvested)
        XCTAssertEqual(mail.merged(with: book).name, book.merged(with: mail).name)
        XCTAssertEqual(mail.merged(with: book).source, book.merged(with: mail).source)
    }

    func testAMissingNameFallsThroughToTheOtherSource() {
        // A hand-added person with no name must not blank out the real name
        // the address book has for them.
        let mine = contact("jane@example.com", nil, .userCreated)
        let book = contact("jane@example.com", "Jane Doe", .addressBook)
        XCTAssertEqual(mine.merged(with: book).name, "Jane Doe")
    }

    func testCorrespondenceHistorySurvivesTheMerge() {
        // The address-book side has no history; the merged row must keep the
        // harvested side's, or someone you email daily sinks in the ranking.
        let mail = contact("jane@example.com", "jane.doe", .harvested, seen: 100,
                           at: Date(timeIntervalSince1970: 2_000_000))
        let book = contact("jane@example.com", "Jane Doe", .addressBook)
        let merged = book.merged(with: mail)
        XCTAssertEqual(merged.seenCount, 100)
        XCTAssertEqual(merged.lastSeen, Date(timeIntervalSince1970: 2_000_000))
        XCTAssertEqual(merged.name, "Jane Doe")
    }

    // MARK: - Ranking

    func testSomeoneYouActuallyEmailOutranksEveryBoost() {
        let correspondent = contact("a@example.com", "A", .harvested, seen: 100)
        let typedIn = contact("b@example.com", "B", .userCreated)
        XCTAssertGreaterThan(correspondent.rank, typedIn.rank,
                             "correspondence must beat a hand-added person you never write to")
    }

    func testBelowThatDeliberateBeatsScraped() {
        let typedIn = contact("b@example.com", "B", .userCreated)
        let inBook = contact("c@example.com", "C", .addressBook)
        let scraped = contact("d@example.com", "D", .harvested, seen: 1)
        XCTAssertGreaterThan(typedIn.rank, inBook.rank)
        XCTAssertGreaterThan(inBook.rank, scraped.rank)
    }

    func testOldCachedContactsDecodeAsHarvested() throws {
        // contacts-cache.json written before 0.0.81 has no `source` key.
        let legacy = #"[{"address":"old@example.com","seenCount":3,"lastSeen":0}]"#
        let decoded = try JSONDecoder().decode([Contact].self, from: Data(legacy.utf8))
        XCTAssertEqual(decoded.first?.source, .harvested)
    }

    // MARK: - Vireo's own book

    func testBookRoundTrips() {
        let store = ContactBookStore(url: tempDir.appendingPathComponent("book.json"))
        let jane = ContactBookStore.Person(address: "jane@example.com", name: "Jane Doe", added: Date())
        XCTAssertTrue(store.save(store.upsert(jane, into: [])))
        XCTAssertEqual(store.load().first?.address, "jane@example.com")
        XCTAssertEqual(store.load().first?.name, "Jane Doe")
    }

    func testUpsertIsCaseInsensitiveOnAddressAndKeepsTheAddedDate() {
        let store = ContactBookStore(url: tempDir.appendingPathComponent("book.json"))
        let original = Date(timeIntervalSince1970: 1_000)
        let first = ContactBookStore.Person(address: "Jane@Example.com", name: "Jane", added: original)
        let edited = ContactBookStore.Person(address: "jane@example.com", name: "Jane Doe", added: Date())

        let people = store.upsert(edited, into: store.upsert(first, into: []))
        XCTAssertEqual(people.count, 1, "editing must not create a second person")
        XCTAssertEqual(people.first?.name, "Jane Doe")
        XCTAssertEqual(people.first?.added, original, "an edit is not a re-add")
    }

    func testRemovingIsCaseInsensitive() {
        let store = ContactBookStore(url: tempDir.appendingPathComponent("book.json"))
        let jane = ContactBookStore.Person(address: "Jane@Example.com", name: "Jane", added: Date())
        XCTAssertTrue(store.removing("jane@EXAMPLE.com", from: [jane]).isEmpty)
    }

    func testMissingFileLoadsEmptyRatherThanFailing() {
        XCTAssertTrue(ContactBookStore(url: tempDir.appendingPathComponent("nope.json")).load().isEmpty)
    }

    func testAHandAddedPersonBecomesAnAutocompletableContact() {
        let p = ContactBookStore.Person(address: "jane@example.com", name: "Jane Doe",
                                        added: Date(timeIntervalSince1970: 5_000))
        let c = ContactBookStore.asContact(p)
        XCTAssertEqual(c.source, .userCreated)
        XCTAssertEqual(c.name, "Jane Doe")
        XCTAssertEqual(c.lastSeen, Date(timeIntervalSince1970: 5_000))
        XCTAssertEqual(c.seenCount, 0, "no correspondence yet — the source boost does the ranking")
    }

    /// The point of the whole feature: someone you have never exchanged mail
    /// with is findable.
    func testTypedInPeopleAreMatchable() {
        let jane = ContactBookStore.asContact(
            .init(address: "jane@hockeyclub.example", name: "Jane Doe", added: Date()))
        let matches = ContactMatcher(contacts: [jane]).match("jane")
        XCTAssertEqual(matches.first?.address, "jane@hockeyclub.example")
    }
}
