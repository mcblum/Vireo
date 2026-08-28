import Foundation

/// A fully-parsed single message from `notmuch show --format=json` — structured
/// headers plus the chosen display body. This is what the reader renders.
struct ParsedMessage: Identifiable, Hashable {
    let id: String
    let from: EmailAddress
    let to: [EmailAddress]
    var cc: [EmailAddress]
    /// The envelope recipient(s) from the topmost `Delivered-To` header, when
    /// the raw-header enrichment saw one (see `NotmuchClient.applying`). This
    /// is how mail addressed to an alias/plus-address that never appears in
    /// To/Cc (a Bcc, a forwarding rule) still resolves to the right send-as
    /// identity on reply.
    var deliveredTo: [EmailAddress] = []
    let subject: String
    let date: Date
    var tags: [String]

    /// The body we display. `isHTML` picks the render path: web view vs. plain.
    let body: String
    let isHTML: Bool

    /// File attachments (non-body parts with a filename). Inline images that the
    /// body already renders are excluded.
    var attachments: [Attachment] = []

    /// Inline body parts (rendered via `cid:` references in an HTML body).
    /// Excluded from `attachments`; carried by Forward so the original's
    /// embedded images ride the outgoing message (see ForwardedOriginal).
    var inlineParts: [InlinePart] = []

    /// Bytes of the inline parts the body actually references, keyed by bare
    /// Content-ID — fetched by the reader at load time so `cid:` images can
    /// render (WebKit has no handler for the cid: scheme; ReaderHTML rewrites
    /// them to data: URIs). Empty until a reader loads the message.
    var inlineData: [String: Data] = [:]

    /// One inline part: the notmuch part number to fetch its bytes, plus the
    /// Content-ID (bare, no angle brackets — the form `cid:` URLs reference).
    struct InlinePart: Hashable {
        let partID: Int
        let contentID: String
        let mimeType: String
    }

    /// Image parts with NO Content-ID — the iPhone-photo shape
    /// (`Content-Disposition: inline`, often on a plain-text message). Nothing
    /// can reference them, so before 0.0.57 they satisfied neither visibility
    /// gate (not a chip: disposition inline; not a body image: no cid) and
    /// were INVISIBLE — no chip, no render, no placeholder (field find
    /// 2026-08-03: "her phone renders it fine"). `contentID` is synthetic
    /// (`vireo-orphan-<part>`), the key the reader serves their bytes under.
    var orphanImageParts: [InlinePart] = []

    /// Does the HTML body reference this part via `cid:`? Tolerant where the
    /// old exact `contains` was not (2026-08-03 image audit): case-insensitive
    /// scheme and id (`CID:`, mixed-case Content-IDs), and bracketed
    /// references — literal `cid:<id>` or percent-encoded `cid:%3Cid%3E`.
    func references(_ part: InlinePart) -> Bool {
        guard isHTML else { return false }
        let lower = body.lowercased()
        let c = part.contentID.lowercased()
        return lower.contains("cid:\(c)")
            || lower.contains("cid:<\(c)>")
            || lower.contains("cid:%3c\(c)%3e")
    }

    /// Every image part the rendered body will NOT display via a `cid:`
    /// reference — the orphans above plus cid-bearing image parts the body
    /// never cites (and, for a plain-text body, every cid image). The reader
    /// appends these below the body, Apple Mail-style; `resolveInlineImages`
    /// fetches their bytes. Pure derivation so ReaderHTML's cache stays valid.
    var unrenderedImageParts: [InlinePart] {
        var out = orphanImageParts
        let cidImages = inlineParts.filter { $0.mimeType.lowercased().hasPrefix("image/") }
        out += cidImages.filter { !references($0) }
        return out
    }

