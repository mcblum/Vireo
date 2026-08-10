import XCTest
@testable import Vireo

/// The `$Junk` / `$NotJunk` stamp on a spam move (0.0.57). IMAP has no standard
/// "report spam" verb — the folder move is the whole report on Gmail, but
/// Dovecot's antispam plugin, Fastmail, Zimbra, and Proton Bridge read these
/// RFC 5788 keywords instead. The wire strings are pinned here because a live
/// assertion needs a server that permits custom keywords (`PERMANENTFLAGS \*`),
/// which the unit suite deliberately has no access to — the Docker Dovecot
/// fixture covers the round trip.
final class IMAPJunkKeywordTests: XCTestCase {

    // MARK: - The keyword pair

    func test_keywords_areMutuallyExclusive() {
        XCTAssertEqual(IMAPClient.JunkKeyword.junk.setFlag, "$Junk")
        XCTAssertEqual(IMAPClient.JunkKeyword.junk.clearFlag, "$NotJunk")
        XCTAssertEqual(IMAPClient.JunkKeyword.notJunk.setFlag, "$NotJunk")
        XCTAssertEqual(IMAPClient.JunkKeyword.notJunk.clearFlag, "$Junk")
    }

    // MARK: - The STORE commands

    func test_junkStamp_clearsOppositeThenSets() {
        let commands = IMAPClient.junkStoreCommands(uidSet: "17", keyword: .junk)
        XCTAssertEqual(commands, ["UID STORE 17 -FLAGS.SILENT ($NotJunk)",
                                  "UID STORE 17 +FLAGS.SILENT ($Junk)"],
                       "order matters: a message carrying BOTH keywords reads as a "
                       + "contradiction to the server's filter")
    }

    func test_notJunkStamp_isTheMirrorImage() {
        XCTAssertEqual(IMAPClient.junkStoreCommands(uidSet: "17", keyword: .notJunk),
                       ["UID STORE 17 -FLAGS.SILENT ($Junk)",
                        "UID STORE 17 +FLAGS.SILENT ($NotJunk)"])
    }

    func test_stamp_appliesToTheWholeUIDSet() {
        // `moveLocations` batches a folder's UIDs into one comma set — the stamp
        // must cover the batch, not just its first message.
        let commands = IMAPClient.junkStoreCommands(uidSet: "3,9,14", keyword: .junk)
        XCTAssertTrue(commands.allSatisfy { $0.contains("UID STORE 3,9,14 ") },
                      "every command must target the full set: \(commands)")
    }

    // MARK: - Capability detection (what makes a live check conclusive)

    func test_permanentFlags_starMeansCustomKeywordsAllowed() {
        let response = [
            #"* FLAGS (\Answered \Flagged \Deleted \Seen \Draft)"#,
            #"* OK [PERMANENTFLAGS (\Answered \Flagged \Deleted \Seen \Draft \*)] Limited"#,
            "A1 OK [READ-WRITE] Select completed",
        ]
        XCTAssertTrue(IMAPClient.permitsCustomKeywords(response))
    }

    func test_permanentFlags_withoutStarMeansTheKeywordWontPersist() {
        // The case a live "mark as spam" cannot distinguish on its own: some
        // servers answer OK to the STORE and silently drop the keyword.
        let response = [
            #"* OK [PERMANENTFLAGS (\Answered \Flagged \Deleted \Seen \Draft)] Limited"#,
            "A1 OK [READ-WRITE] Select completed",
        ]
        XCTAssertFalse(IMAPClient.permitsCustomKeywords(response))
    }

    func test_permanentFlags_starOutsideTheListDoesNotCount() {
        // A '\*' in trailing commentary is not a capability statement.
        XCTAssertFalse(IMAPClient.permitsCustomKeywords(
            [#"* OK [PERMANENTFLAGS (\Seen)] use \* for nothing"#]))
    }

    func test_permanentFlags_absentOrGarbage_readsAsNotPermitted() {
        XCTAssertFalse(IMAPClient.permitsCustomKeywords([]))
        XCTAssertFalse(IMAPClient.permitsCustomKeywords(["A1 OK Select completed"]))
        XCTAssertFalse(IMAPClient.permitsCustomKeywords(["* OK [PERMANENTFLAGS (\\Seen"]),
                       "unterminated list must not crash or guess")
    }

    func test_stamp_usesSilentVariant() {
        // .SILENT suppresses the untagged FETCH the server would otherwise emit
        // for each flag change — noise the response reader has no use for, and a
        // real cost on a large batch.
        for keyword in [IMAPClient.JunkKeyword.junk, .notJunk] {
            for command in IMAPClient.junkStoreCommands(uidSet: "1", keyword: keyword) {
                XCTAssertTrue(command.contains("FLAGS.SILENT"), command)
            }
        }
    }
}
