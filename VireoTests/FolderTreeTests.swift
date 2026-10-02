import XCTest
@testable import Vireo

/// 0.0.74 — the pure tree the sidebar renders for Gmail labels / IMAP
/// sub-folders, including the synthetic parents an IMAP `\Noselect` container
/// leaves behind.
final class FolderTreeTests: XCTestCase {

    private func folders(_ paths: [String]) -> [MailFolder] {
        paths.map { MailFolder.classify(accountMaildir: "acct", relativePath: $0) }
    }

    private func titles(_ nodes: [FolderTreeNode]) -> [String] {
        FolderTree.flatten(nodes).map { "\(String(repeating: "-", count: $0.depth))\($0.title)" }
    }

    // MARK: - Shape

    func test_flatFoldersStayFlat() {
        let tree = FolderTree.build(folders(["INBOX", "Receipts", "Sent"]))
        XCTAssertEqual(tree.count, 3)
        XCTAssertTrue(tree.allSatisfy { $0.children.isEmpty && $0.depth == 0 })
    }

    func test_subLabelNestsUnderItsParent() {
        let tree = FolderTree.build(folders(["Work", "Work/Clients"]))
        XCTAssertEqual(tree.count, 1)
        XCTAssertEqual(tree[0].title, "Work")
        XCTAssertFalse(tree[0].isSynthetic)
        XCTAssertEqual(tree[0].children.map(\.title), ["Clients"])
        XCTAssertEqual(tree[0].children[0].depth, 1)
    }

    // MARK: - Synthetic parents

    /// An IMAP server may expose a `\Noselect` parent — a "Work" holding
    /// "Work/Clients" but no mail of its own. FolderScanner never emits it (no
    /// `cur/`), so the tree has to intern it or the child has nothing to nest
    /// under.
    func test_missingParentIsInternedAsSynthetic() {
        let tree = FolderTree.build(folders(["Work/Clients"]))
        XCTAssertEqual(tree.count, 1)
        let parent = tree[0]
        XCTAssertEqual(parent.title, "Work")
        XCTAssertTrue(parent.isSynthetic)
        XCTAssertNil(parent.folder)
        XCTAssertEqual(parent.relativePath, "Work")
        XCTAssertEqual(parent.id, "vfolder:acct/Work")
        XCTAssertEqual(parent.children.map(\.title), ["Clients"])
    }

    func test_deepMissingAncestorsAreAllInterned() {
        let tree = FolderTree.build(folders(["A/B/C"]))
        XCTAssertEqual(titles(tree), ["A", "-B", "--C"])
        XCTAssertTrue(tree[0].isSynthetic)
        XCTAssertTrue(tree[0].children[0].isSynthetic)
        XCTAssertFalse(tree[0].children[0].children[0].isSynthetic)
    }

    /// A child seen BEFORE its real parent must not leave the parent synthetic.
    func test_parentSeenAfterChildStillBecomesReal() {
        let tree = FolderTree.build(folders(["Work/Clients", "Work"]))
        XCTAssertEqual(tree.count, 1)
        XCTAssertFalse(tree[0].isSynthetic)
        XCTAssertEqual(tree[0].children.map(\.title), ["Clients"])
    }

    /// A real folder's own relativePath is authoritative: component paths have
    /// the Gmail container elided, so "[Gmail]/All Mail" must still address the
    /// real directory and not a non-existent "All Mail".
    func test_gmailFolderKeepsItsRealPathAndDoesNotNest() {
        let tree = FolderTree.build(folders(["[Gmail]/All Mail", "[Gmail]/Spam"]))
        XCTAssertEqual(tree.count, 2, "no synthetic [Gmail] row")
        XCTAssertTrue(tree.allSatisfy { !$0.isSynthetic && $0.children.isEmpty })
        XCTAssertEqual(Set(tree.map(\.relativePath)), ["[Gmail]/All Mail", "[Gmail]/Spam"])
        XCTAssertEqual(Set(tree.map(\.title)), ["All Mail", "Spam"])
        XCTAssertEqual(Set(tree.map(\.notmuchPath)),
                       ["acct/[Gmail]/All Mail", "acct/[Gmail]/Spam"])
    }

    /// Gmail's "[Gmail]/Spam" and a custom top-level "Spam" collide on display
    /// but are two different mailboxes — keyed by relativePath, they stay two.
    func test_foldersSharingADisplayNameStayDistinct() {
        let tree = FolderTree.build(folders(["[Gmail]/Spam", "Spam"]))
        XCTAssertEqual(tree.count, 2)
        XCTAssertEqual(Set(tree.map(\.relativePath)), ["[Gmail]/Spam", "Spam"])
    }

