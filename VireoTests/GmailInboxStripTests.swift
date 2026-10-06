import XCTest
@testable import Vireo

/// A move on Gmail must take the message out of the Inbox whichever copy it
/// moved. Field find 2026-10-04: the "File Medium" arrival workflow fired while
/// only the digest's `[Gmail]/All Mail` copy was local, moved THAT copy (which on
/// Gmail just adds the Medium label), and the server kept it in the Inbox — the
/// INBOX copy then synced down and was re-inboxed.
final class GmailInboxStripTests: XCTestCase {

    private let gmail: Set<String> = ["IMAP4REV1", "UIDPLUS", "MOVE", "X-GM-EXT-1"]
    private let dovecot: Set<String> = ["IMAP4REV1", "UIDPLUS", "MOVE"]

    func test_moveFromAllMail_stripsInboxLabel() {
        XCTAssertEqual(IMAPClient.gmailInboxStrip(uidSet: "41,42", sourceFolder: "[Gmail]/All Mail",
                                                  destination: "Medium", capabilities: gmail),
                       #"UID STORE 41,42 -X-GM-LABELS (\Inbox)"#)
    }

    func test_moveFromAnotherLabel_stripsInboxLabel() {
        XCTAssertNotNil(IMAPClient.gmailInboxStrip(uidSet: "7", sourceFolder: "Receipts",
                                                   destination: "Chewy", capabilities: gmail))
    }

    func test_moveFromInbox_needsNoStrip() {
        // UID MOVE out of INBOX already drops the label; stripping first would
        // expunge the very UIDs the move then needs.
        XCTAssertNil(IMAPClient.gmailInboxStrip(uidSet: "7", sourceFolder: "INBOX",
                                                destination: "Medium", capabilities: gmail))
        XCTAssertNil(IMAPClient.gmailInboxStrip(uidSet: "7", sourceFolder: "inbox",
                                                destination: "Medium", capabilities: gmail))
    }

    func test_moveIntoInbox_neverStrips() {
        // Undo of a move, Not Spam: the destination IS the Inbox.
        XCTAssertNil(IMAPClient.gmailInboxStrip(uidSet: "7", sourceFolder: "Medium",
                                                destination: "INBOX", capabilities: gmail))
    }

    func test_nonGmailServer_neverStrips() {
        XCTAssertNil(IMAPClient.gmailInboxStrip(uidSet: "7", sourceFolder: "Archive",
                                                destination: "Medium", capabilities: dovecot))
    }

    func test_capabilityParse_recognisesGmail() {
        let caps = IMAPClient.capabilities(fromLines: [
            "* CAPABILITY IMAP4rev1 UNSELECT IDLE NAMESPACE QUOTA ID XLIST CHILDREN X-GM-EXT-1 UIDPLUS MOVE",
            "A1 OK Thats all she wrote!",
        ])
        XCTAssertNotNil(IMAPClient.gmailInboxStrip(uidSet: "1", sourceFolder: "[Gmail]/All Mail",
                                                   destination: "Medium", capabilities: caps))
    }
}
