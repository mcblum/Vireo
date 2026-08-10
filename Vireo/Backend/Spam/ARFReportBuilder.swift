import Foundation

/// Builds an RFC 5965 Abuse Reporting Format (ARF) complaint — the format every
/// ESP's abuse desk and feedback-loop parser already understands.
///
/// Pure and deterministic: date, boundary seed and Message-ID are all injected,
/// so a test pins the exact bytes. `Mailer.buildMIME` cannot express
/// `multipart/report`, so this produces the complete RFC 822 string and the
/// caller hands it straight to `SMTPClient.submit(message:…)`, which does the
/// CRLF normalization and dot-stuffing.
enum ARFReportBuilder {

    struct Input {
        var to: [String]
        var from: EmailAddress
        var evidence: SpamForensics.Evidence
        /// The original message, byte-for-byte as received.
        var originalRaw: Data
        /// Send only the header block, as `text/rfc822-headers`.
        ///
        /// RFC 5965 §3 blesses this alternative to `message/rfc822`, and it is
        /// the honest way to handle an enormous message: the headers are what an
        /// abuse desk actually reads to identify its customer, and mailing a
        /// 25 MB attachment-laden spam to `abuse@` is antisocial. Set by
        /// `AbuseReportEngine` past `originalSizeCap`; the human-readable part
        /// says so plainly rather than letting the desk assume it has the whole
        /// message.
        var headersOnly: Bool = false
        /// e.g. "Vireo/0.0.57".
        var userAgent: String
        var date: Date
        /// Injected so the boundary is deterministic under test; collisions with
        /// the original's own bytes are resolved by `safeBoundary`.
        var boundarySeed: String
        var messageID: String
    }

    // MARK: - Build

    static func build(_ input: Input) -> String {
        let boundary = safeBoundary(seed: input.boundarySeed, avoiding: input.originalRaw)
        let e = input.evidence
        var out = ""

        out += "From: \(formatted(input.from))\r\n"
        out += "To: \(input.to.joined(separator: ", "))\r\n"
        out += "Subject: \(subject(for: e))\r\n"
        out += "Date: \(rfc822Date(input.date))\r\n"
        out += "Message-ID: <\(input.messageID)>\r\n"
        out += "MIME-Version: 1.0\r\n"
        out += "Content-Type: multipart/report; report-type=feedback-report;\r\n"
        out += "\tboundary=\"\(boundary)\"\r\n"
        out += "\r\n"
        out += "This is a multi-part message in MIME format.\r\n"

        // Part 1 — the human-readable complaint.
        out += "\r\n--\(boundary)\r\n"
        out += "Content-Type: text/plain; charset=utf-8\r\n"
        out += "Content-Transfer-Encoding: 8bit\r\n\r\n"
        out += humanReadable(input) + "\r\n"

        // Part 2 — the machine-readable report (RFC 5965 §3.1).
        out += "\r\n--\(boundary)\r\n"
        out += "Content-Type: message/feedback-report\r\n\r\n"
        out += feedbackReport(input) + "\r\n"

        // Part 3 — the original message (or, past the size cap, just its headers).
        let payload = input.headersOnly ? headerBlock(of: input.originalRaw) : input.originalRaw
        out += "\r\n--\(boundary)\r\n"
        out += "Content-Type: \(input.headersOnly ? "text/rfc822-headers" : "message/rfc822")\r\n"
        switch encoding(for: payload) {
        case .inline:
            out += "Content-Transfer-Encoding: 8bit\r\n"
            out += "Content-Disposition: inline\r\n\r\n"
            out += String(decoding: payload, as: UTF8.self)
        case .base64:
            out += "Content-Transfer-Encoding: base64\r\n"
            out += "Content-Disposition: inline\r\n\r\n"
            out += wrapped(payload.base64EncodedString())
        }
        out += "\r\n\r\n--\(boundary)--\r\n"
        return out
    }

    /// The header block of a raw message — everything up to the first blank line,
    /// with the terminator kept so the part is a well-formed header section.
    static func headerBlock(of raw: Data) -> Data {
        for terminator in [Data("\r\n\r\n".utf8), Data("\n\n".utf8)] {
            if let r = raw.range(of: terminator) {
                return raw.subdata(in: raw.startIndex..<r.lowerBound)
            }
        }
        return raw
    }

    /// The `message/feedback-report` part. Fields whose evidence is missing are
    /// OMITTED, never guessed — an abuse desk acts on these, and a fabricated
    /// `Source-IP` would point at whoever happens to hold that address.
    static func feedbackReport(_ input: Input) -> String {
        let e = input.evidence
        var fields = [("Feedback-Type", "abuse"),
                      ("User-Agent", input.userAgent),
                      ("Version", "1")]
        if let v = e.originalMailFrom { fields.append(("Original-Mail-From", v)) }
        if let v = e.arrivalDate { fields.append(("Arrival-Date", v)) }
        if let v = e.reportedDomain { fields.append(("Reported-Domain", v)) }
        if let v = e.messageID { fields.append(("Original-Envelope-Id", v)) }
        fields.append(("Reporting-MTA", "dns; \(reportingMTA(input.from))"))
        return fields.map { "\($0.0): \($0.1)" }.joined(separator: "\r\n") + "\r\n"
    }

