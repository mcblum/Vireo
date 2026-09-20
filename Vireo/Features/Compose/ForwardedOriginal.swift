import Foundation

/// The original message a Forward or a Reply carries — VERBATIM.
///
/// The carried message must go out as the user received it, not as Vireo's
/// rendering of it. The reader's sanitize/plainText passes are view-only:
/// flattening the original into editable quote text sent the *view* (formatting,
/// layout, and images lost). So an HTML original rides the draft as this opaque
/// block — the editor holds only the user's own words, and at send the original
/// HTML (plus its `cid:` inline images) is appended below them. `kind` decides
/// the framing: a forward gets the conventional "Forwarded message" header, a
/// reply gets an attribution line + `<blockquote>` wrap (0.0.55). Plain-text
/// originals don't need this: their quoted text IS the original, so they keep
/// the editable-quote path.
///
/// Codable so DraftStore can persist it across relaunch with the draft.
struct ForwardedOriginal: Codable, Hashable {
    /// How the carried original is framed at send. Decoded tolerantly: draft
    /// records written before 0.0.55 have no `kind` and mean `.forward`.
    enum Kind: String, Codable {
        case forward
        case replyQuote
    }

    /// An embedded image the original's HTML references via `cid:`. Bytes load
    /// async from notmuch after the composer opens (same staging as forwarded
    /// file attachments).
    struct InlineImage: Codable, Hashable {
        let cid: String
        let mimeType: String
        let data: Data
    }

    let fromDisplay: String
    let date: Date
    let subject: String
    let toDisplay: String
    let ccDisplay: String
    /// The original body HTML, prepared for embedding (scripts dropped, head
    /// styles hoisted) — see `HTMLSanitizer.forwardableHTML`.
    let html: String
    /// Readable flattening of the original, for the outgoing text/plain part.
    let plain: String
    var kind: Kind = .forward
    var inlineImages: [InlineImage] = []

    init(of m: ParsedMessage, html: String, plain: String, kind: Kind = .forward) {
        fromDisplay = m.from.display
        date = m.date
        subject = m.subject
        toDisplay = m.to.map(\.display).joined(separator: ", ")
        ccDisplay = m.cc.map(\.display).joined(separator: ", ")
        self.html = html
        self.plain = plain
        self.kind = kind
    }

    private enum CodingKeys: String, CodingKey {
        case fromDisplay, date, subject, toDisplay, ccDisplay, html, plain, kind, inlineImages
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        fromDisplay = try c.decode(String.self, forKey: .fromDisplay)
        date = try c.decode(Date.self, forKey: .date)
        subject = try c.decode(String.self, forKey: .subject)
        toDisplay = try c.decode(String.self, forKey: .toDisplay)
        ccDisplay = try c.decode(String.self, forKey: .ccDisplay)
        html = try c.decode(String.self, forKey: .html)
        plain = try c.decode(String.self, forKey: .plain)
        kind = try c.decodeIfPresent(Kind.self, forKey: .kind) ?? .forward
        inlineImages = try c.decodeIfPresent([InlineImage].self, forKey: .inlineImages) ?? []
    }
}

/// Assembles a draft's outgoing content — the editor's serialized body plus,
/// for a forward or reply, the carried original below it. The ONE place drafts
/// become html/plain/inline for the Mailer, shared by Send and server-draft
/// save so the saved draft and the sent message can never disagree.
enum OutgoingContent {
    static func assemble(from draft: ComposeDraft) -> (html: String, plain: String, inline: [Mailer.Outgoing.Inline]) {
        // HTML MODE (0.0.81): the body IS the message. It goes out verbatim —
        // no serializer, no wrapper here (Mailer's OutgoingHTMLDocument decides
        // that), and no quote/forward furniture appended: a designed email is a
        // complete document, and splicing an attribution block after </html>
        // produces markup no client renders the way the author saw it. HTML
        // mode is for composing, not for replying.
        //
        // The text/plain alternative is extracted from the same HTML, so a
        // plain-text reader still gets the words (HTMLSanitizer.plainText is
        // the same SwiftSoup pass replies use for quoting).
        if let html = draft.htmlBody {
            return (html, HTMLSanitizer.plainText(from: html), [])
        }
        let (editorHTML, editorInline) = RichTextSerializer.htmlWithInline(
            from: draft.body, preservingImageMetadata: draft.preserveImageMetadata)
        var inline = editorInline.map { Mailer.Outgoing.Inline(cid: $0.cid, mimeType: $0.mimeType, data: $0.data) }
        guard let fwd = draft.forwardedOriginal else {
            return (editorHTML, RichTextSerializer.plain(from: draft.body), inline)
        }
        let html: String
        let plain: String
        switch fwd.kind {
        case .forward:
            html = editorHTML + headerHTML(fwd) + fwd.html
            plain = RichTextSerializer.plain(from: draft.body) + "\n\n" + headerPlain(fwd) + "\n\n" + fwd.plain
        case .replyQuote:
            html = editorHTML + quoteHTML(fwd)
            plain = RichTextSerializer.plain(from: draft.body) + "\n\n" + quotePlain(fwd)
        }
        var seen = Set(inline.map(\.cid))
        for img in fwd.inlineImages where seen.insert(img.cid).inserted {
            inline.append(Mailer.Outgoing.Inline(cid: img.cid, mimeType: img.mimeType, data: img.data))
        }
        return (html, plain, inline)
    }

