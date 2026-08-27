import XCTest
@testable import Vireo

/// Mailing-list chips on drafts: persistence round-trips the REFS (never the
/// members — rosters stay live until send), the outgoing assembly expands
/// them, and draft emptiness counts them. Hermetic via
/// supportDirectoryOverride (a bare DraftStore writes to the real support
/// directory).
@MainActor
final class MailingListDraftTests: XCTestCase {

    private var tempRoot: URL!

    override func setUp() {
        super.setUp()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("vireo-mlists-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        BundledTools.supportDirectoryOverride = tempRoot
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempRoot)
        BundledTools.supportDirectoryOverride = nil
        super.tearDown()
    }

    private func ref(_ name: String = "Book Club") -> MailingListRef {
        MailingListRef(id: UUID(), name: name)
    }

    // MARK: - DraftStore round-trip

    func test_draftStoreRoundTripsListRefs() {
        let store = DraftStore()
        let draft = ComposeDraft(subject: "Hi")
        let toRef = ref(), bccRef = ref("Neighbors")
        draft.toLists = [toRef]
        draft.bccLists = [bccRef]
        store.save(draft)

        let restored = store.loadAll().first { $0.id == draft.id }
        XCTAssertEqual(restored?.toLists, [toRef])
        XCTAssertEqual(restored?.ccLists, [])
        XCTAssertEqual(restored?.bccLists, [bccRef])
        // A restored Bcc list chip must reopen its field.
        XCTAssertEqual(restored?.showBcc, true)
        XCTAssertEqual(restored?.showCc, false)
    }

    func test_recordsWithoutListsDecode() {
        // Pre-0.0.69 records have no list keys — loadAll must default them.
        let store = DraftStore()
        let draft = ComposeDraft(to: [EmailAddress(name: nil, address: "a@b.com")], subject: "Old")
        store.save(draft)
        let restored = store.loadAll().first { $0.id == draft.id }
        XCTAssertEqual(restored?.toLists, [])
    }

    // MARK: - Emptiness

    func test_draftWithOnlyAListChipIsNotEmpty() {
        let draft = ComposeDraft()
        XCTAssertTrue(draft.isEmpty)
        draft.toLists = [ref()]
        XCTAssertFalse(draft.isEmpty)   // a lone chip must survive minimize
    }

    // MARK: - Outgoing assembly expands refs

    func test_outgoingExpandsListMembersIntoRecipients() {
        let account = Account(displayName: "Me", address: "me@x.com", username: "me",
                              server: "s", maildir: "m", keychainService: "k",
                              authMethod: .password)
        let listID = UUID()
        let draft = ComposeDraft(to: [EmailAddress(name: nil, address: "hand@x.com")])
        draft.toLists = [MailingListRef(id: listID, name: "Book Club")]
        draft.bccLists = [MailingListRef(id: listID, name: "Book Club")]

        let members = [EmailAddress(name: "Jane", address: "jane@x.com"),
                       EmailAddress(name: nil, address: "hand@x.com")]   // overlaps a hand chip
        let outgoing = OutgoingContent.outgoing(from: draft, account: account,
                                                listMembers: { $0 == listID ? members : nil })
        XCTAssertEqual(outgoing.to.map(\.address), ["hand@x.com", "jane@x.com"])
        // Bcc expands independently — the same list can ride two fields.
        XCTAssertEqual(outgoing.bcc.map(\.address), ["jane@x.com", "hand@x.com"])
    }

    func test_outgoingWithoutResolverLeavesAddressesAlone() {
        let account = Account(displayName: "Me", address: "me@x.com", username: "me",
                              server: "s", maildir: "m", keychainService: "k",
                              authMethod: .password)
        let draft = ComposeDraft(to: [EmailAddress(name: nil, address: "a@b.com")])
        let outgoing = OutgoingContent.outgoing(from: draft, account: account)
        XCTAssertEqual(outgoing.to.map(\.address), ["a@b.com"])
    }

    // MARK: - Combined pill index space

    func test_pillIndexMapsListsFirstThenAddresses() {
        XCTAssertEqual(RecipientPillIndex.target(0, listCount: 2), .list(0))
        XCTAssertEqual(RecipientPillIndex.target(1, listCount: 2), .list(1))
        XCTAssertEqual(RecipientPillIndex.target(2, listCount: 2), .address(0))
        XCTAssertEqual(RecipientPillIndex.target(5, listCount: 2), .address(3))
        XCTAssertEqual(RecipientPillIndex.target(0, listCount: 0), .address(0))
    }

    func test_backspaceMachineCountsCombinedPills() {
        // One list chip + one address chip: first ⌫ arms the ADDRESS (last),
        // second deletes it; the next pair arms and deletes the list chip.
        XCTAssertEqual(RecipientBackspace.action(inputEmpty: true, selectedPill: nil, pillCount: 2),
                       .select(1))
        XCTAssertEqual(RecipientBackspace.action(inputEmpty: true, selectedPill: 1, pillCount: 2),
                       .delete(1))
        XCTAssertEqual(RecipientBackspace.action(inputEmpty: true, selectedPill: nil, pillCount: 1),
                       .select(0))
    }
}
