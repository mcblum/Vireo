import XCTest
@testable import Vireo

/// The event-driven veil policy (0.0.64): "Run Workflow ▸" (and every other
/// non-keypress publisher of the canonical verbs) must hide affected rows
/// INSTANTLY, not on the next full re-query — Matt's ruling 2026-08-08:
/// "anything at all calling moveMessage is also triggering a side effect
/// which updates the view instantly." The policy is pure; these pin it.
final class ListEventVeilTests: XCTestCase {

    private let displayed = ["row-1@x", "row-2@x", "row-3@x"]

    private func outcome(_ kind: MailEvent.Outcome.Kind,
                         ids: [String],
                         source: MailEventSource = .workflow(name: "File it", runID: UUID())) -> MailEvent {
        .outcome(.init(kind: kind, messageIDs: ids, files: [], source: source))
    }

    func test_movedOutcome_veilsOnlyDisplayedRows() {
        let event = outcome(.moved(destination: "Medium"), ids: ["row-2@x", "elsewhere@x"])
        XCTAssertEqual(ListEventVeil.rowIDs(for: event, displayedRowIDs: displayed),
                       ["row-2@x"],
                       "veil the moved row that's on screen; ignore ids not displayed")
    }

    func test_archivedAndTrashed_veilToo() {
        let archived = outcome(.archived, ids: ["row-1@x"])
        XCTAssertEqual(ListEventVeil.rowIDs(for: archived, displayedRowIDs: displayed), ["row-1@x"])
        let trashed = outcome(.trashed(destinations: [:]), ids: ["row-3@x"])
        XCTAssertEqual(ListEventVeil.rowIDs(for: trashed, displayedRowIDs: displayed), ["row-3@x"])
    }

    func test_spamDecision_veilsOnlyWhenSpam() {
        let spam = MailEvent.spamDecision(messageIDs: ["row-1@x"], files: [],
                                          isSpam: true, reason: nil, source: .user)
        XCTAssertEqual(ListEventVeil.rowIDs(for: spam, displayedRowIDs: displayed), ["row-1@x"])
        let notSpam = MailEvent.spamDecision(messageIDs: ["row-1@x"], files: [],
                                             isSpam: false, reason: nil, source: .user)
        XCTAssertTrue(ListEventVeil.rowIDs(for: notSpam, displayedRowIDs: displayed).isEmpty,
                      "a rescue restores visibility — it must never hide a row")
    }

    func test_undoneAndPurged_neverVeil() {
        let undone = MailEvent.undone(messageIDs: ["row-1@x"])
        XCTAssertTrue(ListEventVeil.rowIDs(for: undone, displayedRowIDs: displayed).isEmpty)
        let purged = MailEvent.purged(messageIDs: ["row-1@x"], reason: "empty-folder", source: .user)
        XCTAssertTrue(ListEventVeil.rowIDs(for: purged, displayedRowIDs: displayed).isEmpty,
                      "purge flows dismiss at their own confirmation point")
    }

    func test_subMessageOutcome_leavesParentRowAlone() {
        // A workflow acting on a NON-top message of a displayed thread: the
        // acted id is not a row id, so nothing veils — the row still has
        // mail in the view and the reload settles its summary.
        let event = outcome(.moved(destination: "Receipts"), ids: ["child-9@x"])
        XCTAssertTrue(ListEventVeil.rowIDs(for: event, displayedRowIDs: displayed).isEmpty)
    }

    func test_keypressEcho_selfNeutralizes() {
        // A keypress path already veiled its rows at click time, so by the
        // time its outcome event arrives those rows are NOT displayed — the
        // policy returns nothing and the double-handling is a no-op.
        let event = outcome(.trashed(destinations: [:]), ids: ["already-hidden@x"], source: .user)
        XCTAssertTrue(ListEventVeil.rowIDs(for: event, displayedRowIDs: displayed).isEmpty)
    }

    // MARK: - Labels (0.0.74)

    /// The break this policy would otherwise have: every `.outcome` used to
    /// veil, so applying a label — which is purely ADDITIVE — would have made
    /// the row disappear from the inbox the moment it was labelled.
    func test_labeledOutcome_neverVeils() {
        let event = outcome(.labeled(label: "Work"), ids: ["row-2@x"])
        XCTAssertTrue(ListEventVeil.rowIDs(for: event, displayedRowIDs: displayed).isEmpty,
                      "a labelled message did not leave the view")
        XCTAssertTrue(ListEventVeil.rowIDs(for: event, displayedRowIDs: displayed,
                                           viewingFolderPath: "acct/Work").isEmpty,
                      "not even while viewing the label it just gained")
    }

    /// Removing a label empties the row only in the view that IS that label.
    /// True whether the removal was a plain expunge or the archive rescue —
    /// either way the message has left that label.
    func test_unlabeledOutcome_veilsOnlyInsideThatLabel() {
        let event = outcome(.unlabeled(label: "Work", movedTo: nil), ids: ["row-2@x"])
        XCTAssertEqual(ListEventVeil.rowIDs(for: event, displayedRowIDs: displayed,
                                            viewingFolderPath: "acct/Work"),
                       ["row-2@x"])
        XCTAssertTrue(ListEventVeil.rowIDs(for: event, displayedRowIDs: displayed,
                                           viewingFolderPath: "acct/INBOX").isEmpty,
                      "the message is still in the inbox — it only lost a label")
        XCTAssertTrue(ListEventVeil.rowIDs(for: event, displayedRowIDs: displayed).isEmpty,
                      "a smart mailbox names no folder, so nothing veils")
    }

    func test_unlabeledOutcome_matchesNestedLabelPaths() {
        let event = outcome(.unlabeled(label: "Work/Clients", movedTo: nil), ids: ["row-1@x"])
        XCTAssertEqual(ListEventVeil.rowIDs(for: event, displayedRowIDs: displayed,
                                            viewingFolderPath: "acct/Work/Clients"),
                       ["row-1@x"])
        XCTAssertTrue(ListEventVeil.rowIDs(for: event, displayedRowIDs: displayed,
                                           viewingFolderPath: "acct/Work").isEmpty,
                      "the parent label is a different mailbox")
    }
}