    /// What a forward should carry as files: the chips plus any orphan image
    /// that ISN'T already a chip (no filename → synthesized), deduped by part.
    var forwardableAttachments: [Attachment] {
        let chipParts = Set(attachments.map(\.partID))
        let extras = orphanImageParts.filter { !chipParts.contains($0.partID) }.map { part in
            Attachment(partID: part.partID,
                       filename: "image-\(part.partID).\(Self.fileExtension(for: part.mimeType))",
                       mimeType: part.mimeType, byteSize: nil)
        }
        return attachments + extras
    }

    private static func fileExtension(for mime: String) -> String {
        switch mime.lowercased() {
        case "image/jpeg": return "jpg"
        case "image/png": return "png"
        case "image/gif": return "gif"
        case "image/webp": return "webp"
        case "image/heic", "image/heif": return "heic"
        case "image/tiff": return "tiff"
        default: return "img"
        }
    }

    /// `message/rfc822` (.eml) attachment parts — a forward-as-attachment.
    /// Surfaced at parse time; bytes fetch and parse at reader load (see
    /// `embeddedMessages`). The part keeps its ordinary attachment chip too.
    struct EmbeddedMessagePart: Hashable {
        let partID: Int
        let filename: String?
    }
    var embeddedMessageParts: [EmbeddedMessagePart] = []

    /// One PARSED embedded message (headers + best body + nested attachment
    /// names), resolved from an `EmbeddedMessagePart` by the reader's load —
    /// empty until then. Rendered inline as a forward card; a part that fails
    /// to parse simply never lands here (its chip is the fallback).
    struct EmbeddedMessage: Hashable {
        let partID: Int
        let from: String
        let date: String
        let subject: String
        let body: String
        let isHTML: Bool
        let attachmentNames: [String]
    }
    var embeddedMessages: [EmbeddedMessage] = []

    /// The maildir file(s) backing this message. notmuch dedups by Message-ID, so
    /// a message can have several files (e.g. a draft re-saved to the server before
    /// the old copy was expunged) — and `body` comes from only ONE of them.
    var filenames: [String] = []

    /// Parsed `List-Unsubscribe` headers, when the message advertises a way to
    /// unsubscribe (newsletters, marketing). Drives the reader's Unsubscribe button.
    var unsubscribe: UnsubscribeInfo? = nil

    /// The message's calendar part (a `text/calendar` body part or an .ics
    /// attachment), when it carries one — drives the reader's invite bar.
    /// `inline` holds the ICS text when notmuch's show JSON emitted it (it does
    /// for text/* parts); otherwise the bytes are fetched by `partID` on demand.
    var calendarPart: CalendarPart? = nil

    struct CalendarPart: Hashable {
        let partID: Int
        let inline: String?
        let filename: String?
    }

    var isUnread: Bool { tags.contains("unread") }
    var isFlagged: Bool { tags.contains("flagged") }
    var isInInbox: Bool { tags.contains("inbox") }
    var isDraft: Bool { tags.contains("draft") || filenames.contains(where: { Self.maildirFlags(of: $0).contains("D") }) }

    /// True when every backing file is expunge-pending (maildir `T` flag) or notmuch
    /// tagged it deleted — i.e. the message is a ghost awaiting `mbsync` expunge.
    /// These must not render as live mail: a trashed old draft copy showing stale
    /// content is how "my sent email lost a paragraph" happens.
    var isTrashed: Bool {
        if tags.contains("deleted") { return true }
        guard !filenames.isEmpty else { return false }
        return filenames.allSatisfy { Self.maildirFlags(of: $0).contains("T") }
    }

    /// The maildir info flags of a message file path — the letters after the
    /// `:2,` marker (e.g. `…,U=17:2,DST` → "DST"). Empty when the path has none.
    static func maildirFlags(of path: String) -> String {
        guard let r = path.range(of: ":2,", options: .backwards) else { return "" }
        return String(path[r.upperBound...])
    }

    /// Copy with a different Cc list — notmuch's JSON omits Cc, so we backfill it
    /// from the raw header block after parsing.
    func with(cc newCc: [EmailAddress]) -> ParsedMessage {
        var copy = self
        copy.cc = newCc
        return copy
    }

