import XCTest
@testable import Vireo

/// The stale-draft-ghost detection: a message whose maildir files are all
/// T-flagged (expunge-pending) must be treated as trashed and kept out of the
/// thread view, and drafts must be identifiable so the reader can badge them.
final class MaildirFlagTests: XCTestCase {

    private func message(tags: [String] = [], filenames: [String] = []) -> ParsedMessage {
        ParsedMessage(
            id: "test@vireo.local",
            from: EmailAddress(name: nil, address: "matt@mattblum.com"),
            to: [], cc: [], subject: "Test",
            date: Date(timeIntervalSince1970: 1_782_994_986),
            tags: tags, body: "", isHTML: false,
            attachments: [], filenames: filenames)
    }

    // MARK: maildirFlags

    func testExtractsFlagsAfterInfoMarker() {
        XCTAssertEqual(ParsedMessage.maildirFlags(
            of: "/Mail/acct/Drafts/cur/1782969582.20706_1.host,U=17:2,DST"), "DST")
    }

    func testNoInfoMarkerMeansNoFlags() {
        XCTAssertEqual(ParsedMessage.maildirFlags(of: "/Mail/acct/new/1782969582.host"), "")
    }

    func testEmptyFlagSection() {
        XCTAssertEqual(ParsedMessage.maildirFlags(of: "/Mail/acct/cur/msg,U=3:2,"), "")
    }

    // MARK: isTrashed

    func testAllFilesTrashedIsTrashed() {
        let m = message(tags: ["draft"], filenames: [
            "/Mail/acct/Drafts/cur/a,U=17:2,DST",
            "/Mail/acct/Drafts/cur/b,U=18:2,DST",
        ])
        XCTAssertTrue(m.isTrashed)
    }

    func testOneLiveFileIsNotTrashed() {
        // A re-saved draft mid-cycle: old copy T-flagged, current copy live.
        let m = message(tags: ["draft"], filenames: [
            "/Mail/acct/Drafts/cur/a,U=17:2,DST",
            "/Mail/acct/Drafts/cur/b,U=19:2,DS",
        ])
        XCTAssertFalse(m.isTrashed)
    }

    func testDeletedTagIsTrashedRegardlessOfFiles() {
        XCTAssertTrue(message(tags: ["deleted"], filenames: ["/Mail/a/cur/x,U=1:2,S"]).isTrashed)
    }

    func testNoFilenamesIsNotTrashed() {
        // Defensive: an older notmuch without filename output must not hide mail.
        XCTAssertFalse(message(tags: ["inbox"]).isTrashed)
    }

    func testSeenSentMessageIsNotTrashed() {
        XCTAssertFalse(message(tags: ["sent"], filenames: ["/Mail/acct/Sent/cur/m,U=10463:2,S"]).isTrashed)
    }

    // MARK: isDraft

    func testDraftTagIsDraft() {
        XCTAssertTrue(message(tags: ["draft"]).isDraft)
    }

    func testMaildirDraftFlagIsDraft() {
        XCTAssertTrue(message(filenames: ["/Mail/acct/Drafts/cur/a,U=17:2,DS"]).isDraft)
    }

    func testSentMessageIsNotDraft() {
        XCTAssertFalse(message(tags: ["sent"], filenames: ["/Mail/acct/Sent/cur/m,U=10463:2,S"]).isDraft)
    }
}