    // MARK: - Order

    func test_siblingOrderFollowsInputOrder() {
        let tree = FolderTree.build(folders(["Work", "Work/Zebra", "Work/Apple"]))
        XCTAssertEqual(tree[0].children.map(\.title), ["Zebra", "Apple"])
    }

    /// Building over COMPONENTS rather than over the flat order is what makes
    /// this self-repairing: a stale or corrupt persisted order can misorder
    /// SIBLINGS but can never orphan a folder from its parent.
    func test_scrambledInputStillNestsCorrectly() {
        let tree = FolderTree.build(folders(["Work/Clients/Acme", "Other", "Work", "Work/Clients"]))
        XCTAssertEqual(titles(tree), ["Work", "-Clients", "--Acme", "Other"])
    }

    func test_syntheticParentTakesThePositionOfItsFirstChild() {
        let tree = FolderTree.build(folders(["Alpha", "Work/Clients", "Zulu"]))
        XCTAssertEqual(tree.map(\.title), ["Alpha", "Work", "Zulu"])
    }

    // MARK: - Expansion

    func test_collapsedNodeDropsItsWholeSubtree() {
        let tree = FolderTree.build(folders(["Work", "Work/Clients", "Work/Clients/Acme", "Other"]))
        let collapsed = FolderTree.visibleRows(tree, expanded: [])
        XCTAssertEqual(collapsed.map(\.title), ["Work", "Other"])

        let workID = tree[0].id
        let oneLevel = FolderTree.visibleRows(tree, expanded: [workID])
        XCTAssertEqual(oneLevel.map(\.title), ["Work", "Clients", "Other"])

        let clientsID = tree[0].children[0].id
        let all = FolderTree.visibleRows(tree, expanded: [workID, clientsID])
        XCTAssertEqual(all.map(\.title), ["Work", "Clients", "Acme", "Other"])
    }

    // MARK: - Derived visibility

    /// hiddenFolders keeps ONE entry per folder, mirroring the server's LSUB —
    /// writing entries for descendants would be undone by the next
    /// reconcileSubscriptions (they are still subscribed server-side). So a
    /// hidden parent hides its subtree at render time instead.
    func test_hiddenParentHidesItsSubtree() {
        let tree = FolderTree.build(folders(["Work", "Work/Clients", "Work/Clients/Acme", "Other"]))
        let hidden = FolderVisibility.hidden(tree: tree, hiddenPaths: ["Work"])
        XCTAssertEqual(hidden, ["Work", "Work/Clients", "Work/Clients/Acme"])
        XCTAssertFalse(hidden.contains("Other"))
    }

    func test_hidingAChildLeavesTheParentVisible() {
        let tree = FolderTree.build(folders(["Work", "Work/Clients"]))
        let hidden = FolderVisibility.hidden(tree: tree, hiddenPaths: ["Work/Clients"])
        XCTAssertEqual(hidden, ["Work/Clients"])
    }

    func test_syntheticParentIsNeverItselfHidden() {
        let tree = FolderTree.build(folders(["Work/Clients"]))
        let hidden = FolderVisibility.hidden(tree: tree, hiddenPaths: ["Work"])
        XCTAssertTrue(hidden.isEmpty, "there is no subscription for a folder that does not exist")
    }

    // MARK: - Degenerate input

    func test_emptyInputIsEmptyTree() {
        XCTAssertTrue(FolderTree.build([]).isEmpty)
    }

    func test_duplicatePathsCollapseToOneNode() {
        let tree = FolderTree.build(folders(["Work", "Work"]))
        XCTAssertEqual(tree.count, 1)
    }

    // MARK: - Descendants (a collapsed parent stands in for the selection)

    func test_descendantsContainFindsDeepChildrenButNotSelf() {
        let tree = FolderTree.build(folders(["Work", "Work/Clients", "Work/Clients/Acme", "Home"]))
        let work = tree[0]
        let acme = work.children[0].children[0]
        XCTAssertTrue(work.descendantsContain(id: work.children[0].id))
        XCTAssertTrue(work.descendantsContain(id: acme.id))
        XCTAssertFalse(work.descendantsContain(id: work.id))
        XCTAssertFalse(work.descendantsContain(id: tree[1].id))
    }
}