    /// Copy with `unread` cleared — lets cached views (the expanded-thread
    /// sub-rows) mirror an optimistic read without a notmuch refetch.
    func markedRead() -> ParsedMessage {
        var copy = self
        copy.tags = tags.filter { $0 != "unread" }
        return copy
    }

    /// Human folder label derived from notmuch tags, for the metadata bar.
    var folderLabel: String {
        let t = Set(tags)
        if t.contains("inbox") { return "Inbox" }
        if t.contains("sent") { return "Sent" }
        if t.contains("draft") || t.contains("drafts") { return "Drafts" }
        if t.contains("trash") || t.contains("deleted") { return "Trash" }
        if t.contains("spam") || t.contains("junk") { return "Spam" }
        if t.contains("archive") || t.contains("archived") { return "Archive" }
        return "All Mail"
    }
}

/// How a message says you can unsubscribe — parsed from the `List-Unsubscribe`
/// (RFC 2369) and `List-Unsubscribe-Post` (RFC 8058) headers.
struct UnsubscribeInfo: Hashable, Codable {
    var httpURL: String?        // an http(s) unsubscribe endpoint (browser hand-off for http)
    var mailto: String?         // a mailto: unsubscribe address (no "mailto:" prefix)
    var mailtoSubject: String?  // subject the mailto: specified, if any
    var oneClick: Bool          // RFC 8058: POST to httpURL with List-Unsubscribe=One-Click (https only)
    /// True when the link was scavenged from the message BODY (no header) —
    /// browser hand-off only, never a silent POST. Optional so old stores decode.
    var fromBody: Bool? = nil

    init(httpURL: String? = nil, mailto: String? = nil, mailtoSubject: String? = nil,
         oneClick: Bool = false, fromBody: Bool? = nil) {
        self.httpURL = httpURL
        self.mailto = mailto
        self.mailtoSubject = mailtoSubject
        self.oneClick = oneClick
        self.fromBody = fromBody
    }

    init?(listUnsubscribe raw: String?, post: String?) {
        guard let raw, !raw.isEmpty else { return nil }
        var http: String?
        var mail: String?
        // Tokens are angle-bracketed URLs separated by commas: <https://…>, <mailto:…>.
        for token in raw.split(separator: ",") {
            let t = token.trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
            let lower = t.lowercased()
            if lower.hasPrefix("https://") || lower.hasPrefix("http://") { http = t }
            else if lower.hasPrefix("mailto:") { mail = String(t.dropFirst("mailto:".count)) }
        }
        guard http != nil || mail != nil else { return nil }
        httpURL = http
        if let mail {
            if let q = mail.firstIndex(of: "?") {
                mailto = String(mail[..<q])
                mailtoSubject = Self.queryValue("subject", in: String(mail[mail.index(after: q)...]))
            } else {
                mailto = mail
            }
        }
        // RFC 8058 §3.1 mandates https for the one-click POST target. An http
        // URL still records (the Unsubscribe button hands the page to the
        // browser, where the user sees where they landed) — it just never gets
        // the SILENT POST, which would leak the click to a network observer
        // and can't authenticate the endpoint.
        oneClick = (post?.lowercased().contains("one-click") ?? false) && Self.isHTTPS(http)
    }

    /// The target for the silent RFC 8058 POST — non-nil only when the header
    /// promised one-click AND the URL is https. The scheme is re-checked here
    /// (not just at parse time) because persisted pre-0.0.49 subscription
    /// stores can carry `oneClick: true` alongside an http URL.
    var silentOneClickURL: URL? {
        guard oneClick, Self.isHTTPS(httpURL), let s = httpURL, let url = URL(string: s) else { return nil }
        return url
    }

    /// True when the string parses as a URL with an https scheme.
    static func isHTTPS(_ url: String?) -> Bool {
        guard let url, let scheme = URL(string: url)?.scheme else { return false }
        return scheme.lowercased() == "https"
    }

