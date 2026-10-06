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
        XCTAssertTrue(QueryBuilder.isSpamContext(SidebarRoute(rawString: "spam"), junkPaths: junk))
    }

    func test_junkRoleFolderIsSpamContext() {
        XCTAssertTrue(QueryBuilder.isSpamContext(SidebarRoute(rawString: "folder:acct/[Gmail]/Spam"), junkPaths: junk))
        XCTAssertTrue(QueryBuilder.isSpamContext(SidebarRoute(rawString: "folder:work/Junk"), junkPaths: junk))
    }

    func test_ordinaryFolderIsNot() {
        XCTAssertFalse(QueryBuilder.isSpamContext(SidebarRoute(rawString: "folder:acct/INBOX"), junkPaths: junk))
        XCTAssertFalse(QueryBuilder.isSpamContext(SidebarRoute(rawString: "folder:acct/Receipts"), junkPaths: junk))
    }

    func test_groupCommonJunkIsSpamContext() {
        XCTAssertTrue(QueryBuilder.isSpamContext(SidebarRoute(rawString: "gfolder:Junk:Family"), junkPaths: junk))
        XCTAssertFalse(QueryBuilder.isSpamContext(SidebarRoute(rawString: "gfolder:Trash:Family"), junkPaths: junk))
    }

    func test_smartViewsAndNilAreNot() {
        XCTAssertFalse(QueryBuilder.isSpamContext(nil, junkPaths: junk))
        XCTAssertFalse(QueryBuilder.isSpamContext(SidebarRoute(rawString: "inbox"), junkPaths: junk))
        XCTAssertFalse(QueryBuilder.isSpamContext(SidebarRoute(rawString: "unread"), junkPaths: junk))
        XCTAssertFalse(QueryBuilder.isSpamContext(SidebarRoute(rawString: "saved:spamish"), junkPaths: junk))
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

    // MARK: - external deletes (owner ruling 2026-07-22: teach, don't resurrect)

    /// A phone-deleted message (server Trash, no `deleted` tag) must be FOUND by
    /// the thread-level not-spam so the decision teaches…
    func test_clauseAlsoCoversTrashFolders() {
        let clause = QueryBuilder.notSpamClause(inboxClause: "folder:\"acct/INBOX\"",
                                                junkPaths: ["acct/Junk"], trashPaths: ["acct/Trash"])
        XCTAssertEqual(clause,
            "(tag:spam or (folder:\"acct/INBOX\") or folder:\"acct/Junk\" or folder:\"acct/Trash\")")
    }

    /// …while the restore side must EXCLUDE trash-located copies, so the same
    /// decision never resurrects mail another client buried.
    func test_excludingTrashLocated_scopesOutTrashFolders() {
        XCTAssertEqual(
            TriageEngine.excludingTrashLocated("thread:x and not tag:deleted",
                                               trashPaths: ["acct/Trash", "gmail/[Gmail]/Trash"]),
            "(thread:x and not tag:deleted) and not (folder:\"acct/Trash\" or folder:\"gmail/[Gmail]/Trash\")")
    }

    func test_excludingTrashLocated_isIdentityWithoutTrashFolders() {
        XCTAssertEqual(TriageEngine.excludingTrashLocated("thread:x", trashPaths: []), "thread:x")
    }
}
