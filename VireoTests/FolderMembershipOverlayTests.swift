import XCTest
@testable import Vireo

/// 0.0.74 — the L0 overlay that makes a label change instant.
///
/// The contract it has to keep: show the user's gesture at once, and get out
/// of the way the moment real truth agrees. A chip the user can't get rid of
/// is worse than a chip that arrives a beat late.
@MainActor
final class FolderMembershipOverlayTests: XCTestCase {

    private func folder(_ path: String) -> MailFolder {
        MailFolder.classify(accountMaildir: "acct", relativePath: path)
    }

    // MARK: - Writes

    func test_addThenRemoveOfTheSameLabelLeavesNothingPending() {
        let overlay = FolderMembershipOverlay()
        overlay.add(messageIDs: ["m1"], folder: folder("Work"))
        XCTAssertEqual(overlay.adds(for: "m1"), ["Work"])
        overlay.remove(messageIDs: ["m1"], folder: folder("Work"))
        XCTAssertTrue(overlay.adds(for: "m1").isEmpty, "the add is superseded, not stacked")
        XCTAssertEqual(overlay.removes(for: "m1"), ["Work"])
    }

    func test_independentLabelsAccumulate() {
        let overlay = FolderMembershipOverlay()
        overlay.add(messageIDs: ["m1"], folder: folder("Work"))
        overlay.add(messageIDs: ["m1"], folder: folder("Personal"))
        XCTAssertEqual(overlay.adds(for: "m1"), ["Work", "Personal"])
    }

    func test_appliesToEveryMessageInABatch() {
        let overlay = FolderMembershipOverlay()
        overlay.add(messageIDs: ["m1", "m2"], folder: folder("Work"))
        XCTAssertEqual(overlay.adds(for: "m1"), ["Work"])
        XCTAssertEqual(overlay.adds(for: "m2"), ["Work"])
    }

    // MARK: - Rollback (undo, or a batch the executor gave up on)

    func test_rollbackDropsOnlyWhatThoseIntentsClaimed() {
        let overlay = FolderMembershipOverlay()
        overlay.add(messageIDs: ["m1"], folder: folder("Work"))
        overlay.add(messageIDs: ["m1"], folder: folder("Personal"))
        overlay.rollback([MailIntent(accountMaildir: "acct", messageID: "m1",
                                     sourceFolder: "INBOX", kind: .addToFolder(folder: "Work"))])
        XCTAssertEqual(overlay.adds(for: "m1"), ["Personal"], "the unrelated pending add survives")
    }

    func test_rollbackOfARemovalRestoresTheChip() {
        let overlay = FolderMembershipOverlay()
        overlay.remove(messageIDs: ["m1"], folder: folder("Work"))
        overlay.rollback([MailIntent(accountMaildir: "acct", messageID: "m1",
                                     sourceFolder: "Work", kind: .removeFromFolder(folder: "Work"))])
        XCTAssertTrue(overlay.removes(for: "m1").isEmpty)
        XCTAssertNil(overlay.pending["m1"])
    }

    func test_rollbackIgnoresNonLabelIntents() {
        let overlay = FolderMembershipOverlay()
        overlay.add(messageIDs: ["m1"], folder: folder("Work"))
        overlay.rollback([MailIntent(accountMaildir: "acct", messageID: "m1",
                                     sourceFolder: "INBOX", kind: .trash)])
        XCTAssertEqual(overlay.adds(for: "m1"), ["Work"])
    }

    // MARK: - Settling

    func test_anAddSettlesAwayOnceTheFileReallyExists() {
        let overlay = FolderMembershipOverlay()
        overlay.add(messageIDs: ["m1"], folder: folder("Work"))
        overlay.settle(messageID: "m1", actualFolderPaths: ["Work"])
        XCTAssertNil(overlay.pending["m1"])
    }

    func test_anAddStaysPendingUntilTheFileArrives() {
        let overlay = FolderMembershipOverlay()
        overlay.add(messageIDs: ["m1"], folder: folder("Work"))
        overlay.settle(messageID: "m1", actualFolderPaths: [])
        XCTAssertEqual(overlay.adds(for: "m1"), ["Work"])
    }

    func test_aRemovalSettlesAwayOnceTheFileIsGone() {
        let overlay = FolderMembershipOverlay()
        overlay.remove(messageIDs: ["m1"], folder: folder("Work"))
        overlay.settle(messageID: "m1", actualFolderPaths: [])
        XCTAssertNil(overlay.pending["m1"])
    }

    func test_aRemovalStaysPendingWhileTheFileIsStillThere() {
        let overlay = FolderMembershipOverlay()
        overlay.remove(messageIDs: ["m1"], folder: folder("Work"))
        overlay.settle(messageID: "m1", actualFolderPaths: ["Work"])
        XCTAssertEqual(overlay.removes(for: "m1"), ["Work"])
    }

    /// Crash/stall insurance: an overlay that outlived its operation is a lie
    /// on screen.
    func test_staleEntriesAgeOut() {
        let overlay = FolderMembershipOverlay()
        overlay.add(messageIDs: ["m1"], folder: folder("Work"))
        overlay.settleAfterSync(now: Date().addingTimeInterval(FolderMembershipOverlay.maxAge + 1))
        XCTAssertTrue(overlay.pending.isEmpty)
    }

    func test_freshEntriesSurviveTheSweep() {
        let overlay = FolderMembershipOverlay()
        overlay.add(messageIDs: ["m1"], folder: folder("Work"))
        overlay.settleAfterSync()
        XCTAssertEqual(overlay.adds(for: "m1"), ["Work"])
    }

    // MARK: - What the reader shows

    func test_shownLabelsCombineFilesAndPendingChanges() {
        MbsyncConfig.maildirRootOverride = FileManager.default.temporaryDirectory
            .appendingPathComponent("vireo-overlay-\(UUID().uuidString)").path
        defer { MbsyncConfig.maildirRootOverride = nil }
        let root = MbsyncConfig.maildirRoot
        let all = ["INBOX", "Work", "Personal"].map {
            MailFolder.classify(accountMaildir: "acct", relativePath: $0)
        }
        let files = ["\(root)/acct/INBOX/cur/1.host:2,S", "\(root)/acct/Work/cur/1.host:2,S"]

        let overlay = FolderMembershipOverlay()
        XCTAssertEqual(overlay.labels(forMessageID: "m1", files: files, folders: all)
            .map(\.relativePath), ["Work"])

        overlay.add(messageIDs: ["m1"], folder: all[2])          // Personal
        overlay.remove(messageIDs: ["m1"], folder: all[1])       // Work
        XCTAssertEqual(overlay.labels(forMessageID: "m1", files: files, folders: all)
            .map(\.relativePath), ["Personal"])
    }
}
