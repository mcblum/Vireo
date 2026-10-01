import XCTest
@testable import Vireo

/// Moving chips between To / Cc / Bcc (drag, chip menu, autocomplete pick),
/// and the autocomplete offering people already on the draft.
final class RecipientMoveTests: XCTestCase {
    private let michael = EmailAddress(name: "Michael Busse", address: "michael@example.com")
    private let jane = EmailAddress(name: "Jane Doe", address: "jane@example.com")
    private let club = MailingListRef(id: UUID(), name: "Book Club")

    func test_moving_addressFromToToBcc_removesFromSourceAndAppends() {
        let start = RecipientBuckets(to: [michael], cc: [jane])
        let out = start.moving(.address(michael), to: .bcc)
        XCTAssertEqual(out.to, [])
        XCTAssertEqual(out.cc, [jane])
        XCTAssertEqual(out.bcc, [michael])
    }

    func test_moving_swapsTheReplyCase() {
        // The field report: reply to Michael (To) with Jane on Cc → Michael
        // to Bcc, Jane to To.
        let start = RecipientBuckets(to: [michael], cc: [jane])
        let out = start.moving(.address(michael), to: .bcc).moving(.address(jane), to: .to)
        XCTAssertEqual(out, RecipientBuckets(to: [jane], bcc: [michael]))
    }

    func test_moving_matchesAddressCaseInsensitively() {
        let shouty = EmailAddress(name: nil, address: "MICHAEL@EXAMPLE.COM")
        let out = RecipientBuckets(cc: [michael]).moving(.address(shouty), to: .to)
        XCTAssertEqual(out.cc, [])
        XCTAssertEqual(out.to.map(\.address), ["MICHAEL@EXAMPLE.COM"])
    }

    func test_moving_ontoOwnRow_isNoOpAndKeepsOrder() {
        let start = RecipientBuckets(to: [michael, jane])
        XCTAssertEqual(start.moving(.address(michael), to: .to), start)
    }

    func test_moving_collapsesADuplicateAcrossRows() {
        let out = RecipientBuckets(to: [michael], cc: [michael]).moving(.address(michael), to: .bcc)
        XCTAssertEqual(out, RecipientBuckets(bcc: [michael]))
    }

    func test_moving_list_byId() {
        let renamed = MailingListRef(id: club.id, name: "Renamed")
        let out = RecipientBuckets(ccLists: [club]).moving(.list(renamed), to: .bcc)
        XCTAssertEqual(out.ccLists, [])
        XCTAssertEqual(out.bccLists.map(\.id), [club.id])
    }

    func test_recipientsOutside_listsOtherRowsInOrder() {
        let b = RecipientBuckets(to: [michael], cc: [jane])
        XCTAssertEqual(b.recipients(outside: .bcc),
                       [DraftRecipient(address: michael, row: .to), DraftRecipient(address: jane, row: .cc)])
        XCTAssertEqual(b.recipients(outside: .to), [DraftRecipient(address: jane, row: .cc)])
    }

    func test_draftMatches_fuzzyOnNameAndAddress() {
        let candidates = [DraftRecipient(address: michael, row: .to), DraftRecipient(address: jane, row: .cc)]
        XCTAssertEqual(RecipientSuggest.draftMatches("mich", in: candidates).map(\.row), [.to])
        XCTAssertEqual(RecipientSuggest.draftMatches("Busse", in: candidates).map(\.row), [.to])
        XCTAssertEqual(RecipientSuggest.draftMatches("jane@", in: candidates).map(\.row), [.cc])
        XCTAssertEqual(RecipientSuggest.draftMatches("zzz", in: candidates), [])
        XCTAssertEqual(RecipientSuggest.draftMatches("", in: candidates), [])
    }

    func test_draftMove_revealsDestinationRow() {
        let draft = ComposeDraft()
        draft.to = [michael]
        draft.showBcc = false
        draft.move(.address(michael), to: .bcc)
        XCTAssertTrue(draft.showBcc)
        XCTAssertEqual(draft.bcc, [michael])
        XCTAssertEqual(draft.to, [])
    }

    func test_rowHitTest_picksRowUnderPointer_neverTheSource() {
        let frames: [RecipientSlot: CGRect] = [
            .to: CGRect(x: 0, y: 40, width: 600, height: 36),
            .cc: CGRect(x: 0, y: 77, width: 600, height: 36),
            .bcc: CGRect(x: 0, y: 114, width: 600, height: 36),
        ]
        // Anywhere across the To band — label, pills, text field, blank space.
        XCTAssertEqual(RecipientDragState.row(at: CGPoint(x: 10, y: 50), frames: frames, excluding: .cc), .to)
        XCTAssertEqual(RecipientDragState.row(at: CGPoint(x: 590, y: 70), frames: frames, excluding: .cc), .to)
        XCTAssertEqual(RecipientDragState.row(at: CGPoint(x: 300, y: 120), frames: frames, excluding: .to), .bcc)
        XCTAssertNil(RecipientDragState.row(at: CGPoint(x: 300, y: 90), frames: frames, excluding: .cc))
        XCTAssertNil(RecipientDragState.row(at: CGPoint(x: 300, y: 400), frames: frames, excluding: .cc))
    }
}
