import XCTest
@testable import Vireo

/// 0.0.74 — deriving a message's labels from its maildir files.
///
/// This is the derivation the reader chips, the MessageActions oracle, the
/// last-copy gate and the MCP tools all share, so it is pinned once here.
/// Paths are built against the overridden maildir root so nothing touches a
/// real store.
final class MessageFoldersTests: XCTestCase {

    private var root: String { MbsyncConfig.maildirRoot }

    override func setUp() {
        super.setUp()
        MbsyncConfig.maildirRootOverride = FileManager.default.temporaryDirectory
            .appendingPathComponent("vireo-labels-\(UUID().uuidString)").path
    }

    override func tearDown() {
        MbsyncConfig.maildirRootOverride = nil
        super.tearDown()
    }

    private func file(_ relative: String, name: String = "123.host:2,S") -> String {
        "\(root)/\(relative)/cur/\(name)"
    }

    private func folders(_ paths: [String], account: String = "acct") -> [MailFolder] {
        paths.map { MailFolder.classify(accountMaildir: account, relativePath: $0) }
    }

    // MARK: - Locations

    func test_locationsResolveAccountAndFolder() {
        let found = MessageFolders.locations(files: [file("acct/INBOX"), file("acct/Work/Clients")])
        XCTAssertEqual(found.map(\.folder), ["INBOX", "Work/Clients"])
        XCTAssertEqual(found.map(\.accountMaildir), ["acct", "acct"])
    }

    /// A vault hardlink is a BACKUP, not a mailbox the message lives in —
    /// counting it would make the last-copy gate think a message is safe when
    /// its only real copy is about to be expunged.
    func test_vaultCopiesAreNotLocations() {
        let files = [file("acct/Work"), file("Vault/acct/Work")]
        XCTAssertEqual(MessageFolders.locationCount(files: files), 1)
    }

    func test_duplicateFilesInOneFolderCountOnce() {
        let files = [file("acct/Work", name: "1.host:2,S"), file("acct/Work", name: "2.host:2,S")]
        XCTAssertEqual(MessageFolders.locationCount(files: files), 1)
    }

    func test_foreignPathsAreIgnored() {
        XCTAssertEqual(MessageFolders.locationCount(files: ["/somewhere/else/cur/1"]), 0)
    }

    // MARK: - Labels

    /// Role folders are where mail LIVES, not labels someone applied. Showing
    /// "Inbox" as a removable label would be a disguised delete.
    func test_roleFoldersAreNotLabels() {
        let all = folders(["INBOX", "Archive", "Sent", "Drafts", "Trash", "Junk", "Work"])
        let files = [file("acct/INBOX"), file("acct/Archive"), file("acct/Work")]
        XCTAssertEqual(MessageFolders.labels(files: files, folders: all).map(\.relativePath), ["Work"])
    }

    func test_gmailAllMailIsNotALabel() {
        let all = folders(["[Gmail]/All Mail", "Medium"])
        let files = [file("acct/[Gmail]/All Mail"), file("acct/Medium")]
        XCTAssertEqual(MessageFolders.labels(files: files, folders: all).map(\.relativePath), ["Medium"])
    }

    func test_nestedLabelsAreReported() {
        let all = folders(["INBOX", "Work", "Work/Clients"])
        let files = [file("acct/INBOX"), file("acct/Work/Clients")]
        XCTAssertEqual(MessageFolders.labels(files: files, folders: all).map(\.relativePath),
                       ["Work/Clients"])
    }

    func test_labelsFollowTheCallersFolderOrder() {
        let all = folders(["Zebra", "Apple"])         // the sidebar's order, not alphabetical
        let files = [file("acct/Apple"), file("acct/Zebra")]
        XCTAssertEqual(MessageFolders.labels(files: files, folders: all).map(\.relativePath),
                       ["Zebra", "Apple"])
    }

    func test_aFolderFromAnotherAccountIsNotThisMessagesLabel() {
        let all = folders(["Work"], account: "other")
        XCTAssertTrue(MessageFolders.labels(files: [file("acct/Work")], folders: all).isEmpty)
    }

    // MARK: - Overlay application

    func test_overlayAddsAndRemoves() {
        let all = folders(["Work", "Personal"])
        let derived = MessageFolders.labels(files: [file("acct/Work")], folders: all)
        let shown = MessageFolders.applying(derived, adds: ["Personal"], removes: ["Work"], folders: all)
        XCTAssertEqual(shown.map(\.relativePath), ["Personal"])
    }

    func test_overlayCannotConjureARoleFolder() {
        let all = folders(["INBOX", "Work"])
        let shown = MessageFolders.applying([], adds: ["INBOX"], removes: [], folders: all)
        XCTAssertTrue(shown.isEmpty, "a role folder is never a label, even optimistically")
    }
}
