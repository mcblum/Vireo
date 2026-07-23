import XCTest
@testable import Vireo

/// BACKUPS.md Phase A, Stage 2 — the pure selector `emptyFolder`/`deleteFolder`
/// use to resolve tombstone-worthy ids BEFORE the server call. IMAP-backed
/// behavior (the actual empty/delete + `publishPurge` wiring) needs a live
/// mailbox and is exercised by the Docker integration fixture, not the unit
/// suite — this pins the query-building contract in isolation.
final class FolderStorePurgatoryTests: XCTestCase {

    func test_unexcludedFolderSelector_namesBothExcludeTags() {
        let folder = MailFolder(accountMaildir: "acct", relativePath: "Trash",
                                display: "Trash", icon: "trash", common: .trash)
        let q = FolderStore.unexcludedFolderSelector(folder)
        XCTAssertTrue(q.contains("path:acct/Trash/**"))
        XCTAssertTrue(q.contains("tag:deleted or not tag:deleted"))
        XCTAssertTrue(q.contains("tag:spam or not tag:spam"))
    }

    func test_unexcludedFolderSelector_worksForAnyFolderNotJustTrash() {
        let folder = MailFolder(accountMaildir: "acct", relativePath: "Newsletters",
                                display: "Newsletters", icon: "tray", common: nil)
        let q = FolderStore.unexcludedFolderSelector(folder)
        XCTAssertTrue(q.contains("path:acct/Newsletters/**"))
    }
}
