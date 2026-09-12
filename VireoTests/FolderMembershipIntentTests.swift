import XCTest
@testable import Vireo

/// 0.0.74 — the label verbs on the op queue: what cancels, what batches, what
/// parks, and what the wire actually says. Hermetic via
/// `supportDirectoryOverride` (the parking test persists `move-retries.json`).
@MainActor
final class FolderMembershipIntentTests: XCTestCase {

    private var tempSupport: URL!

    override func setUp() {
        super.setUp()
        tempSupport = FileManager.default.temporaryDirectory
            .appendingPathComponent("vireo-label-intent-\(UUID().uuidString)")
        BundledTools.supportDirectoryOverride = tempSupport
    }

    override func tearDown() {
        BundledTools.supportDirectoryOverride = nil
        if let tempSupport { try? FileManager.default.removeItem(at: tempSupport) }
        super.tearDown()
    }

    private func add(_ mid: String, _ folder: String, acct: String = "work") -> MailIntent {
        MailIntent(accountMaildir: acct, messageID: mid, sourceFolder: "INBOX",
                   kind: .addToFolder(folder: folder))
    }
    private func remove(_ mid: String, _ folder: String, acct: String = "work") -> MailIntent {
        MailIntent(accountMaildir: acct, messageID: mid, sourceFolder: folder,
                   kind: .removeFromFolder(folder: folder))
    }

    // MARK: - Inverses

    func test_addThenRemoveSameLabelCancels() {
        XCTAssertTrue(add("m1", "Work").isInverse(of: remove("m1", "Work")))
        XCTAssertTrue(remove("m1", "Work").isInverse(of: add("m1", "Work")))
    }

    func test_inverseIsCaseInsensitiveOnTheFolder() {
        XCTAssertTrue(add("m1", "Work").isInverse(of: remove("m1", "work")))
    }

    /// Different labels are independent — both must execute.
    func test_differentLabelsAreNotInverses() {
        XCTAssertFalse(add("m1", "Work").isInverse(of: remove("m1", "Personal")))
    }

    func test_inverseStillRequiresSameMessageAndAccount() {
        XCTAssertFalse(add("m1", "Work").isInverse(of: remove("m2", "Work")))
        XCTAssertFalse(add("m1", "Work").isInverse(of: remove("m1", "Work", acct: "home")))
    }

    /// A move RELOCATES the message; a label removal deletes one of its copies.
    /// They are not opposites and must never cancel each other out.
    func test_moveIsNotTheInverseOfALabelRemoval() {
        let move = MailIntent(accountMaildir: "work", messageID: "m1",
                              sourceFolder: "INBOX", kind: .moveTo(folder: "Work"))
        XCTAssertFalse(move.isInverse(of: remove("m1", "Work")))
        XCTAssertFalse(remove("m1", "Work").isInverse(of: move))
    }

    // MARK: - Batching

    /// A move and a label-add to the same destination are different IMAP verbs
    /// (MOVE vs COPY) and the executor issues ONE command per batch — so they
    /// must never share a batch key.
    func test_moveAndLabelToSameFolderDoNotShareABatch() {
        let move = MailIntent(accountMaildir: "work", messageID: "m1",
                              sourceFolder: "INBOX", kind: .moveTo(folder: "Work"))
        XCTAssertNotEqual(move.batchKey, add("m1", "Work").batchKey)
    }

    func test_addAndRemoveDoNotShareABatch() {
        XCTAssertNotEqual(add("m1", "Work").batchKey, remove("m1", "Work").batchKey)
    }

    func test_sameVerbSameFolderSameAccountBatchesTogether() {
        XCTAssertEqual(add("m1", "Work").batchKey, add("m2", "Work").batchKey)
        XCTAssertNotEqual(add("m1", "Work").batchKey, add("m2", "Work", acct: "home").batchKey)
    }

    // MARK: - Retry parking

    /// Both label verbs owe a folder something — an arrival or an expunge — so
    /// both park in MoveRetryStore and re-fire after their account syncs OK.
    /// Both are idempotent, so the existing caps apply unchanged.
    func test_bothLabelVerbsParkAndRetry() {
        let store = MoveRetryStore()       // hermetic: supportDirectoryOverride is a temp dir
        let intents = [add("m1", "Work"), remove("m2", "Work")]
        XCTAssertEqual(add("m1", "Work").owedFolder, "Work")
        XCTAssertEqual(remove("m2", "Work").owedFolder, "Work")
        XCTAssertTrue(store.park(intents).isEmpty, "first failure parks, it doesn't give up")
        XCTAssertEqual(store.entries.count, 2)
        store.clear(intents)
        XCTAssertTrue(store.entries.isEmpty)
    }

    func test_executionResolvedKindsStillNeverPark() {
        let trash = MailIntent(accountMaildir: "work", messageID: "m1",
                               sourceFolder: "INBOX", kind: .trash)
        XCTAssertNil(trash.owedFolder)
    }

    /// A banner must name the verb that failed — "Move failed" over a label
    /// would describe an outcome that never happened.
    func test_failureNounNamesTheVerb() {
        XCTAssertEqual(add("m1", "Work").failureNoun, "filing")
        XCTAssertEqual(remove("m1", "Work").failureNoun, "removal")
        XCTAssertEqual(MailIntent(accountMaildir: "w", messageID: "m", sourceFolder: "INBOX",
                                  kind: .moveTo(folder: "X")).failureNoun, "move")
    }

