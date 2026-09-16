import XCTest
@testable import Vireo

/// SummaryRelevance.isRedundant — the pure rule behind the reader summary
/// strip's minimal form (0.0.76 design review): a completed summary whose
/// headline just restates the subject shouldn't cost a full headline row.
final class SummaryRelevanceTests: XCTestCase {

    // MARK: the reported case

    func testHeadlineThatLargelyRepeatsTheSubject_isRedundant() {
        XCTAssertTrue(SummaryRelevance.isRedundant(
            headline: "API performance report for Tuesday, September 15 2026",
            subject: "API performance report"))
    }

    func testSubjectContainingTheWholeHeadline_isRedundant() {
        XCTAssertTrue(SummaryRelevance.isRedundant(
            headline: "Weekly sync notes",
            subject: "Weekly sync notes — Team Standup"))
    }

    func testHeadlineContainingTheWholeSubject_isRedundant() {
        XCTAssertTrue(SummaryRelevance.isRedundant(
            headline: "Invoice #4471 is now overdue by 10 days",
            subject: "Invoice #4471"))
    }

    // MARK: exact match modulo normalization

    func testCaseAndPunctuationInsensitiveExactMatch_isRedundant() {
        XCTAssertTrue(SummaryRelevance.isRedundant(
            headline: "Quarterly Budget Review!",
            subject: "quarterly budget review"))
    }

    func testWhitespaceDifferencesDoNotPreventAMatch() {
        XCTAssertTrue(SummaryRelevance.isRedundant(
            headline: "  Server   maintenance   window  ",
            subject: "Server maintenance window"))
    }

    // MARK: a genuine finding is never called redundant

    func testDistinctFindingBesideAGenericSubject_isNotRedundant() {
        XCTAssertFalse(SummaryRelevance.isRedundant(
            headline: "Checkout latency doubled after the payments deploy",
            subject: "API performance report"))
    }

    func testUnrelatedTopics_areNotRedundant() {
        XCTAssertFalse(SummaryRelevance.isRedundant(
            headline: "Flight delayed to 6:45 PM, gate changed to B12",
            subject: "Dinner reservation confirmation"))
    }

    // MARK: heavy word overlap without literal containment

    func testHeavyWordOverlapReorderedPhrasing_isRedundant() {
        // Same words, different order/wording, ≥80% overlap of the smaller side.
        XCTAssertTrue(SummaryRelevance.isRedundant(
            headline: "Report on API performance",
            subject: "API performance report"))
    }

    func testPartialOverlapBelowThreshold_isNotRedundant() {
        // Two words in common ("storage", "costs") out of the subject's
        // three — below the 80% threshold, and neither string contains the
        // other, so this is a genuine finding, not a restated subject.
        XCTAssertFalse(SummaryRelevance.isRedundant(
            headline: "Storage costs increased due to backup retention changes",
            subject: "Storage costs report"))
    }

    // MARK: empty input never counts as redundant — nothing to compare

    func testEmptyHeadline_isNotRedundant() {
        XCTAssertFalse(SummaryRelevance.isRedundant(headline: "", subject: "API performance report"))
    }

    func testEmptySubject_isNotRedundant() {
        XCTAssertFalse(SummaryRelevance.isRedundant(headline: "API performance report", subject: ""))
    }

    func testBothEmpty_isNotRedundant() {
        XCTAssertFalse(SummaryRelevance.isRedundant(headline: "", subject: ""))
    }
}
