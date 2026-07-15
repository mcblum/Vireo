import XCTest
@testable import Vireo

/// "Not Spam" must be offered in EVERY spam context — the smart Spam view, an
/// account's junk-ROLE folder, or a group's common Junk view (field find
/// 2026-07-15: in the Gmail account's Spam FOLDER the menu offered "Mark as
/// Spam" instead, and rescue was impossible from there). And the rescue
/// selector must match SERVER-filed spam (Gmail's own filter), which carries
/// no local tag:spam and sits in no inbox folder.
final class SpamContextTests: XCTestCase {

    private let junk = ["acct/[Gmail]/Spam", "work/Junk"]

    // MARK: - isSpamContext

    func test_smartSpamViewIsSpamContext() {
        XCTAssertTrue(AppState.isSpamContext("spam", junkPaths: junk))
    }

    func test_junkRoleFolderIsSpamContext() {
        XCTAssertTrue(AppState.isSpamContext("folder:acct/[Gmail]/Spam", junkPaths: junk))
        XCTAssertTrue(AppState.isSpamContext("folder:work/Junk", junkPaths: junk))
    }

    func test_ordinaryFolderIsNot() {
        XCTAssertFalse(AppState.isSpamContext("folder:acct/INBOX", junkPaths: junk))
        XCTAssertFalse(AppState.isSpamContext("folder:acct/Receipts", junkPaths: junk))
    }

    func test_groupCommonJunkIsSpamContext() {
        XCTAssertTrue(AppState.isSpamContext("gfolder:Junk:Family", junkPaths: junk))
        XCTAssertFalse(AppState.isSpamContext("gfolder:Trash:Family", junkPaths: junk))
    }

    func test_smartViewsAndNilAreNot() {
        XCTAssertFalse(AppState.isSpamContext(nil, junkPaths: junk))
        XCTAssertFalse(AppState.isSpamContext("inbox", junkPaths: junk))
        XCTAssertFalse(AppState.isSpamContext("unread", junkPaths: junk))
        XCTAssertFalse(AppState.isSpamContext("saved:spamish", junkPaths: junk))
    }

    // MARK: - notSpamClause (the rescue selector's spam-side arm)

    func test_clauseNamesTagInboxAndJunkFolders() {
        let clause = AppState.notSpamClause(inboxClause: "folder:\"acct/INBOX\"", junkPaths: junk)
        XCTAssertEqual(clause,
            "(tag:spam or (folder:\"acct/INBOX\") or folder:\"acct/[Gmail]/Spam\" or folder:\"work/Junk\")")
    }

    func test_clauseWithoutInboxStillCoversJunkFolders() {
        let clause = AppState.notSpamClause(inboxClause: "", junkPaths: ["acct/[Gmail]/Spam"])
        XCTAssertEqual(clause, "(tag:spam or folder:\"acct/[Gmail]/Spam\")")
    }

    func test_clauseDegradesToTagOnlyWithNothingResolved() {
        XCTAssertEqual(AppState.notSpamClause(inboxClause: "", junkPaths: []), "(tag:spam)")
    }
}
