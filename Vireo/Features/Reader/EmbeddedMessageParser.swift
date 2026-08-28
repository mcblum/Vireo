import Foundation

/// A LIGHT RFC822/MIME reader for `message/rfc822` (.eml) attachments — just
/// enough to render a forwarded message inline as a card (0.0.70 E5):
/// header block + best body (html > plain) + nested attachment NAMES. This is
/// display-only best-effort, not a mail parser: anything it can't make sense
/// of returns nil and the attachment chip stays the visible fallback.
///
/// Pure (no notmuch, no I/O) — the reader fetches the part bytes through the
/// existing notmuch part-fetch path and hands them here off the main actor.
enum EmbeddedMessageParser {

    /// Recursion cap for nested multipart containers — real mail rarely nests
    /// past 3; a malicious .eml must not stack-dive us.
    private static let maxMultipartDepth = 5

    static func parse(_ data: Data, partID: Int) -> ParsedMessage.EmbeddedMessage? {
        guard let text = decodedText(data) else { return nil }
        guard let (headers, body) = splitHeaderBlock(text) else { return nil }
        // A real message says who/what it is — a blob with no message headers
        // degrades to the chip rather than rendering garbage as a card.
        guard headers["from"] != nil || headers["subject"] != nil || headers["date"] != nil else {
            return nil
        }
        var attachmentNames: [String] = []
        let content = extractBody(headers: headers, body: body,
                                  attachmentNames: &attachmentNames, depth: 0)
        return ParsedMessage.EmbeddedMessage(
            partID: partID,
            from: decodeEncodedWords(headers["from"] ?? ""),
            date: headers["date"] ?? "",
            subject: decodeEncodedWords(headers["subject"] ?? ""),
            body: content?.text ?? "",
            isHTML: content?.isHTML ?? false,
            attachmentNames: attachmentNames)
    }

    // MARK: - Header block

