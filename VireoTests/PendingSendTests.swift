import XCTest
@testable import Vireo

/// The undo-send hold: phase gating and countdown arithmetic.
@MainActor
final class PendingSendTests: XCTestCase {

    private func makePending(fireIn seconds: TimeInterval, now: Date = Date()) -> PendingSend {
        let draft = ComposeDraft(to: [EmailAddress(name: "A", address: "a@example.com")],
                                 subject: "Hello")
        let outgoing = Mailer.Outgoing(
            from: EmailAddress(name: "Me", address: "me@example.com"),
            to: draft.to, cc: [], subject: draft.subject,
            html: "<div>hi</div>", plain: "hi", inReplyTo: nil, references: [])
        let account = Account(displayName: "Me", address: "me@example.com",
                              username: "me@example.com", server: "Gmail",
                              maildir: "me", keychainService: "test", authMethod: .password)
        return PendingSend(draft: draft, outgoing: outgoing, account: account,
                           fireDate: now.addingTimeInterval(seconds))
    }

    func test_idMatchesDraft_soUndoReopensTheSameDraft() {
        let pending = makePending(fireIn: 10)
        XCTAssertEqual(pending.id, pending.draft?.id)
    }

    func test_undoOnlyWhileCounting() {
        let pending = makePending(fireIn: 10)
        XCTAssertTrue(pending.canUndo)
        pending.phase = .sending
        XCTAssertFalse(pending.canUndo)
        pending.phase = .sent
        XCTAssertFalse(pending.canUndo)
    }

    func test_secondsRemaining_roundsUp_andNeverGoesNegative() {
        let now = Date()
        let pending = makePending(fireIn: 10, now: now)
        XCTAssertEqual(pending.secondsRemaining(now: now), 10)
        // 8.2s left reads as "9s" — round up, so "1s" is the last label shown.
        XCTAssertEqual(pending.secondsRemaining(now: now.addingTimeInterval(1.8)), 9)
        XCTAssertEqual(pending.secondsRemaining(now: now.addingTimeInterval(9.5)), 1)
        // Past the fire date (SMTP already firing) the label floors at zero.
        XCTAssertEqual(pending.secondsRemaining(now: now.addingTimeInterval(12)), 0)
    }
}
