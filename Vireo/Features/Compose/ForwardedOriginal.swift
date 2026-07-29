import Foundation

/// The original message a Forward carries — VERBATIM.
///
/// Forwarding must deliver the email the user received, not Vireo's rendering
/// of it. The reader's sanitize/plainText passes are view-only: flattening the
/// original into editable quote text forwarded the *view* (formatting, layout,
/// and images lost). So an HTML original rides the draft as this opaque block —
/// the editor holds only the user's own words, and at send the original HTML
/// (plus its `cid:` inline images) is appended below them under a standard
/// "Forwarded message" header. Plain-text originals don't need this: their
/// quoted text IS the original, so they keep the editable-quote path.
///
/// Codable so DraftStore can persist it across relaunch with the draft.
struct ForwardedOriginal: Codable, Hashable {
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
    var inlineImages: [InlineImage] = []

    init(of m: ParsedMessage, html: String, plain: String) {
        fromDisplay = m.from.display
        date = m.date
        subject = m.subject
        toDisplay = m.to.map(\.display).joined(separator: ", ")
        ccDisplay = m.cc.map(\.display).joined(separator: ", ")
        self.html = html
        self.plain = plain
    }
}

/// Assembles a draft's outgoing content — the editor's serialized body plus,
/// for a forward, the carried original below it. The ONE place drafts become
/// html/plain/inline for the Mailer, shared by Send and server-draft save so
/// the saved draft and the sent message can never disagree.
enum OutgoingContent {
    static func assemble(from draft: ComposeDraft) -> (html: String, plain: String, inline: [Mailer.Outgoing.Inline]) {
        let (editorHTML, editorInline) = RichTextSerializer.htmlWithInline(
            from: draft.body, preservingImageMetadata: draft.preserveImageMetadata)
        var inline = editorInline.map { Mailer.Outgoing.Inline(cid: $0.cid, mimeType: $0.mimeType, data: $0.data) }
        guard let fwd = draft.forwardedOriginal else {
            return (editorHTML, RichTextSerializer.plain(from: draft.body), inline)
        }
        let html = editorHTML + headerHTML(fwd) + fwd.html
        let plain = RichTextSerializer.plain(from: draft.body) + "\n\n" + headerPlain(fwd) + "\n\n" + fwd.plain
        var seen = Set(inline.map(\.cid))
        for img in fwd.inlineImages where seen.insert(img.cid).inserted {
            inline.append(Mailer.Outgoing.Inline(cid: img.cid, mimeType: img.mimeType, data: img.data))
        }
        return (html, plain, inline)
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

    private static func dateString(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .shortened)
    }

    private static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
         .replacingOccurrences(of: "<", with: "&lt;")
         .replacingOccurrences(of: ">", with: "&gt;")
    }
}
