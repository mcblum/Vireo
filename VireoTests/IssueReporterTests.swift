import XCTest
@testable import Vireo

/// The user-report pipeline (Help ▸ Report an Issue…) posts straight to the
/// GlitchTip store API. These pin down the two pure pieces: DSN → endpoint
/// derivation, and the exact payload shape — especially that diagnostics and
/// the reply email appear ONLY when the user said so on the form.
final class IssueReporterTests: XCTestCase {

    // MARK: DSN → endpoint

    func testEndpointFromValidDSN() {
        let ep = IssueReporter.endpoint(fromDSN: "https://abc123def@whoops.dearvireo.com/4")
        XCTAssertEqual(ep?.storeURL.absoluteString, "https://whoops.dearvireo.com/api/4/store/")
        XCTAssertEqual(ep?.envelopeURL.absoluteString, "https://whoops.dearvireo.com/api/4/envelope/")
        XCTAssertTrue(ep?.authHeader.contains("sentry_key=abc123def") ?? false)
        XCTAssertTrue(ep?.authHeader.contains("sentry_version=7") ?? false)
    }

    func testEndpointPreservesPort() {
        let ep = IssueReporter.endpoint(fromDSN: "http://key@localhost:8000/12")
        XCTAssertEqual(ep?.storeURL.absoluteString, "http://localhost:8000/api/12/store/")
    }

    func testEndpointRejectsGarbage() {
        XCTAssertNil(IssueReporter.endpoint(fromDSN: ""))
        XCTAssertNil(IssueReporter.endpoint(fromDSN: "not a url"))
        XCTAssertNil(IssueReporter.endpoint(fromDSN: "https://whoops.dearvireo.com/4"))  // no key
        XCTAssertNil(IssueReporter.endpoint(fromDSN: "https://key@whoops.dearvireo.com/"))  // no project
    }

    // MARK: payload shape

    private let diagnostics = IssueReporter.Diagnostics(
        appVersion: "0.0.26", build: "42", osVersion: "15.5",
        macModel: "Mac15,6", environment: "production")

    private func payload(_ report: IssueReport) -> [String: Any] {
        IssueReporter.payload(for: report, diagnostics: diagnostics,
                              eventID: "e" + String(repeating: "0", count: 31),
                              timestamp: "2026-07-06T12:00:00Z")
    }

    func testPayloadCarriesTheDescription() {
        let p = payload(IssueReport(description: "The reader pane went blank", email: "", includeDiagnostics: false))
        XCTAssertEqual((p["message"] as? [String: String])?["formatted"], "The reader pane went blank")
        XCTAssertEqual(p["platform"] as? String, "cocoa")
        XCTAssertEqual((p["tags"] as? [String: String])?["kind"], "user-report")
    }

    func testDiagnosticsIncludedOnlyWhenOptedIn() {
        let with = payload(IssueReport(description: "x", email: "", includeDiagnostics: true))
        XCTAssertEqual(with["release"] as? String, "vireo@0.0.26")
        XCTAssertEqual(with["dist"] as? String, "42")
        XCTAssertEqual(with["environment"] as? String, "production")
        let contexts = with["contexts"] as? [String: [String: String]]
        XCTAssertEqual(contexts?["os"]?["version"], "15.5")
        XCTAssertEqual(contexts?["device"]?["model"], "Mac15,6")

        let without = payload(IssueReport(description: "x", email: "", includeDiagnostics: false))
        XCTAssertNil(without["release"])
        XCTAssertNil(without["dist"])
        XCTAssertNil(without["environment"])
        XCTAssertNil(without["contexts"])
    }

    func testEmailIncludedOnlyWhenProvided() {
        let anon = payload(IssueReport(description: "x", email: "   ", includeDiagnostics: true))
        XCTAssertNil(anon["user"])

        let named = payload(IssueReport(description: "x", email: " matt@example.com ", includeDiagnostics: true))
        XCTAssertEqual((named["user"] as? [String: String])?["email"], "matt@example.com")
    }

    // MARK: crash-feedback envelope (GlitchTip "User Reports")

    func testFeedbackEnvelopeShape() throws {
        let feedback = IssueReporter.CrashFeedback(
            eventID: "b" + String(repeating: "1", count: 31),
            comments: "I was archiving a thread",
            email: " matt@example.com ")
        let data = try IssueReporter.envelope(for: feedback, sentAt: "2026-07-06T12:00:00Z")

        // Envelope = 3 newline-separated lines: header, item header, item payload.
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
        XCTAssertEqual(lines.count, 3)

        let header = try JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: Any]
        XCTAssertEqual(header?["event_id"] as? String, feedback.eventID)
        XCTAssertEqual(header?["sent_at"] as? String, "2026-07-06T12:00:00Z")

        let itemHeader = try JSONSerialization.jsonObject(with: Data(lines[1].utf8)) as? [String: Any]
        XCTAssertEqual(itemHeader?["type"] as? String, "user_report")
        XCTAssertEqual(itemHeader?["length"] as? Int, Data(lines[2].utf8).count)

        let item = try JSONSerialization.jsonObject(with: Data(lines[2].utf8)) as? [String: String]
        XCTAssertEqual(item?["event_id"], feedback.eventID)
        XCTAssertEqual(item?["comments"], "I was archiving a thread")
        XCTAssertEqual(item?["email"], "matt@example.com")   // trimmed
        // Exactly the four keys the user_report item carries — nothing unaudited.
        XCTAssertEqual(Set((item ?? [:]).keys), ["event_id", "comments", "email", "name"])
    }

    func testPayloadNeverGrowsUnauditedKeys() {
        // Privacy tripwire: every top-level key must be on this audited list. If you
        // add one, make sure it cannot carry mail content, then extend the list.
        let p = payload(IssueReport(description: "x", email: "a@b.c", includeDiagnostics: true))
        let audited: Set<String> = ["event_id", "timestamp", "platform", "level", "logger",
                                    "message", "tags", "release", "dist", "environment",
                                    "contexts", "user"]
        XCTAssertTrue(Set(p.keys).isSubset(of: audited), "unaudited keys: \(Set(p.keys).subtracting(audited))")
    }
}