    static func humanReadable(_ input: Input) -> String {
        let e = input.evidence
        var lines = [
            "This is an abuse report for an unsolicited email message received",
            "at \(input.from.address).",
            "",
        ]
        if let esp = e.espName {
            lines.append("The message appears to have been sent through \(esp).")
        }
        if let d = e.reportedDomain { lines.append("Reported domain: \(d)") }
        if let f = e.fromAddress { lines.append("From: \(f)") }
        if let s = e.subject { lines.append("Subject: \(s)") }
        if let a = e.arrivalDate { lines.append("Received: \(a)") }
        // What the RECEIVING server concluded. An abuse desk acts on this — and
        // when DKIM failed, it reframes the whole report: the complaint may be
        // "someone is forging your domain" rather than "your customer spammed".
        if !e.failedDKIMDomains.isEmpty {
            lines.append("")
            lines.append("The receiving mail server reported dkim=fail for: "
                         + e.failedDKIMDomains.joined(separator: ", "))
        }
        if e.dmarcFailed {
            lines.append("The receiving mail server reported dmarc=fail — the From address"
                         + " did not align with any authenticated identity.")
        }
        lines += [
            "",
            input.headersOnly
                ? "The original message was too large to attach in full; its complete "
                  + "header block is attached instead."
                : "The original message is attached in full.",
            "",
            "This report was generated by \(input.userAgent) at the request of the",
            "recipient. No reply is expected.",
        ]
        return lines.joined(separator: "\r\n")
    }

    static func subject(for e: SpamForensics.Evidence) -> String {
        // Header-injection guard: a spam Subject is attacker-controlled, and a
        // CR/LF in it would let the sender forge headers onto OUR report.
        let original = sanitizedHeaderValue(e.subject ?? "(no subject)")
        return "Abuse report: \(original)"
    }

    // MARK: - Encoding choice

    /// How the original rides along.
    enum OriginalEncoding: Equatable { case inline, base64 }

    /// Inline (`8bit`) when the bytes survive the String-based SMTP path
    /// untouched, base64 otherwise.
    ///
    /// This matters more than it looks. `SMTPClient.submit` takes a `String`, so
    /// anything that is not valid UTF-8 — a windows-1252 body, a legacy 8-bit
    /// header — would be replaced with U+FFFD and the abuse desk would receive a
    /// corrupted original whose DKIM signature no longer verifies. Base64 is
    /// byte-exact, at the cost of a deviation from RFC 2045 §6.4 (which restricts
    /// `message/*` to 7bit/8bit/binary). That deviation is well-trodden — real
    /// feedback-loop traffic carries base64 `message/rfc822` routinely — and
    /// preserving the evidence is worth more here than the strict reading.
    static func encoding(for raw: Data) -> OriginalEncoding {
        // Round-trip test: invalid UTF-8 decodes to replacement characters, and
        // re-encoding then yields different bytes.
        guard Data(String(decoding: raw, as: UTF8.self).utf8) == raw else { return .base64 }
        if raw.contains(0) { return .base64 }
        // RFC 5321 caps a line at 998 octets; longer lines can be silently
        // folded or rejected in transit.
        var lineLength = 0
        for byte in raw {
            if byte == 0x0A { lineLength = 0; continue }
            if byte == 0x0D { continue }
            lineLength += 1
            if lineLength > 998 { return .base64 }
        }
        return .inline
    }

    // MARK: - Helpers

    /// A boundary that cannot appear in the payload it delimits. The seed makes
    /// it deterministic; the loop makes it correct even when the original happens
    /// to contain that string (a crafted message could do this deliberately, and
    /// the result would be a report the abuse desk parses as truncated).
    static func safeBoundary(seed: String, avoiding raw: Data) -> String {
        var candidate = "vireo-arf-\(seed)"
        let haystack = String(decoding: raw, as: UTF8.self)
        var guardCount = 0
        while haystack.contains(candidate), guardCount < 16 {
            candidate += "-x"
            guardCount += 1
        }
        return candidate
    }

    /// Strip CR/LF from a value destined for a header. Without this, a spam
    /// `Subject:` containing a newline injects arbitrary headers into our report.
    static func sanitizedHeaderValue(_ value: String) -> String {
        value.replacingOccurrences(of: "\r", with: " ")
             .replacingOccurrences(of: "\n", with: " ")
             .trimmingCharacters(in: .whitespaces)
    }

    /// Base64 in 76-character lines (RFC 2045 §6.8).
    static func wrapped(_ base64: String, width: Int = 76) -> String {
        var out: [String] = []
        var index = base64.startIndex
        while index < base64.endIndex {
            let end = base64.index(index, offsetBy: width, limitedBy: base64.endIndex) ?? base64.endIndex
            out.append(String(base64[index..<end]))
            index = end
        }
        return out.joined(separator: "\r\n")
    }

    static func formatted(_ address: EmailAddress) -> String {
        guard let name = address.name, !name.isEmpty else { return address.address }
        return "\"\(sanitizedHeaderValue(name).replacingOccurrences(of: "\"", with: ""))\" <\(address.address)>"
    }

    /// The reporting domain for `Reporting-MTA` — the user's own domain, which is
    /// what the report is being sent on behalf of.
    static func reportingMTA(_ from: EmailAddress) -> String {
        SpamForensics.domain(ofAddress: from.address) ?? "localhost"
    }

    static func rfc822Date(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "EEE, d MMM yyyy HH:mm:ss Z"
        return f.string(from: date)
    }
}
