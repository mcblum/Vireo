import Foundation

/// Memoized reader-body builder. Sanitize (SwiftSoup parse #1) + linkify
/// (parse #2) are pure functions of (message, mode, quotes, remote-images) and
/// far too slow for the main thread on large HTML mail — so results cache by
/// key and ReaderView.load() pre-warms each thread off the main actor before
/// it renders. NSCache: thread-safe, evicts under memory pressure.
enum ReaderHTML {
    private static let cache: NSCache<NSString, NSString> = {
        let c = NSCache<NSString, NSString>()
        c.countLimit = 300
        return c
    }()

    nonisolated static func built(_ m: ParsedMessage, reader: Bool,
                                  stripQuotes: Bool, loadRemote: Bool,
                                  preExpandQuotes: Bool = true) -> String {
        // `embeddedMessages` resolves asynchronously at load time (like
        // inlineData) — the count keys the cache so a pre-resolution build
        // can't mask the resolved forward cards.
        let key = "\(m.id)|\(reader)|\(stripQuotes)|\(loadRemote)|p\(preExpandQuotes)|e\(m.embeddedMessages.count)" as NSString
        if let hit = cache.object(forKey: key) { return hit as String }
        let html = build(m, reader: reader, stripQuotes: stripQuotes, loadRemote: loadRemote,
                         preExpandQuotes: preExpandQuotes)
        cache.setObject(html as NSString, forKey: key)
        return html
    }

    /// Whether the READER render of `m` shows anything at all — false swaps
    /// the web view for the no-content fallback (image-only marketing mail
    /// with remote images blocked renders a solid blank page otherwise).
    /// Memoized like built() and pre-warmed by load(), so the render path is
    /// a cache hit, not a main-thread parse.
    private static let visibleFlags: NSCache<NSString, NSNumber> = {
        let c = NSCache<NSString, NSNumber>()
        c.countLimit = 300
        return c
    }()

