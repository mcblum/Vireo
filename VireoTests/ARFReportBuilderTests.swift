import XCTest
@testable import Vireo

/// The RFC 5965 report and the SpamCop submission (0.0.57). Both are pure and
/// fully injected, so these pin the exact bytes that would leave the machine.
final class ARFReportBuilderTests: XCTestCase {

    private let sender = EmailAddress(name: "Matt", address: "matt@mattblum.com")
    private let fixedDate = Date(timeIntervalSince1970: 1_785_000_000)

    private func evidence(_ raw: String) -> SpamForensics.Evidence {
        SpamForensics.evidence(headerLines: SpamForensics.headerLines(Data(raw.utf8)))
    }

    private func input(original: Data,
                       evidence e: SpamForensics.Evidence? = nil,
                       to: [String] = ["abuse@sendgrid.net"]) -> ARFReportBuilder.Input {
        ARFReportBuilder.Input(
            to: to, from: sender,
            evidence: e ?? evidence("Subject: Gutters\nFrom: <sales@gutterbros.example>\n\nbody"),
            originalRaw: original, userAgent: "Vireo/0.0.57",
            date: fixedDate, boundarySeed: "SEED", messageID: "abc@mattblum.com")
    }

    // MARK: - Structure

    func test_report_hasTheThreeRequiredParts() {
        let out = ARFReportBuilder.build(input(original: Data("Subject: Gutters\n\nbuy gutters".utf8)))

        XCTAssertTrue(out.contains("Content-Type: multipart/report; report-type=feedback-report"))
        XCTAssertTrue(out.contains("Content-Type: text/plain; charset=utf-8"))
        XCTAssertTrue(out.contains("Content-Type: message/feedback-report"))
        XCTAssertTrue(out.contains("Content-Type: message/rfc822"))

        let boundary = "vireo-arf-SEED"
        XCTAssertEqual(out.components(separatedBy: "--\(boundary)\r\n").count - 1, 3,
                       "exactly three part delimiters")
        XCTAssertTrue(out.hasSuffix("--\(boundary)--\r\n"), "and a closing delimiter")
    }

    func test_report_isDeterministic() {
        let a = ARFReportBuilder.build(input(original: Data("Subject: x\n\nb".utf8)))
        let b = ARFReportBuilder.build(input(original: Data("Subject: x\n\nb".utf8)))
        XCTAssertEqual(a, b, "date/boundary/message-id are injected — nothing may drift")
    }

    func test_feedbackReport_carriesTheRequiredFields() {
        let e = evidence("""
        Authentication-Results: mx.mattblum.com; dkim=pass header.d=sendgrid.net
        Return-Path: <bounce-9@em1.gutterbros.example>
        Received: from x.example; Sat, 2 Aug 2026 10:00:00 -0500
        From: <sales@gutterbros.example>
        Subject: Gutters

        body
        """)
        let report = ARFReportBuilder.feedbackReport(input(original: Data(), evidence: e))

        XCTAssertTrue(report.contains("Feedback-Type: abuse"))
        XCTAssertTrue(report.contains("Version: 1"))
        XCTAssertTrue(report.contains("User-Agent: Vireo/0.0.57"))
        XCTAssertTrue(report.contains("Reported-Domain: sendgrid.net"))
        XCTAssertTrue(report.contains("Original-Mail-From: bounce-9@em1.gutterbros.example"))
        XCTAssertTrue(report.contains("Arrival-Date: Sat, 2 Aug 2026 10:00:00 -0500"))
        XCTAssertTrue(report.contains("Reporting-MTA: dns; mattblum.com"))
    }

    func test_feedbackReport_omitsUnknownFieldsRatherThanGuessing() {
        // An abuse desk ACTS on Source-IP. Inventing one points a complaint at
        // whoever happens to hold that address.
        let report = ARFReportBuilder.feedbackReport(
            input(original: Data(), evidence: evidence("Subject: bare\n\nbody")))
        XCTAssertFalse(report.contains("Source-IP"))
        XCTAssertFalse(report.contains("Reported-Domain"))
        XCTAssertFalse(report.contains("Arrival-Date"))
        XCTAssertTrue(report.contains("Feedback-Type: abuse"), "the required fields still appear")
    }

    // MARK: - The original must survive intact

    func test_utf8Original_ridesInline() {
        let original = Data("Subject: Gutters\r\n\r\nBuy gutters — cheap!".utf8)
        XCTAssertEqual(ARFReportBuilder.encoding(for: original), .inline)
        let out = ARFReportBuilder.build(input(original: original))
        XCTAssertTrue(out.contains("Buy gutters — cheap!"), "readable for a human abuse desk")
    }

    func test_nonUTF8Original_isBase64ed_notCorrupted() {
        // A windows-1252 body. Through a String-based SMTP path this would become
        // U+FFFD and the abuse desk's DKIM check on the original would fail.
        var original = Data("Subject: Gutters\r\n\r\nCaf".utf8)
        original.append(0xE9)   // 'é' in windows-1252 — invalid UTF-8 on its own
        XCTAssertEqual(ARFReportBuilder.encoding(for: original), .base64)

        let out = ARFReportBuilder.build(input(original: original))
        XCTAssertTrue(out.contains("Content-Transfer-Encoding: base64"))
        XCTAssertFalse(out.contains("\u{FFFD}"), "no replacement characters may reach the wire")

        // And it round-trips byte-for-byte.
        let body = out.components(separatedBy: "Content-Disposition: inline\r\n\r\n")[1]
            .components(separatedBy: "\r\n\r\n--vireo-arf")[0]
        XCTAssertEqual(Data(base64Encoded: body.replacingOccurrences(of: "\r\n", with: "")), original)
    }

