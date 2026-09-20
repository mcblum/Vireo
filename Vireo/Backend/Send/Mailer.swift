import Foundation

/// Outbound path. notmuch only reads mail — sending is entirely on us.
///
/// Builds a clean multipart/alternative MIME message (text/plain + minimal
/// semantic text/html) from the constrained compose output. SMTP/Gmail-API
/// submission is the next step; for now `saveDraft` writes the assembled
/// RFC822 to disk so the whole pipeline is exercised and inspectable.
actor Mailer {
    struct Outgoing {
        let from: EmailAddress
        let to: [EmailAddress]
        let cc: [EmailAddress]
        /// Blind recipients: delivered to (RCPT TO) but NEVER emitted as a
        /// header — that's the whole point of Bcc.
        var bcc: [EmailAddress] = []
        let subject: String
        let html: String
        let plain: String
        let inReplyTo: String?
        let references: [String]
        var attachments: [Attachment] = []
        var inlineImages: [Inline] = []
        /// A stable Message-ID (bare, no angle brackets). Set for server drafts so
        /// re-saving replaces the same message; nil for sends (a fresh id is generated).
        var messageID: String? = nil
        /// An iCalendar body riding the message (iMIP — RSVP replies). Emitted
        /// as an extra `text/calendar; method=…` part after text/html inside
        /// the multipart/alternative — the shape Google/Outlook/Apple use.
        var calendar: CalendarPayload? = nil

        struct CalendarPayload {
            let method: String   // "REPLY" for RSVPs
            let ics: String
        }

        struct Attachment {
            let filename: String
            let mimeType: String
            let data: Data
        }
        struct Inline {
            let cid: String
            let mimeType: String
            let data: Data
        }
    }

    enum MailerError: LocalizedError {
        case noCredential(String)
        case noRecipients
        var errorDescription: String? {
            switch self {
            case .noCredential(let acct): return "No app password in Keychain for \(acct)."
            case .noRecipients: return "Add at least one recipient."
            }
        }
    }

    /// Submit via the account's SMTP server (host/port/TLS mode all come from
    /// the server definition). The caller resolves `auth` (password from
    /// Keychain, or an OAuth access token). Returns the exact RFC822 that was
    /// sent, so the caller can APPEND the same bytes (one shared
    /// Message-ID/Date) to the Sent folder.
    @discardableResult
    func send(_ message: Outgoing, server: MailServer,
              username: String, auth: SMTPClient.Auth) async throws -> String {
        let recipients = (message.to + message.cc + message.bcc).map(\.address).filter { !$0.isEmpty }
        guard !recipients.isEmpty else { throw MailerError.noRecipients }
        let raw = buildMIME(message)
        let smtp = SMTPClient(server: server)
        try await smtp.submit(message: raw,
                              from: message.from.address,
                              recipients: recipients,
                              username: username,
                              auth: auth)
        return raw
    }

    /// Assemble the RFC822 bytes without sending — for an IMAP APPEND (a server-side draft).
    func rfc822(_ message: Outgoing) -> String { buildMIME(message) }

    /// Assemble the message and save it as an .eml under Application Support.
    @discardableResult
    func saveDraft(_ message: Outgoing) async throws -> URL {
        let dir = BundledTools.supportDirectory.appendingPathComponent("Drafts", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("\(UUID().uuidString).eml")
        try buildMIME(message).data(using: .utf8)?.write(to: url)
        return url
    }

    // MARK: - MIME

    private func buildMIME(_ m: Outgoing) -> String {
        var headers = [
            "From: \(format(m.from))",
            "To: \(m.to.map(format).joined(separator: ", "))",
        ]
        if !m.cc.isEmpty { headers.append("Cc: \(m.cc.map(format).joined(separator: ", "))") }
        headers.append("Subject: \(m.subject)")
        headers.append("Date: \(Self.rfc822Date())")
        headers.append("Message-ID: \(m.messageID.map { "<\($0)>" } ?? Self.messageID(for: m.from.address))")
        if let irt = m.inReplyTo { headers.append("In-Reply-To: <\(irt)>") }
        if !m.references.isEmpty {
            headers.append("References: \(m.references.map { "<\($0)>" }.joined(separator: " "))")
        }
        headers.append("MIME-Version: 1.0")

        // A fragment gets the wrapper; a body that is already a complete
        // document (an HTML-mode draft from a designed template) is passed
        // through so its own <head>/<style> survives. See OutgoingHTMLDocument.
        let htmlDoc = OutgoingHTMLDocument.document(for: m.html)
        // Innermost: the text body (plain + html alternatives, plus the
        // iCalendar part when this message carries one — an RSVP's METHOD:REPLY.
        // base64 keeps the ICS's required CRLF line endings intact on the wire).
        let alt = boundary("alt")
        var altParts = [
            "--\(alt)", "Content-Type: text/plain; charset=utf-8", "", m.plain,
            "--\(alt)", "Content-Type: text/html; charset=utf-8", "", htmlDoc,
        ]
        if let cal = m.calendar {
            altParts += part(boundary: alt,
                             contentType: "text/calendar; charset=utf-8; method=\(cal.method)",
                             extraHeaders: [],
                             data: Data(cal.ics.utf8))
        }
        altParts.append("--\(alt)--")
        var entity = mimeBlock("multipart/alternative; boundary=\"\(alt)\"",
                               body: altParts.joined(separator: "\r\n"))

        // Inline images → multipart/related wrapping the body + cid image parts.
        if !m.inlineImages.isEmpty {
            let rel = boundary("rel")
            var parts = ["--\(rel)", entity]
            for img in m.inlineImages {
                parts += part(boundary: rel, contentType: img.mimeType,
                              extraHeaders: ["Content-ID: <\(img.cid)>", "Content-Disposition: inline"],
                              data: img.data)
            }
            parts.append("--\(rel)--")
            entity = mimeBlock("multipart/related; boundary=\"\(rel)\"", body: parts.joined(separator: "\r\n"))
        }

        // File attachments → multipart/mixed wrapping everything above + each file.
        if !m.attachments.isEmpty {
            let mixed = boundary("mixed")
            var parts = ["--\(mixed)", entity]
            for att in m.attachments {
                parts += part(boundary: mixed, contentType: "\(att.mimeType); name=\"\(att.filename)\"",
                              extraHeaders: ["Content-Disposition: attachment; filename=\"\(att.filename)\""],
                              data: att.data)
            }
            parts.append("--\(mixed)--")
            entity = mimeBlock("multipart/mixed; boundary=\"\(mixed)\"", body: parts.joined(separator: "\r\n"))
        }

        return headers.joined(separator: "\r\n") + "\r\n" + entity
    }

    /// A MIME entity: a Content-Type header, a blank line, then the body.
    private func mimeBlock(_ contentType: String, body: String) -> String {
        "Content-Type: \(contentType)\r\n\r\n\(body)"
    }

    /// A base64 leaf part (lines, to be joined into the enclosing multipart).
    private func part(boundary: String, contentType: String, extraHeaders: [String], data: Data) -> [String] {
        ["--\(boundary)", "Content-Type: \(contentType)", "Content-Transfer-Encoding: base64"]
            + extraHeaders + ["", data.base64EncodedString(options: .lineLength76Characters)]
    }

    private func boundary(_ tag: String) -> String { "pm-\(tag)-\(UUID().uuidString)" }

    private static func rfc822Date() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        return f.string(from: Date())
    }

    private static func messageID(for address: String) -> String {
        let domain = address.split(separator: "@").last.map(String.init) ?? "vireo.local"
        return "<\(UUID().uuidString)@\(domain)>"
    }

    private func format(_ a: EmailAddress) -> String {
        if let name = a.name, !name.isEmpty { return "\(name) <\(a.address)>" }
        return a.address
    }
}
