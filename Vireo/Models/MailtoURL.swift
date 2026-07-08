import Foundation

/// Parsed `mailto:` URL (RFC 6068, the practical subset) — what Vireo receives
/// as the system's default email client. Pure value type: recipients come from
/// the path (comma-separated, percent-decoded), everything else from the query.
/// Header names are case-insensitive; repeated to/cc/bcc accumulate.
struct MailtoURL: Equatable {
    var to: [String] = []
    var cc: [String] = []
    var bcc: [String] = []
    var subject: String = ""
    var body: String = ""

    /// nil for anything that isn't a mailto URL. An empty `mailto:` (no
    /// recipients — some apps use it for "open a blank message") parses fine.
    init?(_ url: URL) {
        guard url.scheme?.lowercased() == "mailto" else { return nil }
        // URLComponents percent-decodes the path and query items for us. The
        // "path" of a mailto is the recipient list.
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        to = Self.addressList(comps.path)
        for item in comps.queryItems ?? [] {
            let value = item.value ?? ""
            switch item.name.lowercased() {
            case "to":      to += Self.addressList(value)
            case "cc":      cc += Self.addressList(value)
            case "bcc":     bcc += Self.addressList(value)
            case "subject": subject = value
            case "body":    body = value
            default:        break   // in-reply-to etc. — ignored
            }
        }
    }

    private static func addressList(_ s: String) -> [String] {
        s.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }
}
