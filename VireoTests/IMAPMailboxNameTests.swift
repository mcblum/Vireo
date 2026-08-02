import XCTest
@testable import Vireo

/// The hierarchy-delimiter mapping (field find 2026-08-01): local maildir
/// folder names nest with '/', Dovecot separates with '.' — every nested-source
/// batch of the first retroactive workflow apply failed with
/// `NO [CANNOT] Invalid mailbox name: Name must not have '/' characters`.
/// These pin the pure halves; the wire plumbing rides the existing session ops.
final class IMAPMailboxNameTests: XCTestCase {

    // MARK: delimiter parsing (`* LIST (flags) "sep" name`)

    func test_delimiter_dovecotDot() {
        XCTAssertEqual(IMAPClient.delimiter(fromListLine: #"* LIST (\Noselect) "." """#), ".")
        XCTAssertEqual(IMAPClient.delimiter(fromListLine: #"* LIST (\HasNoChildren) "." "INBOX.Sent""#), ".")
    }

    func test_delimiter_slashAndNil() {
        XCTAssertEqual(IMAPClient.delimiter(fromListLine: #"* LIST (\HasNoChildren) "/" "[Gmail]/Drafts""#), "/")
        XCTAssertNil(IMAPClient.delimiter(fromListLine: #"* LIST (\Noselect) NIL """#),
                     "NIL = the server has no hierarchy")
        XCTAssertNil(IMAPClient.delimiter(fromListLine: "garbage"))
    }

    // MARK: name mapping

    func test_mapping_dotServer_translatesNesting() {
        XCTAssertEqual(IMAPClient.mappedMailboxName("INBOX/Trash", delimiter: "."), "INBOX.Trash")
        XCTAssertEqual(IMAPClient.mappedMailboxName("INBOX/Sent/Old", delimiter: "."), "INBOX.Sent.Old")
    }

    func test_mapping_topLevelAndSlashServer_untouched() {
        XCTAssertEqual(IMAPClient.mappedMailboxName("Chewy", delimiter: "."), "Chewy",
                       "a top-level name has nothing to translate")
        XCTAssertEqual(IMAPClient.mappedMailboxName("[Gmail]/All Mail", delimiter: "/"), "[Gmail]/All Mail",
                       "'/'-delimiter servers (Gmail) pass through verbatim")
        XCTAssertEqual(IMAPClient.mappedMailboxName("INBOX/Trash", delimiter: nil), "INBOX/Trash",
                       "no known delimiter → send as-is (the pre-fix behavior, never worse)")
    }

    func test_mapping_isIdempotent() {
        let once = IMAPClient.mappedMailboxName("INBOX/Trash", delimiter: ".")
        XCTAssertEqual(IMAPClient.mappedMailboxName(once, delimiter: "."), once,
                       "translating an already-server-form name must be a no-op")
    }
}
