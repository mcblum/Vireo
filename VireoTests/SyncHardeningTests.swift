import XCTest
@testable import Vireo

/// The 0.0.39 sync-failure hardening's pure seams: the stderr→human
/// translation table (the 2026-07-12 incident's cryptic failures must never
/// surface raw again) and the report shape.
final class SyncHardeningTests: XCTestCase {

    func test_translate_saslCallback_theEightyMinuteIncident() {
        let msg = MbsyncRunner.translate(stderr: "SASL(-7): Unable to find a callback: 18948")
        XCTAssertTrue(msg.contains("XOAUTH2"), "the callback failure must name the real cause")
        XCTAssertTrue(msg.contains("reinstall"), "…and the action")
    }

    func test_translate_authFailures() {
        for raw in ["IMAP command 'LOGIN' returned an error: NO [AUTHENTICATIONFAILED] Invalid credentials",
                    "AUTHENTICATE failed",
                    "authentication failed for user"] {
            let msg = MbsyncRunner.translate(stderr: raw)
            XCTAssertTrue(msg.contains("rejected the sign-in"), "\(raw) → \(msg)")
        }
    }

    func test_translate_uidValidity_pointsAtBackups() {
        let msg = MbsyncRunner.translate(stderr: "Error: UIDVALIDITY of near side box INBOX changed")
        XCTAssertTrue(msg.contains("sync state"))
        XCTAssertTrue(msg.contains("Diagnostics"))
    }

    func test_translate_tls() {
        XCTAssertTrue(MbsyncRunner.translate(stderr: "SSL error: certificate verify failed")
            .contains("secure connection"))
    }

    func test_translate_network() {
        XCTAssertTrue(MbsyncRunner.translate(stderr: "Socket error: Connection refused")
            .contains("Couldn't reach"))
    }

    func test_translate_fallback_isLastNonEmptyLine() {
        let msg = MbsyncRunner.translate(stderr: "first line\nsomething very obscure happened\n\n")
        XCTAssertEqual(msg, "something very obscure happened")
    }

    func test_report_allFailed_semantics() {
        var report = MbsyncRunner.SyncReport()
        XCTAssertFalse(report.allFailed, "an empty report isn't a failure")
        report.failures.append(.init(channel: "a", address: "a@x", message: "m", raw: "r"))
        XCTAssertTrue(report.allFailed)
        report.succeeded.append("b")
        XCTAssertFalse(report.allFailed, "one healthy channel means the pass isn't a total failure")
    }
}