    // MARK: - Codable (parked across relaunches)

    func test_labelIntentsRoundTripThroughJSON() throws {
        for intent in [add("m1", "Work/Clients"), remove("m2", "Work/Clients")] {
            let data = try JSONEncoder().encode(intent)
            XCTAssertEqual(try JSONDecoder().decode(MailIntent.self, from: data), intent)
        }
    }

    // MARK: - The wire

    func test_labelRemoveIssuesUIDExpungeNotBareExpunge() {
        let commands = IMAPClient.folderRemoveCommands(uidSet: "5,9")
        XCTAssertEqual(commands, ["UID STORE 5,9 +FLAGS (\\Deleted)", "UID EXPUNGE 5,9"])
        // A bare EXPUNGE would also destroy every OTHER \Deleted message in
        // that mailbox — someone else's mail, for our operation.
        XCTAssertFalse(commands.contains("EXPUNGE"))
    }

    func test_capabilityParseFindsUIDPLUS() {
        let caps = IMAPClient.capabilities(fromLines: [
            "* CAPABILITY IMAP4rev1 UIDPLUS MOVE LITERAL+",
            "t1 OK CAPABILITY completed",
        ])
        XCTAssertTrue(caps.contains("UIDPLUS"))
        XCTAssertTrue(caps.contains("MOVE"))
        XCTAssertFalse(caps.contains("CAPABILITY"))
    }

    func test_capabilityParseIsCaseInsensitiveAndToleratesNoise() {
        XCTAssertTrue(IMAPClient.capabilities(fromLines: ["* capability imap4rev1 uidplus"])
            .contains("UIDPLUS"))
        XCTAssertTrue(IMAPClient.capabilities(fromLines: ["t1 OK done"]).isEmpty)
    }

    // MARK: - The last-copy rescue (0.0.74)

    /// Removing a label never destroys mail. When the label holds the only
    /// copy, TriageEngine enqueues a `.moveTo` the archive instead of a
    /// `.removeFromFolder`, so the op that reaches the server is the ordinary,
    /// well-tested move — and `.removeFromFolder` can therefore never be the thing
    /// that deletes a message.
    func test_rescuedRemovalIsAnOrdinaryMove() {
        let rescued = MailIntent(accountMaildir: "work", messageID: "m1",
                                 sourceFolder: "Receipts", kind: .moveTo(folder: "Archive"))
        XCTAssertEqual(rescued.owedFolder, "Archive")
        XCTAssertEqual(rescued.failureNoun, "move")
        // It batches with other moves to the same place, not with label ops.
        XCTAssertEqual(rescued.batchKey, "work|move→Archive")
    }

    /// The undo of a rescued removal is a move BACK into the label — not an
    /// addToFolder, which would leave a stray copy behind in the archive.
    func test_rescuedRemovalUndoesAsAMoveBack() {
        let moves = UndoableOperation.moveBacks(
            locations: [.init(accountMaildir: "work", sourceFolder: "Receipts", messageID: "m1")]
        ) { _ in "Archive" }
        XCTAssertEqual(moves.count, 1)
        XCTAssertEqual(moves.first?.from, "Archive", "where the message is now")
        XCTAssertEqual(moves.first?.to, "Receipts", "back into the label")

        let op = UndoableOperation(id: UUID(), kind: .removeFromFolder, messageIDs: ["m1"],
                                   moves: moves, unreadMessageIDs: [],
                                   destinationName: "Receipts")
        XCTAssertEqual(op.toastTitle, "Removed from Receipts · moved to Archive",
                       "ops never end in silence — say where it went")
    }

    /// A plain removal (the message had other copies) has no moves, so the
    /// toast stays simple and the inverse is an addToFolder.
    func test_plainRemovalToastNamesOnlyTheFolder() {
        let op = UndoableOperation(id: UUID(), kind: .removeFromFolder, messageIDs: ["m1"],
                                   moves: [], unreadMessageIDs: [],
                                   destinationName: "Receipts",
                                   folderChanges: [.init(accountMaildir: "work", folder: "Receipts",
                                                        messageIDs: ["m1"])])
        XCTAssertEqual(op.toastTitle, "Removed from Receipts")
    }

    func test_addToFolderToastNamesTheFolder() {
        let op = UndoableOperation(id: UUID(), kind: .addToFolder, messageIDs: ["m1"],
                                   moves: [], unreadMessageIDs: [], destinationName: "Work")
        XCTAssertEqual(op.toastTitle, "Added to Work")
    }

    // MARK: - Rename follow-through

    func test_labelIntentsFollowARename() {
        XCTAssertEqual(add("m1", "Work/Clients").rekeyed(from: "Work", to: "Projects")?.kind,
                       .addToFolder(folder: "Projects/Clients"))
        XCTAssertEqual(remove("m1", "Work/Clients").rekeyed(from: "Work", to: "Projects")?.kind,
                       .removeFromFolder(folder: "Projects/Clients"))
    }
}
