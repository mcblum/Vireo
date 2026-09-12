import XCTest
@testable import Vireo

/// 0.0.74 — drag-reorder over a NESTED folder list: siblings only, subtrees
/// move as a block, and re-parenting is never a drag.
final class FolderOrderingTests: XCTestCase {

    private func folders(_ paths: [String]) -> [MailFolder] {
        paths.map { MailFolder.classify(accountMaildir: "acct", relativePath: $0) }
    }

    // MARK: - Top-level reordering

    func test_movesATopLevelFolderAmongItsPeers() {
        let all = folders(["Alpha", "Bravo", "Charlie"])
        XCTAssertEqual(FolderOrdering.reorder(all, movingPath: "Charlie", toSiblingIndex: 0),
                       ["Charlie", "Alpha", "Bravo"])
    }

    /// SwiftUI's insertion index counts the moved row while it is still in
    /// place, so a downward move overshoots by one.
    func test_downwardMoveCorrectsForTheMovedRow() {
        let all = folders(["Alpha", "Bravo", "Charlie"])
        XCTAssertEqual(FolderOrdering.reorder(all, movingPath: "Alpha", toSiblingIndex: 2),
                       ["Bravo", "Alpha", "Charlie"])
    }

    func test_movingToItsOwnPositionIsRefused() {
        let all = folders(["Alpha", "Bravo"])
        XCTAssertNil(FolderOrdering.reorder(all, movingPath: "Alpha", toSiblingIndex: 0))
    }

    func test_unknownFolderIsRefused() {
        XCTAssertNil(FolderOrdering.reorder(folders(["Alpha"]), movingPath: "Ghost", toSiblingIndex: 0))
    }

    // MARK: - Subtrees move as a block

    func test_movedParentCarriesItsSubtree() {
        let all = folders(["Alpha", "Work", "Work/Clients", "Work/Clients/Acme", "Zulu"])
        let order = FolderOrdering.reorder(all, movingPath: "Work", toSiblingIndex: 0)
        XCTAssertEqual(order, ["Work", "Work/Clients", "Work/Clients/Acme", "Alpha", "Zulu"])
    }

    func test_reorderingChildrenLeavesTheParentAlone() {
        let all = folders(["Work", "Work/Apple", "Work/Zebra", "Other"])
        let order = FolderOrdering.reorder(all, movingPath: "Work/Zebra", toSiblingIndex: 0)
        XCTAssertEqual(order, ["Work", "Work/Zebra", "Work/Apple", "Other"])
    }

    /// A child's index is within its OWN sibling group — sibling indices in
    /// different groups never interfere.
    func test_childIndicesAreScopedToTheirGroup() {
        let all = folders(["A", "A/one", "A/two", "B", "B/one", "B/two"])
        let order = FolderOrdering.reorder(all, movingPath: "B/two", toSiblingIndex: 0)
        XCTAssertEqual(order, ["A", "A/one", "A/two", "B", "B/two", "B/one"])
    }

    // MARK: - Re-parenting is refused

    func test_canReorderOnlyAmongSiblings() {
        let all = folders(["Work", "Work/Clients", "Personal"])
        XCTAssertTrue(FolderOrdering.canReorder(all, movingPath: "Work", ontoPath: "Personal"))
        XCTAssertFalse(FolderOrdering.canReorder(all, movingPath: "Work/Clients", ontoPath: "Personal"),
                       "that would be a server-side RENAME, not a reorder")
        XCTAssertFalse(FolderOrdering.canReorder(all, movingPath: "Work", ontoPath: "Work/Clients"),
                       "never onto its own descendant")
        XCTAssertFalse(FolderOrdering.canReorder(all, movingPath: "Work", ontoPath: "Work"))
    }

    // MARK: - Confirm copy

    func test_deleteConfirmNamesSubLabels() {
        XCTAssertTrue(SidebarDeleteCopy.deleteMessage(count: 3, subfolders: 2)
            .contains("its 2 subfolders and everything in them"))
        XCTAssertTrue(SidebarDeleteCopy.deleteMessage(count: 1, subfolders: 1)
            .contains("its 1 subfolder and everything in them"))
        // A leaf folder keeps the original, unchanged wording.
        XCTAssertEqual(SidebarDeleteCopy.deleteMessage(count: 4, subfolders: 0),
                       "This removes the folder and its 4 messages from the server and this Mac. This can't be undone.")
    }
}
