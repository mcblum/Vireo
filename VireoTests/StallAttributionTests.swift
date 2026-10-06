import XCTest
@testable import Vireo

/// GitLab #14: every stall event carries `last_operation` — the CATEGORY of
/// the last activity-log line, never its content. These pin the derivation
/// and, above all, that nothing but an allow-listed literal can come out.
final class StallAttributionTests: XCTestCase {

    func testDerivesTheCategoryPrefix() {
        XCTAssertEqual(StallAttribution.category(ofLogMessage: "sync: completed OK"), "sync")
        XCTAssertEqual(StallAttribution.category(ofLogMessage: "reload: list 412 rows (limit=all) in 80ms"), "reload")
        XCTAssertEqual(StallAttribution.category(ofLogMessage: "list: FULL rebuild — version true"), "list")
        XCTAssertEqual(StallAttribution.category(ofLogMessage: "folders: indexed 12 folder(s)"), "folders")
        XCTAssertEqual(StallAttribution.category(ofLogMessage: "workflow sweep: skipped"), "workflow sweep")
        XCTAssertEqual(StallAttribution.category(ofLogMessage: "notmuch: query took 2s"), "notmuch")
    }

    func testCategoryIsLowercasedAndTrimmed() {
        XCTAssertEqual(StallAttribution.category(ofLogMessage: "Telemetry: crash reporting enabled"), "telemetry")
        XCTAssertEqual(StallAttribution.category(ofLogMessage: " ops : queued"), "ops")
    }

    func testContentBearingPrefixesNeverLeak() {
        // Interpolated prefixes — a subject, an address, a path, a folder —
        // must collapse to `other`, whatever they contain.
        for message in [
            "Re: Lunch with Bob on Friday",
            "bob@example.com: bounced",
            "/Users/someone/Mail/INBOX/cur: missing",
            "Receipts 2026: renamed",
            "no colon in this line at all",
            "a perfectly ordinary but long prefix here: tail",
            "",
        ] {
            XCTAssertEqual(StallAttribution.category(ofLogMessage: message), StallAttribution.other, message)
        }
    }

    func testAllowListIsCodeShapedLiteralsOnly() {
        for category in StallAttribution.knownCategories {
            XCTAssertEqual(category, category.lowercased())
            XCTAssertFalse(category.isEmpty)
            XCTAssertFalse(category.contains("@") || category.contains("/") || category.contains(":"), category)
        }
        XCTAssertFalse(StallAttribution.knownCategories.contains(StallAttribution.other))
    }

    func testRecorderTracksTheLastLineAndSkipsTheWatchdogsOwn() {
        let recorder = StallAttribution.Recorder()
        XCTAssertEqual(recorder.lastOperation, StallAttribution.noActivity)
        recorder.note(logMessage: "sync: completed OK")
        recorder.note(logMessage: "main thread: STALLED ~900ms")
        XCTAssertEqual(recorder.lastOperation, "sync")
        recorder.note(logMessage: "Re: something private")
        XCTAssertEqual(recorder.lastOperation, StallAttribution.other)
    }
}
