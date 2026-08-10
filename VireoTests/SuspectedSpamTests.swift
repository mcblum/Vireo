import XCTest
@testable import Vireo

/// The 0.0.63 spam-filing posture (owner ruling 2026-08-07): heuristic layers
/// (rules/bogofilter) may only SUSPECT — the message stays in the inbox with a
/// visible marker — while filing to Spam is reserved for the server's own
/// decision, the user's gestures, and user-derived automation (the definitive
/// blocklist). These pins are what keep "Vireo's Spam doesn't match Gmail's"
/// impossible by construction.
@MainActor
final class SuspectedSpamTests: XCTestCase {

    // MARK: classification tag plans

    func testDefinitiveVerdictFilesToSpam() {
        // The user ruled this sender spam (blocklist) — their prior decision
        // replays in full: tag spam, owe the server the move, leave the inbox.
        let plan = SpamPipeline.classificationTagPlan(definitive: true)
        XCTAssertEqual(plan.add, ["spam", "spam-checked", "spam-routing"])
        XCTAssertEqual(plan.remove, ["inbox"])
    }

    func testHeuristicVerdictOnlyMarksAndKeepsTheInbox() {
        // A rules/bogofilter guess: the marker + the checked watermark, and
        // NOTHING that hides the message or moves it — no spam tag (the Spam
        // view is tag:spam), no routing marker, inbox untouched.
        let plan = SpamPipeline.classificationTagPlan(definitive: false)
        XCTAssertEqual(plan.add, ["suspected-spam", "spam-checked"])
        XCTAssertTrue(plan.remove.isEmpty)
        XCTAssertFalse(plan.add.contains("spam"))
        XCTAssertFalse(plan.add.contains("spam-routing"))
    }

    // MARK: the one-shot migration (stranded pre-0.63 filings)

    func testMigrationPlanConvertsAFilingIntoASuspicion() {
        // A stranded filing (tagged spam, move never landed, file still in an
        // INBOX folder) comes back to the inbox visibly marked — and stops
        // owing the server anything.
        let plan = TriageEngine.suspectedMigrationPlan
        XCTAssertEqual(Set(plan.add), Set(["inbox", "suspected-spam", "spam-checked"]))
        XCTAssertEqual(Set(plan.remove), Set(["spam", "spam-routing"]))
    }

    func testMigrationSourceIsTheStrandedSpamSelector() {
        // The migration converts exactly what the old reconcile would have
        // re-routed — same selector, so nothing is missed and nothing extra
        // is touched. Naming tag:spam lifts notmuch's default exclusion.
        let sel = TriageEngine.strandedSpamSelector(inboxClause: "folder:\"acct/INBOX\"")
        XCTAssertEqual(sel, "tag:spam and tag:spam-routing and (folder:\"acct/INBOX\")")
    }

    // MARK: the row marker

    func testThreadSummaryReadsTheSuspectedTag() {
        let suspected = ThreadSummary(
            threadID: "t1", topMessageID: "m1", authors: "a", subject: "s",
            date: Date(timeIntervalSince1970: 0), dateRelative: "now",
            tags: ["inbox", "unread", "suspected-spam", "spam-checked"],
            matched: 1, total: 1)
        XCTAssertTrue(suspected.isSuspectedSpam)
        XCTAssertTrue(suspected.isInInbox, "a suspect STAYS in the inbox — that's the whole posture")

        let clean = ThreadSummary(
            threadID: "t2", topMessageID: "m2", authors: "a", subject: "s",
            date: Date(timeIntervalSince1970: 0), dateRelative: "now",
            tags: ["inbox", "spam-checked"], matched: 1, total: 1)
        XCTAssertFalse(clean.isSuspectedSpam)
    }
}