    nonisolated static func hasVisibleContent(_ m: ParsedMessage, stripQuotes: Bool,
                                              loadRemote: Bool) -> Bool {
        guard m.isHTML else {
            return !m.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let key = "\(m.id)|visible|\(stripQuotes)|\(loadRemote)|e\(m.embeddedMessages.count)" as NSString
        if let hit = visibleFlags.object(forKey: key) { return hit.boolValue }
        let html = built(m, reader: true, stripQuotes: stripQuotes, loadRemote: loadRemote)
        let visible = HTMLSanitizer.hasVisibleContent(html, allowRemoteImages: loadRemote)
        visibleFlags.setObject(NSNumber(value: visible), forKey: key)
        return visible
    }

    private nonisolated static func build(_ m: ParsedMessage, reader: Bool,
                                          stripQuotes: Bool, loadRemote: Bool,
                                          preExpandQuotes: Bool) -> String {
        // cid: image references pass through untouched — MailWebView speaks the
        // cid: scheme natively (CIDSchemeHandler serves the part bytes), so the
        // HTML stays small. An early data:-URI rewrite here pushed multi-MB
        // base64 strings through TWO SwiftSoup parses per message (field report:
        // "a very long time to load").
        let body: String
        if reader {
            if m.isHTML {
                let sanitized = HTMLSanitizer.sanitize(m.body, allowRemoteImages: loadRemote,
                                                       stripQuotes: stripQuotes, subject: m.subject,
                                                       preExpandDominantQuote: preExpandQuotes).html
                body = Linkify.linkify(inSanitizedHTML: sanitized)
            } else if stripQuotes {
                // Plaintext parity (0.0.70): a forward marker protects its
                // tail (card), a reply tail collapses behind the chip.
                body = plaintextDisplayHTML(m.body, preExpand: preExpandQuotes)
            } else {
                body = "<div style=\"white-space:pre-wrap\">\(Linkify.escapedLinkified(m.body))</div>"
            }
        } else {
            if m.isHTML {
                body = stripQuotes
                    ? HTMLSanitizer.stripQuotesHTML(m.body, subject: m.subject,
                                                    preExpandDominantQuote: preExpandQuotes)
                    : m.body
            } else {
                let text = stripQuotes ? HTMLSanitizer.stripQuotesPlaintext(m.body) : m.body
                body = "<pre>\(Linkify.escapedLinkified(text))</pre>"
            }
        }
        // Embedded rfc822 forwards render as cards in reader mode only —
        // Original stays the sender's raw markup (the chip still saves them).
        return body + unrenderedImagesHTML(m) + (reader ? embeddedMessagesHTML(m) : "")
    }

    /// A plaintext body assembled for the reader (E6): visible text, then a
    /// forward card for a marker-protected tail, then a collapse chip for a
    /// reply tail — with the E3 proportionality guard deciding whether the
    /// chip renders pre-expanded (`preExpand` false disables the guard, same
    /// thread-context contract as `sanitize`).
    nonisolated static func plaintextDisplayHTML(_ text: String, preExpand: Bool = true) -> String {
        let split = HTMLSanitizer.splitPlaintextForDisplay(text)
        var out = ""
        if !split.visible.isEmpty {
            out += "<div style=\"white-space:pre-wrap\">\(Linkify.escapedLinkified(split.visible))</div>"
        }
        if let fwd = split.forwarded {
            let attribution = HTMLSanitizer.parseForwardAttribution(in: fwd)
            var meta = ""
            if attribution.isParseable {
                let rows: [(String, String?)] = [("From", attribution.from), ("Date", attribution.date),
                                                 ("Subject", attribution.subject)]
                let rendered = rows.compactMap { name, value in
                    value.map { "<div class=\"vireo-forward-meta-row\">\(name): \(ReaderView.escaped($0))</div>" }
                }
                meta = "<div class=\"vireo-forward-meta\">\(rendered.joined())</div>"
            }
            out += """
            <div class="\(HTMLSanitizer.forwardCardClass)">\
            <div class="vireo-forward-label">\(HTMLSanitizer.forwardCardLabel)</div>\
            <a class="\(HTMLSanitizer.forwardOpenLinkClass)" href="pmfwd:0">\(HTMLSanitizer.forwardOpenLinkLabel)</a>\(meta)\
            <div class="vireo-forward-body"><div style="white-space:pre-wrap">\(Linkify.escapedLinkified(fwd))</div></div>\
            </div>
            """
        }
        if let tail = split.collapsed {
            let open = preExpand
                && split.visible.count < HTMLSanitizer.quoteGuardMinSurvivorChars
                && tail.count > split.visible.count * HTMLSanitizer.quoteGuardDominanceRatio
            out += """
            <details class="\(HTMLSanitizer.quoteWrapperClass)"\(open ? " open" : "")>\
            <summary><div class="\(HTMLSanitizer.quoteShowLabelClass)">\(HTMLSanitizer.quoteSummaryLabel)</div>\
            <div class="\(HTMLSanitizer.quoteHideLabelClass)">\(HTMLSanitizer.quoteSummaryOpenLabel)</div></summary>\
            <div style="white-space:pre-wrap">\(Linkify.escapedLinkified(tail))</div>\
            </details>
            """
        }
        return out.isEmpty ? "<div style=\"white-space:pre-wrap\"></div>" : out
    }

    /// Every resolved `message/rfc822` attachment as an inline forward card
    /// (E5) — mini-header, recursively sanitized body with remote images
    /// blocked, nested attachments as inert name chips. Appended below the
    /// body like the unrendered-images strip.
    /// Fetch the bytes of every image the reader will show: inline parts the
    /// HTML references via `cid:`, PLUS the unrendered set — orphan images
    /// (no Content-ID; the iPhone-photo shape) and cid images the body never
    /// cites — which ReaderHTML appends below the body, Apple Mail-style.
    /// Runs on the reader's own load (a user gesture); the embedded-forward
    /// window reuses it for its carrier message. One summary log line per
    /// message with images: the line that answers "the image doesn't render"
    /// field reports (2026-08-03).
    nonisolated static func resolvingInlineImages(_ thread: [ParsedMessage],
                                                  notmuch: NotmuchClient) async -> [ParsedMessage] {
        var out = thread
        for i in out.indices {
            let m = out[i]
            let unrendered = m.unrenderedImageParts
            guard m.inlineData.isEmpty,
                  (m.isHTML && !m.inlineParts.isEmpty
                    && m.body.range(of: "cid:", options: .caseInsensitive) != nil)
                    || !unrendered.isEmpty else { continue }
            var resolved: [String: Data] = [:]
            var referenced = 0
            if m.isHTML {
                for part in m.inlineParts where m.references(part) {
                    referenced += 1
                    guard let bytes = try? await notmuch.attachmentData(messageID: m.id,
                                                                        partID: part.partID),
                          !bytes.isEmpty else { continue }
                    resolved[part.contentID] = bytes
                }
            }
            for part in unrendered where resolved[part.contentID] == nil {
                guard let bytes = try? await notmuch.attachmentData(messageID: m.id,
                                                                    partID: part.partID),
                      !bytes.isEmpty else { continue }
                resolved[part.contentID] = bytes
            }
            out[i].inlineData = resolved
            DebugLog.log("reader: images for \(m.id) — inline=\(m.inlineParts.count) referenced=\(referenced) unrendered=\(unrendered.count) resolved=\(resolved.count)")
        }
        return out
    }

    private nonisolated static func embeddedMessagesHTML(_ m: ParsedMessage) -> String {
        guard !m.embeddedMessages.isEmpty else { return "" }
        return m.embeddedMessages.map { forwardCardHTML(for: $0, openable: true) }.joined()
    }

    /// One embedded message's card. Internal (not private) as a test pin.
    /// `openable` adds the "Open in New Window" link (`pmembed:` — the
    /// JS-free link channel; the hosting view owns the window) — true for
    /// inline cards, false where there is no window to open from (the
    /// embedded-message window itself, which reuses the inner render).
    nonisolated static func forwardCardHTML(for e: ParsedMessage.EmbeddedMessage,
                                            openable: Bool = false) -> String {
        let open = openable
            ? "<a class=\"\(HTMLSanitizer.forwardOpenLinkClass)\" href=\"pmembed:\(e.partID)\">\(HTMLSanitizer.forwardOpenLinkLabel)</a>"
            : ""
        return """
        <div class="\(HTMLSanitizer.forwardCardClass)">\
        <div class="vireo-forward-label">\(HTMLSanitizer.forwardCardLabel)</div>\(open)\
        \(forwardCardInnerHTML(for: e))\
        </div>
        """
    }

    /// The card's content without the bordered card chrome: mini-header,
    /// sanitized body, nested-attachment chips. The embedded-message window
    /// renders THIS as its whole page (its title bar plays the card label).
    nonisolated static func forwardCardInnerHTML(for e: ParsedMessage.EmbeddedMessage) -> String {
        var meta = ""
        let rows: [(String, String)] = [("From", e.from), ("Date", e.date), ("Subject", e.subject)]
            .filter { !$0.1.isEmpty }
        if !rows.isEmpty {
            let rendered = rows.map {
                "<div class=\"vireo-forward-meta-row\">\($0.0): \(ReaderView.escaped($0.1))</div>"
            }
            meta = "<div class=\"vireo-forward-meta\">\(rendered.joined())</div>"
        }
        let inner: String
        if e.isHTML {
            // Recursively sanitized; an embedded (foreign) message's remote
            // images stay blocked regardless of the carrier's Load Images.
            let sanitized = HTMLSanitizer.sanitize(e.body, allowRemoteImages: false, stripQuotes: false).html
            inner = Linkify.linkify(inSanitizedHTML: sanitized)
        } else {
            inner = "<div style=\"white-space:pre-wrap\">\(Linkify.escapedLinkified(e.body))</div>"
        }
        var chips = ""
        if !e.attachmentNames.isEmpty {
            let rendered = e.attachmentNames.map {
                "<div class=\"vireo-forward-attachment-chip\">\(ReaderView.escaped($0))</div>"
            }
            chips = "<div class=\"vireo-forward-attachments\">\(rendered.joined())</div>"
        }
        return "\(meta)<div class=\"vireo-forward-body\">\(inner)</div>\(chips)"
    }

    /// The images the body itself won't show — orphans (no Content-ID; the
    /// iPhone-photo shape) and uncited cid parts — appended below the body in
    /// BOTH modes, the way Apple Mail renders attached photos. Served through
    /// the same cid: handler; styles inline because Original mode has no
    /// reader.css. Empty string when there's nothing to append (cache-safe:
    /// derived from the message alone).
    private nonisolated static func unrenderedImagesHTML(_ m: ParsedMessage) -> String {
        let parts = m.unrenderedImageParts
        guard !parts.isEmpty else { return "" }
        let imgs = parts.map {
            "<img src=\"cid:\($0.contentID)\" alt=\"\" style=\"display:block;max-width:100%;height:auto;margin:12px 0 0;border-radius:6px\">"
        }.joined()
        return "<div class=\"vireo-attached-images\">\(imgs)</div>"
    }
}