    func test_overlongLines_forceBase64() {
        // RFC 5321 caps a line at 998 octets; longer lines get folded or rejected.
        let original = Data(("Subject: x\r\n\r\n" + String(repeating: "a", count: 1200)).utf8)
        XCTAssertEqual(ARFReportBuilder.encoding(for: original), .base64)
    }

    func test_nulBytes_forceBase64() {
        var original = Data("Subject: x\r\n\r\n".utf8)
        original.append(0)
        XCTAssertEqual(ARFReportBuilder.encoding(for: original), .base64)
    }

    func test_base64_isWrappedAt76Columns() {
        let wrapped = ARFReportBuilder.wrapped(String(repeating: "A", count: 200))
        XCTAssertTrue(wrapped.components(separatedBy: "\r\n").allSatisfy { $0.count <= 76 })
    }

    // MARK: - Injection resistance

    func test_boundaryCollisionWithTheOriginalIsResolved() {
        // A crafted message containing our boundary would otherwise truncate the
        // report at the abuse desk's parser.
        let original = Data("Subject: x\r\n\r\n--vireo-arf-SEED\r\n".utf8)
        let boundary = ARFReportBuilder.safeBoundary(seed: "SEED", avoiding: original)
        XCTAssertNotEqual(boundary, "vireo-arf-SEED")
        XCTAssertFalse(String(decoding: original, as: UTF8.self).contains(boundary))
    }

    func test_subjectHeaderInjectionIsStripped() {
        // The spam Subject is attacker-controlled; a CRLF in it would forge
        // headers onto our own report.
        let e = evidence("Subject: Gutters\n\nbody")
        var injected = e
        injected.subject = "Gutters\r\nBcc: victim@example.com"
        let subject = ARFReportBuilder.subject(for: injected)
        XCTAssertFalse(subject.contains("\r"))
        XCTAssertFalse(subject.contains("\n"))
        XCTAssertTrue(subject.contains("Bcc: victim@example.com"),
                      "flattened to one line, not silently dropped")
    }

    func test_displayNameInjectionIsStripped() {
        let formatted = ARFReportBuilder.formatted(
            EmailAddress(name: "Matt\r\nBcc: x@y.example", address: "matt@mattblum.com"))
        XCTAssertFalse(formatted.contains("\r"))
        XCTAssertFalse(formatted.contains("\n"))
    }

    // MARK: - SpamCop

    func test_spamCop_attachesTheOriginal() {
        let out = SpamCopSubmission.build(.init(
            to: "submit.abc123@spam.spamcop.net", from: sender,
            originalRaw: Data("Subject: Gutters\r\n\r\nbuy".utf8),
            date: fixedDate, boundarySeed: "SEED", messageID: "m@mattblum.com"))

        XCTAssertTrue(out.contains("To: submit.abc123@spam.spamcop.net"))
        XCTAssertTrue(out.contains("Content-Type: multipart/mixed"))
        XCTAssertTrue(out.contains("Content-Type: message/rfc822"))
        XCTAssertTrue(out.contains("filename=\"spam.eml\""))
        XCTAssertTrue(out.contains("Subject: Spam submission"),
                      "a fixed subject keeps the spammer's text out of a header we control")
    }

    func test_spamCop_budgetIsMeasuredOnEncodedSize() {
        let small = Data(repeating: 0x41, count: 1024)
        XCTAssertFalse(SpamCopSubmission.exceedsBudget(small))

        let big = Data(repeating: 0x41, count: 60 * 1024)
        XCTAssertTrue(SpamCopSubmission.exceedsBudget(big))

        // Base64 inflates by ~4/3, and that is what actually crosses the wire:
        // 40 KB of raw bytes overshoots once encoded.
        var binary = Data(repeating: 0, count: 40 * 1024)
        binary[0] = 0
        XCTAssertEqual(ARFReportBuilder.encoding(for: binary), .base64)
        XCTAssertTrue(SpamCopSubmission.exceedsBudget(binary),
                      "encoded size, not raw size, is the budget that matters")
    }

    func test_spamCop_addressValidation() {
        XCTAssertTrue(SpamCopSubmission.looksLikeSubmitAddress("submit.abc@spam.spamcop.net"))
        XCTAssertTrue(SpamCopSubmission.looksLikeSubmitAddress("  Submit.ABC@Spam.SpamCop.net "))
        XCTAssertFalse(SpamCopSubmission.looksLikeSubmitAddress("matt@mattblum.com"))
        XCTAssertFalse(SpamCopSubmission.looksLikeSubmitAddress(""))
        XCTAssertFalse(SpamCopSubmission.looksLikeSubmitAddress("@spamcop.net"))
    }
}
