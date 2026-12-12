import XCTest
@testable import Vireo

/// One draft, one send: a second `queueSend` for a draft that's already held
/// must not stack a second hold. A click landing on the departing compose
/// panel's Send button delivered a reply twice (owner report, 2026-12-12).
/// Isolated via `supportDirectoryOverride` (TESTING.md: a bare `AppState()`
/// loads the real config). Every hold's countdown is cancelled before the
/// 5s expiry, so nothing reaches SMTP.
@MainActor
final class DuplicateSendGuardTests: XCTestCase {
    private var tempRoot: URL!
    private var states: [AppState] = []

    private func makeState() -> AppState {
        let s = AppState(); states.append(s); return s
    }

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("duplicate-send-guard-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        BundledTools.supportDirectoryOverride = tempRoot
    }

    override func tearDownWithError() throws {
        for s in states {
            s.pendingSends.forEach { $0.countdown?.cancel() }
            s.cancelDraftAutosavesForTesting()
        }
        states.removeAll()
        BundledTools.supportDirectoryOverride = nil
        try? FileManager.default.removeItem(at: tempRoot)
    }

    private func makeSend() -> (ComposeDraft, Mailer.Outgoing, Account) {
        let draft = ComposeDraft(to: [EmailAddress(name: "A", address: "a@example.com")],
                                 subject: "Hello")
        let outgoing = Mailer.Outgoing(
            from: EmailAddress(name: "Me", address: "me@example.com"),
            to: draft.to, cc: [], subject: draft.subject,
            html: "<div>hi</div>", plain: "hi", inReplyTo: nil, references: [])
        let account = Account(displayName: "Me", address: "me@example.com",
                              username: "me@example.com", server: "Gmail",
                              maildir: "me", keychainService: "test", authMethod: .password)
        return (draft, outgoing, account)
    }

    func test_queueSendTwiceForSameDraft_holdsOnlyOneSend() {
        let state = makeState()
        let (draft, outgoing, account) = makeSend()

        state.queueSend(outgoing, account: account, draft: draft)
        let first = state.pendingSends.first
        state.queueSend(outgoing, account: account, draft: draft)

        XCTAssertEqual(state.pendingSends.count, 1)
        XCTAssertTrue(state.pendingSends.first === first, "the original hold stays, not a replacement")
    }

    func test_queueSendWhileFirstIsInFlight_isIgnored() {
        let state = makeState()
        let (draft, outgoing, account) = makeSend()

        state.queueSend(outgoing, account: account, draft: draft)
        state.pendingSends.first?.phase = .sending   // SMTP firing: past Undo
        state.queueSend(outgoing, account: account, draft: draft)

        XCTAssertEqual(state.pendingSends.count, 1)
    }

    func test_undoThenSendAgain_queuesANewHold() throws {
        let state = makeState()
        let (draft, outgoing, account) = makeSend()

        state.queueSend(outgoing, account: account, draft: draft)
        let first = try XCTUnwrap(state.pendingSends.first)
        state.undoSend(first)
        XCTAssertTrue(state.pendingSends.isEmpty)

        state.queueSend(outgoing, account: account, draft: draft)
        XCTAssertEqual(state.pendingSends.count, 1)
        XCTAssertFalse(state.pendingSends.first === first)
    }

    func test_differentDrafts_eachGetTheirOwnHold() {
        let state = makeState()
        let (draftA, outgoing, account) = makeSend()
        let (draftB, _, _) = makeSend()

        state.queueSend(outgoing, account: account, draft: draftA)
        state.queueSend(outgoing, account: account, draft: draftB)

        XCTAssertEqual(state.pendingSends.count, 2)
    }

    // MARK: - Reopening a draft whose send is held (review round 1)

    private func draftMessage(id: String) -> ParsedMessage {
        ParsedMessage(id: id,
                      from: EmailAddress(name: nil, address: "me@example.com"),
                      to: [EmailAddress(name: nil, address: "a@example.com")],
                      cc: [], subject: "Hello",
                      date: Date(timeIntervalSince1970: 1_700_000_000),
                      tags: ["draft"], body: "hi", isHTML: false)
    }

    func test_editDraft_whileItsSendIsHeld_opensNothingAndPointsAtUndo() {
        let state = makeState()
        let (draft, outgoing, account) = makeSend()
        state.queueSend(outgoing, account: account, draft: draft)

        // The synced copy still in the list carries the draft's UUID.
        state.editDraft(draftMessage(id: AppState.draftMessageID(for: draft)))

        XCTAssertNil(state.composeDraft, "no second editor on a message that's going out")
        XCTAssertEqual(state.pendingSends.count, 1)
        let notice = state.pendingSends.first?.editBlockedNotice?.text
        XCTAssertTrue(notice?.contains("Undo") ?? false)
        // Shown in the window-level send slot, not the list column's overlay
        // (hidden in reader-only layout).
        XCTAssertNil(state.undoModel.notice)
    }

    func test_editDraft_whileItsSendIsInFlight_opensNothing() {
        let state = makeState()
        let (draft, outgoing, account) = makeSend()
        state.queueSend(outgoing, account: account, draft: draft)
        state.pendingSends.first?.phase = .sending

        state.editDraft(draftMessage(id: AppState.draftMessageID(for: draft)))

        XCTAssertNil(state.composeDraft)
        XCTAssertEqual(state.pendingSends.first?.editBlockedNotice?.text,
                       "This message is already being sent.")
    }

    func test_editDraft_ofForeignOriginalWhileItsSendIsHeld_opensNothing() {
        // A foreign draft opens under a fresh UUID, so the queueSend guard
        // can't see it — the reopen block is what stops a second send.
        let state = makeState()
        let (draft, outgoing, account) = makeSend()
        draft.origin = .init(messageID: "foreign-1@elsewhere.example", accountAddress: nil)
        state.queueSend(outgoing, account: account, draft: draft)

        state.editDraft(draftMessage(id: "foreign-1@elsewhere.example"))

        XCTAssertNil(state.composeDraft)
    }

    func test_editDraft_afterUndo_opensNormally() throws {
        let state = makeState()
        let (draft, outgoing, account) = makeSend()
        state.queueSend(outgoing, account: account, draft: draft)
        state.undoSend(try XCTUnwrap(state.pendingSends.first))   // reopens the draft
        state.minimizeCompose()

        state.editDraft(draftMessage(id: AppState.draftMessageID(for: draft)))

        XCTAssertEqual(state.composeDraft?.id, draft.id)
    }
}
