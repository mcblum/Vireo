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
        XCTAssertTrue(QueryBuilder.isSpamContext("spam", junkPaths: junk))
    }

    func test_junkRoleFolderIsSpamContext() {
        XCTAssertTrue(QueryBuilder.isSpamContext("folder:acct/[Gmail]/Spam", junkPaths: junk))
        XCTAssertTrue(QueryBuilder.isSpamContext("folder:work/Junk", junkPaths: junk))
    }

    func test_ordinaryFolderIsNot() {
        XCTAssertFalse(QueryBuilder.isSpamContext("folder:acct/INBOX", junkPaths: junk))
        XCTAssertFalse(QueryBuilder.isSpamContext("folder:acct/Receipts", junkPaths: junk))
    }

    func test_groupCommonJunkIsSpamContext() {
        XCTAssertTrue(QueryBuilder.isSpamContext("gfolder:Junk:Family", junkPaths: junk))
        XCTAssertFalse(QueryBuilder.isSpamContext("gfolder:Trash:Family", junkPaths: junk))
    }

    func test_smartViewsAndNilAreNot() {
        XCTAssertFalse(QueryBuilder.isSpamContext(nil, junkPaths: junk))
        XCTAssertFalse(QueryBuilder.isSpamContext("inbox", junkPaths: junk))
        XCTAssertFalse(QueryBuilder.isSpamContext("unread", junkPaths: junk))
        XCTAssertFalse(QueryBuilder.isSpamContext("saved:spamish", junkPaths: junk))
    }

    // MARK: - notSpamClause (the rescue selector's spam-side arm)

    func test_clauseNamesTagInboxAndJunkFolders() {
        let clause = QueryBuilder.notSpamClause(inboxClause: "folder:\"acct/INBOX\"", junkPaths: junk)
        XCTAssertEqual(clause,
            "(tag:spam or (folder:\"acct/INBOX\") or folder:\"acct/[Gmail]/Spam\" or folder:\"work/Junk\")")
    }

    func test_clauseWithoutInboxStillCoversJunkFolders() {
        let clause = QueryBuilder.notSpamClause(inboxClause: "", junkPaths: ["acct/[Gmail]/Spam"])
        XCTAssertEqual(clause, "(tag:spam or folder:\"acct/[Gmail]/Spam\")")
    }

    func test_clauseDegradesToTagOnlyWithNothingResolved() {
        XCTAssertEqual(QueryBuilder.notSpamClause(inboxClause: "", junkPaths: []), "(tag:spam)")
    }
}
