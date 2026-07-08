import XCTest
@testable import Vireo

/// Send-time recipient handling: typed-but-unchipped text folds in, and
/// validation happens BEFORE the undo hold — a pasted address without a
/// Return keypress still gets the mail, and "no recipients" can never
/// arrive ten seconds after the composer closed.
final class ComposeRecipientTests: XCTestCase {

    func test_foldingPending_addsTypedAddress() {
        let out = ComposeView.foldingPending([], pending: "matt@example.com")
        XCTAssertEqual(out.map(\.address), ["matt@example.com"])
    }

    func test_foldingPending_trimsCommasAndWhitespace() {
        let out = ComposeView.foldingPending([], pending: "  matt@example.com, ")
        XCTAssertEqual(out.map(\.address), ["matt@example.com"])
    }

    func test_foldingPending_emptyPendingIsNoOp() {
        let existing = [EmailAddress(name: nil, address: "a@b.com")]
        XCTAssertEqual(ComposeView.foldingPending(existing, pending: "   "), existing)
        XCTAssertEqual(ComposeView.foldingPending(existing, pending: ""), existing)
    }

    func test_foldingPending_appendsAfterExistingChips() {
        let existing = [EmailAddress(name: nil, address: "a@b.com")]
        let out = ComposeView.foldingPending(existing, pending: "c@d.com")
        XCTAssertEqual(out.map(\.address), ["a@b.com", "c@d.com"])
    }

    func test_firstInvalidRecipient_flagsNonAddresses() {
        let bad = EmailAddress(name: nil, address: "not-an-address")
        let good = EmailAddress(name: nil, address: "a@b.com")
        XCTAssertEqual(ComposeView.firstInvalidRecipient([good, bad])?.address, "not-an-address")
        XCTAssertEqual(ComposeView.firstInvalidRecipient([EmailAddress(name: nil, address: "@b.com")])?.address, "@b.com")
        XCTAssertEqual(ComposeView.firstInvalidRecipient([EmailAddress(name: nil, address: "a@")])?.address, "a@")
        XCTAssertNil(ComposeView.firstInvalidRecipient([good]))
        XCTAssertNil(ComposeView.firstInvalidRecipient([]))
    }
}