    private static func queryValue(_ key: String, in query: String) -> String? {
        for pair in query.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            if kv.count == 2, kv[0].lowercased() == key {
                return String(kv[1]).replacingOccurrences(of: "+", with: " ").removingPercentEncoding
            }
        }
        return nil
    }
}

/// One unsubscribe attempt and its raw outcome — kept on the subscription so the
/// row in the drawer can show exactly what the server said (or that we only
/// handed off to the browser / a mailto draft and can't know).
struct UnsubscribeAttempt: Codable, Hashable {
    enum Method: String, Codable {
        case oneClick = "one-click"   // RFC 8058 silent POST — outcome is knowable
        case browser  = "browser"     // opened the https page; user confirms there
        /// Opened the https page AND the preflight probe verified it loads
        /// (terminal 2xx) — the row toggles unsubscribed OPTIMISTICALLY
        /// (owner's ruling 2026-07-19); `via` carries the verification detail
        /// and the drawer row menu is the correction path.
        case browserOptimistic = "browser-optimistic"
        case mailto   = "mailto"      // opened a pre-filled unsubscribe draft
        case dohFetch = "doh-fetch"   // in-app page GET via DoH (DNS-blocked sheet)

        var label: String {
            switch self {
            case .oneClick:          "One-click POST"
            case .browser:           "Opened in browser"
            case .browserOptimistic: "Opened in browser (optimistic)"
            case .mailto:            "Unsubscribe email drafted"
            case .dohFetch:          "Fetched via secure DNS"
            }
        }
    }

    var date: Date
    var method: Method
    var target: String              // URL or mailto address the attempt went to
    var httpStatus: Int? = nil      // one-click only
    var error: String? = nil        // transport-level failure, if any
    var responseSnippet: String? = nil   // first ~2 KB of the response body
    var succeeded: Bool? = nil      // nil = unknowable (browser / mailto hand-off)
    /// Resolver provenance ("via Cloudflare DNS") when the POST bypassed the
    /// system DNS. Optional so pre-0.0.48 stores decode.
    var via: String? = nil
}

/// A mailing list the user is on, harvested from messages that carry a
/// `List-Unsubscribe`. Keyed by sender address so repeats collapse to one entry.
struct Subscription: Codable, Identifiable {
    var id: String              // dedup key: sender email, lowercased
    var senderName: String
    var senderEmail: String
    var info: UnsubscribeInfo
    var lastSubject: String
    var lastSeen: Date
    var unsubscribed: Bool = false
    /// Attempt history, newest last. Optional so pre-0.0.47 stores decode.
    var attempts: [UnsubscribeAttempt]? = nil

    var attemptLog: [UnsubscribeAttempt] { attempts ?? [] }

    /// The most recent attempt failed and the list is still subscribed — the
    /// "needs another go" state the drawer's Failed filter and Retry button key on.
    var lastAttemptFailed: Bool { !unsubscribed && attemptLog.last?.succeeded == false }
}

/// The Subscriptions tab's state filter (segmented control above the list).
enum SubscriptionFilter: String, CaseIterable, Identifiable {
    case all = "All", subscribed = "Subscribed", unsubscribed = "Unsubscribed", failed = "Failed"

    var id: String { rawValue }

    func matches(_ s: Subscription) -> Bool {
        switch self {
        case .all:          true
        case .subscribed:   !s.unsubscribed
        case .unsubscribed: s.unsubscribed
        case .failed:       s.lastAttemptFailed
        }
    }
}

/// One downloadable attachment, identified by its notmuch part number (used to
/// fetch the decoded bytes via `notmuch show --part=N`).
struct Attachment: Identifiable, Hashable {
    let partID: Int
    let filename: String
    let mimeType: String
    let byteSize: Int?      // encoded length reported by notmuch, nil if unknown

    var id: Int { partID }
}
