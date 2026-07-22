import XCTest
@testable import Vireo

/// The stale-inbox field find (2026-07-22): a phone-deleted message kept its
/// `inbox` tag for half an hour because the hygiene pass only ran on changed
/// reindexes and swallowed write failures, and the failed Not Spam op said
/// nothing. These pin the fix's pure pieces: the hygiene detection query's
/// exclusion-lifting, and the never-silent notice channel.
@MainActor
final class RetagNoticeTests: XCTestCase {

    // MARK: - hygiene detection query

    func test_staleInboxQuery_liftsSpamAndDeletedExclusions() {
        let q = SpamPipeline.staleInboxQuery(inboxClause: "folder:\"work/INBOX\"")
        // A server-trashed file with a stale inbox tag is EXACTLY the target —
        // notmuch's exclude_tags (spam, deleted) must not hide it from the count.
        XCTAssertTrue(q.contains("(tag:spam or not tag:spam)"))
        XCTAssertTrue(q.contains("(tag:deleted or not tag:deleted)"))
        XCTAssertTrue(q.hasPrefix("tag:inbox and not (folder:\"work/INBOX\")"))
    }

    // MARK: - notice channel

    func test_showNotice_surfacesAndReplacesNewestWins() {
        let model = UndoModel()
        XCTAssertNil(model.notice)
        model.showNotice("first failure")
        let first = model.notice
        XCTAssertEqual(first?.text, "first failure")
        model.showNotice("second failure")
        XCTAssertEqual(model.notice?.text, "second failure")
        XCTAssertNotEqual(model.notice?.id, first?.id, "distinct id so the toast timer restarts")
    }

    func test_notice_isIndependentOfTheUndoStack() {
        let model = UndoModel()
        model.showNotice("nothing to apply")
        XCTAssertFalse(model.canUndo, "a failure notice records no undoable operation")
        XCTAssertNil(model.toast)
    }
}