    /// The full wire-shape for a draft: assembly above plus headers,
    /// recipients, and attachments. The ONE Outgoing constructor — the
    /// composer's Send and a scheduled fire must build byte-identical
    /// messages (the chosen send-as identity rides the From header AND, via
    /// Mailer.send, the SMTP MAIL FROM envelope; the signature was inserted
    /// at draft creation).
    ///
    /// `listMembers` resolves the draft's mailing-list chips (0.0.69) — THIS
    /// is the moment a "Book Club" chip becomes addresses, so both send paths
    /// expand against the store's current roster. Callers validated the refs
    /// first (composer error / scheduled park); an unresolvable ref here
    /// expands to nothing rather than crashing an already-validated send.
    static func outgoing(from draft: ComposeDraft, account: Account,
                         listMembers: (UUID) -> [EmailAddress]? = { _ in nil }) -> Mailer.Outgoing {
        let (html, plain, inline) = assemble(from: draft)
        return Mailer.Outgoing(
            from: account.outgoingFrom(as: draft.fromIdentity),
            to: MailingListExpansion.expand(draft.to, refs: draft.toLists, resolve: listMembers),
            cc: MailingListExpansion.expand(draft.cc, refs: draft.ccLists, resolve: listMembers),
            bcc: MailingListExpansion.expand(draft.bcc, refs: draft.bccLists, resolve: listMembers),
            subject: draft.subject,
            html: html,
            plain: plain,
            inReplyTo: draft.inReplyTo,
            references: draft.references,
            attachments: draft.attachments.map {
                Mailer.Outgoing.Attachment(filename: $0.filename, mimeType: $0.mimeType, data: $0.data)
            },
            inlineImages: inline)
    }

    /// The conventional forwarded-message header (the form every client's quote
    /// detection already recognizes), as minimal HTML.
    static func headerHTML(_ fwd: ForwardedOriginal) -> String {
        var lines = [
            "---------- Forwarded message ----------",
            "From: \(escape(fwd.fromDisplay))",
            "Date: \(escape(dateString(fwd.date)))",
            "Subject: \(escape(fwd.subject))",
            "To: \(escape(fwd.toDisplay))",
        ]
        if !fwd.ccDisplay.isEmpty { lines.append("Cc: \(escape(fwd.ccDisplay))") }
        return "<br><div>\(lines.joined(separator: "<br>"))</div><br>"
    }

    static func headerPlain(_ fwd: ForwardedOriginal) -> String {
        var lines = [
            "---------- Forwarded message ----------",
            "From: \(fwd.fromDisplay)",
            "Date: \(dateString(fwd.date))",
            "Subject: \(fwd.subject)",
            "To: \(fwd.toDisplay)",
        ]
        if !fwd.ccDisplay.isEmpty { lines.append("Cc: \(fwd.ccDisplay)") }
        return lines.joined(separator: "\n")
    }

    /// The attribution line above a reply quote — the exact shape every
    /// client's quote detection (including our own reader's
    /// `HTMLSanitizer.attributionPatterns`, `^on\s.+\swrote:$`) recognizes.
    /// Shared by the HTML and plain parts so they can never drift.
    static func attributionLine(_ fwd: ForwardedOriginal) -> String {
        "On \(dateString(fwd.date)), \(fwd.fromDisplay) wrote:"
    }

    /// A reply's carried original: attribution line, then the original HTML
    /// wrapped in a `<blockquote>`. The inline style is the Gmail-compatible
    /// quote bar — recipients' clients render HTML mail as-is (no client
    /// stylesheet applies), so the bar must ride inline or nothing shows.
    static func quoteHTML(_ fwd: ForwardedOriginal) -> String {
        "<br><div>\(escape(attributionLine(fwd)))</div>"
            + "<blockquote style=\"margin:0 0 0 0.8ex;border-left:1px solid #ccc;padding-left:1ex\">"
            + fwd.html
            + "</blockquote>"
    }

    /// The text/plain mirror: attribution, then every line of the flattened
    /// original prefixed "> " (the universal plain-text quote convention).
    static func quotePlain(_ fwd: ForwardedOriginal) -> String {
        let quoted = fwd.plain
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { "> \($0)" }
            .joined(separator: "\n")
        return attributionLine(fwd) + "\n" + quoted
    }

    private static func dateString(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .shortened)
    }

    private static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
         .replacingOccurrences(of: "<", with: "&lt;")
         .replacingOccurrences(of: ">", with: "&gt;")
    }
}