    /// Split raw message text at the first blank line; unfold and lowercase-key
    /// the headers. nil when the top of the text isn't a header block.
    static func splitHeaderBlock(_ text: String) -> (headers: [String: String], body: String)? {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        let headerText: String
        let body: String
        if let split = normalized.range(of: "\n\n") {
            headerText = String(normalized[..<split.lowerBound])
            body = String(normalized[split.upperBound...])
        } else {
            headerText = normalized
            body = ""
        }
        var headers: [String: String] = [:]
        var currentName: String?
        for line in headerText.components(separatedBy: "\n") {
            if line.hasPrefix(" ") || line.hasPrefix("\t") {
                // folded continuation
                guard let name = currentName else { return nil }
                headers[name, default: ""] += " " + line.trimmingCharacters(in: .whitespaces)
                continue
            }
            guard let colon = line.firstIndex(of: ":") else { return nil }
            let name = String(line[..<colon]).trimmingCharacters(in: .whitespaces).lowercased()
            guard !name.isEmpty, name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) else {
                return nil
            }
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            if headers[name] == nil { headers[name] = value }   // keep the first occurrence
            currentName = name
        }
        guard !headers.isEmpty else { return nil }
        return (headers, body)
    }

    // MARK: - Body extraction

    private struct BodyContent {
        let text: String
        let isHTML: Bool
    }

    private static func extractBody(headers: [String: String], body: String,
                                    attachmentNames: inout [String], depth: Int) -> BodyContent? {
        guard depth < maxMultipartDepth else { return nil }
        let contentType = headers["content-type"] ?? "text/plain"
        let mime = mimeType(of: contentType)
        if mime.hasPrefix("multipart/") {
            guard let boundary = parameter("boundary", in: contentType) else { return nil }
            var html: BodyContent?
            var plain: BodyContent?
            for chunk in multipartChunks(body, boundary: boundary) {
                guard let (subHeaders, subBody) = splitSubpart(chunk) else { continue }
                let subType = mimeType(of: subHeaders["content-type"] ?? "text/plain")
                if let name = attachmentName(headers: subHeaders), subType != "message/rfc822" {
                    attachmentNames.append(name)
                    continue
                }
                if subType == "message/rfc822" {
                    attachmentNames.append(attachmentName(headers: subHeaders) ?? "message.eml")
                    continue
                }
                guard let sub = extractBody(headers: subHeaders, body: subBody,
                                            attachmentNames: &attachmentNames, depth: depth + 1)
                else { continue }
                if sub.isHTML { html = html ?? sub } else { plain = plain ?? sub }
            }
            return html ?? plain
        }
        guard mime.hasPrefix("text/") || mime.isEmpty else {
            // A non-text single-part body (an image-only .eml, say) — list it
            // as an attachment name so the card isn't silently empty.
            if let name = attachmentName(headers: headers) { attachmentNames.append(name) }
            return nil
        }
        let decoded = decodeTransferEncoding(body, encoding: headers["content-transfer-encoding"] ?? "",
                                             charset: parameter("charset", in: contentType))
        return BodyContent(text: decoded, isHTML: mime == "text/html")
    }

    /// The bare `type/subtype` of a Content-Type value.
    static func mimeType(of contentType: String) -> String {
        contentType.split(separator: ";", maxSplits: 1)[0]
            .trimmingCharacters(in: .whitespaces).lowercased()
    }

    /// A `name=value` parameter of a header value, quotes stripped.
    static func parameter(_ name: String, in headerValue: String) -> String? {
        for piece in headerValue.split(separator: ";").dropFirst() {
            let kv = piece.split(separator: "=", maxSplits: 1)
            guard kv.count == 2,
                  kv[0].trimmingCharacters(in: .whitespaces).lowercased() == name else { continue }
            let raw = kv[1].trimmingCharacters(in: .whitespaces)
            return raw.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        }
        return nil
    }

    /// A part's attached-file name, from Content-Disposition `filename` or
    /// Content-Type `name`. nil = not an attachment-shaped part.
    private static func attachmentName(headers: [String: String]) -> String? {
        if let disp = headers["content-disposition"] {
            if let filename = parameter("filename", in: disp) { return filename }
            if mimeType(of: disp) == "attachment" {
                return parameter("name", in: headers["content-type"] ?? "") ?? "attachment"
            }
        }
        if let name = parameter("name", in: headers["content-type"] ?? ""),
           headers["content-disposition"].map({ mimeType(of: $0) != "inline" }) ?? true {
            return name
        }
        return nil
    }

    /// Split a multipart body into its chunks (between `--boundary` markers).
    private static func multipartChunks(_ body: String, boundary: String) -> [String] {
        let marker = "--" + boundary
        var chunks: [String] = []
        // Everything before the first marker is a preamble; after `--boundary--`
        // is the epilogue — both dropped.
        let pieces = body.components(separatedBy: marker)
        for piece in pieces.dropFirst() {
            if piece.hasPrefix("--") { break }   // terminal marker
            // Each chunk starts right after the marker line's newline.
            if let nl = piece.firstIndex(of: "\n") {
                chunks.append(String(piece[piece.index(after: nl)...]))
            }
        }
        return chunks
    }

    /// A multipart chunk = its own mini header block + body. A chunk may have
    /// no headers at all (defaults to text/plain us-ascii).
    private static func splitSubpart(_ chunk: String) -> (headers: [String: String], body: String)? {
        if let parsed = splitHeaderBlock(chunk) { return parsed }
        return ([:], chunk)   // header-less part: defaults apply
    }

    // MARK: - Decoding

    /// Bytes → text: UTF-8 first, Latin-1 as the never-fails fallback.
    private static func decodedText(_ data: Data) -> String? {
        String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
    }

    /// Content-Transfer-Encoding: base64 and quoted-printable; anything else
    /// passes through (7bit/8bit/binary are already text).
    static func decodeTransferEncoding(_ body: String, encoding: String, charset: String?) -> String {
        switch encoding.trimmingCharacters(in: .whitespaces).lowercased() {
        case "base64":
            let stripped = body.filter { !$0.isWhitespace }
            guard let data = Data(base64Encoded: stripped) else { return body }
            return decodedBody(data, charset: charset) ?? body
        case "quoted-printable":
            return decodeQuotedPrintable(body, charset: charset)
        default:
            return body
        }
    }

    private static func decodedBody(_ data: Data, charset: String?) -> String? {
        let enc = stringEncoding(for: charset)
        return String(data: data, encoding: enc)
            ?? String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .isoLatin1)
    }

    private static func stringEncoding(for charset: String?) -> String.Encoding {
        switch (charset ?? "utf-8").lowercased() {
        case "us-ascii", "ascii": return .ascii
        case "iso-8859-1", "latin1": return .isoLatin1
        case "windows-1252", "cp1252": return .windowsCP1252
        case "utf-16": return .utf16
        default: return .utf8
        }
    }

    /// Quoted-printable decode: soft line breaks (`=\n`) removed, `=XX` byte
    /// escapes decoded (accumulated so multi-byte UTF-8 sequences survive).
    static func decodeQuotedPrintable(_ text: String, charset: String? = nil) -> String {
        let unfolded = text
            .replacingOccurrences(of: "=\r\n", with: "")
            .replacingOccurrences(of: "=\n", with: "")
        var bytes: [UInt8] = []
        var i = unfolded.startIndex
        while i < unfolded.endIndex {
            let ch = unfolded[i]
            if ch == "=", let hiIdx = unfolded.index(i, offsetBy: 1, limitedBy: unfolded.endIndex),
               let loIdx = unfolded.index(i, offsetBy: 2, limitedBy: unfolded.endIndex),
               loIdx < unfolded.endIndex,
               let byte = UInt8(String(unfolded[hiIdx...loIdx]), radix: 16) {
                bytes.append(byte)
                i = unfolded.index(after: loIdx)
            } else {
                bytes.append(contentsOf: Array(String(ch).utf8))
                i = unfolded.index(after: i)
            }
        }
        let data = Data(bytes)
        return decodedBody(data, charset: charset) ?? unfolded
    }

    /// RFC 2047 encoded-words in From/Subject: `=?charset?B|Q?…?=`. Undecodable
    /// words pass through as typed.
    static func decodeEncodedWords(_ text: String) -> String {
        guard text.contains("=?") else { return text }
        guard let re = try? NSRegularExpression(
            pattern: #"=\?([^?]+)\?([bBqQ])\?([^?]*)\?="#) else { return text }
        let ns = text as NSString
        var out = ""
        var cursor = 0
        for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            if m.range.location > cursor {
                out += ns.substring(with: NSRange(location: cursor,
                                                  length: m.range.location - cursor))
            }
            let charset = ns.substring(with: m.range(at: 1))
            let mode = ns.substring(with: m.range(at: 2)).lowercased()
            let payload = ns.substring(with: m.range(at: 3))
            let decoded: String?
            if mode == "b" {
                decoded = Data(base64Encoded: payload).flatMap { decodedBody($0, charset: charset) }
            } else {
                // Q-encoding: like quoted-printable, plus `_` = space.
                decoded = decodeQuotedPrintable(payload.replacingOccurrences(of: "_", with: " "),
                                                charset: charset)
            }
            out += decoded ?? ns.substring(with: m.range)
            cursor = m.range.location + m.range.length
        }
        if cursor < ns.length { out += ns.substring(from: cursor) }
        return out
    }
}
