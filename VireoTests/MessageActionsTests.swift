import XCTest
@testable import Vireo

/// The message-action oracle (field find 2026-07-16): one place decides every
/// state-dependent label/verb, fed with LIVE state at menu-open time. The bugs
/// it pins: the reader body menu said "Mark as Read" on the message being read
/// (frozen load-time snapshot), and the shared sub-row menu offered
/// "Mark as Spam" inside the Spam folder (no rescue).
@MainActor
final class MessageActionsTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("message-actions-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        BundledTools.supportDirectoryOverride = tempRoot
    }

    override func tearDownWithError() throws {
        BundledTools.supportDirectoryOverride = nil
        try? FileManager.default.removeItem(at: tempRoot)
    }

    private func oracle(unread: Bool = false, flagged: Bool = false, draft: Bool = false,
                        spamContext: Bool = false, snoozed: Bool = false,
                        scope: MessageActions.Scope = .message, count: Int = 1) -> MessageActions {
        MessageActions(isUnread: unread, isFlagged: flagged, isDraft: draft,
                       inSpamContext: spamContext, inSnoozedContext: snoozed,
                       scope: scope, count: count)
    }

    // MARK: - Pure decisions

    func test_readToggle_previewsTheResult() {
        let unread = oracle(unread: true).readToggle
        XCTAssertEqual(unread.label, "Mark as Read")
        XCTAssertFalse(unread.markUnread)
        let read = oracle(unread: false).readToggle
        XCTAssertEqual(read.label, "Mark as Unread")
        XCTAssertTrue(read.markUnread)
    }

    func test_flagToggle_previewsTheResult() {
        XCTAssertEqual(oracle(flagged: true).flagToggle.label, "Unflag")
        XCTAssertFalse(oracle(flagged: true).flagToggle.flag)
        XCTAssertEqual(oracle().flagToggle.label, "Flag")
        XCTAssertTrue(oracle().flagToggle.flag)
    }

    func test_spamAction_rescuesInSpamContext() {
        let rescue = oracle(spamContext: true).spamAction
        XCTAssertTrue(rescue.isRescue)
        XCTAssertEqual(rescue.label, "Not Spam")
        let file = oracle().spamAction
        XCTAssertFalse(file.isRescue)
        XCTAssertEqual(file.label, "Mark as Spam")
    }

    func test_countAwareLabels_matchTheListWording() {
        let five = oracle(scope: .thread, count: 5)
        XCTAssertEqual(five.archiveLabel, "Archive 5")
        XCTAssertEqual(five.trashLabel, "Trash 5")
        XCTAssertEqual(five.moveLabel, "Move 5 to Folder")
        XCTAssertEqual(five.spamAction.label, "Mark 5 as Spam")
        XCTAssertEqual(oracle(spamContext: true, count: 3).spamAction.label, "Not Spam (3)")
    }

    func test_draftCollapse() {
        let draft = oracle(draft: true)
        XCTAssertTrue(draft.showsDraftVerbs)
        XCTAssertFalse(draft.showsReplyCluster)
        XCTAssertFalse(draft.showsTriage)
        XCTAssertTrue(oracle().showsTriage)
    }

    // MARK: - Live-state resolution (the stale-snapshot fix)

    private func message(id: String, tags: [String]) -> ParsedMessage {
        ParsedMessage(id: id,
                      from: EmailAddress(name: nil, address: "a@b.c"),
                      to: [], cc: [], subject: "Test",
                      date: Date(timeIntervalSince1970: 1_784_200_000),
                      tags: tags, body: "", isHTML: false,
                      attachments: [], filenames: [])
    }

    func test_openedMessage_readToggleReflectsTheOptimisticRead() {
        let state = AppState()
        let m = message(id: "m1", tags: ["unread", "inbox"])
        // Loaded unread → opening it marks it read optimistically. The loaded
        // snapshot still says unread; the oracle must not.
        state.optimisticallyRead.insert("m1")
        let actions = state.messageActions(for: m)
        XCTAssertFalse(actions.isUnread)
        XCTAssertEqual(actions.readToggle.label, "Mark as Unread")
    }

    func test_flagOverlay_beatsTheSnapshot() {
        let state = AppState()
        let m = message(id: "m2", tags: ["inbox"])
        state.optimisticFlagState["m2"] = true   // toolbar toggled; notmuch hasn't committed
        XCTAssertTrue(state.effectiveIsFlagged(m))
        XCTAssertEqual(state.messageActions(for: m).flagToggle.label, "Unflag")
    }

    func test_threadVariant_appliesReadOverlayToStaleSummaries() {
        let state = AppState()
        let t = ThreadSummary(threadID: "t", topMessageID: "t1", authors: "A",
                              subject: "s", date: Date(timeIntervalSince1970: 1_784_200_000),
                              dateRelative: "today", tags: ["unread", "inbox"],
                              matched: 1, total: 1)
        state.optimisticallyRead.insert("t1")
        XCTAssertEqual(state.messageActions(for: t).readToggle.label, "Mark as Unread")
    }
}
