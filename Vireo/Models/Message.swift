import Foundation

/// A message as surfaced by notmuch. The body is loaded lazily — the list only
/// needs the envelope. Keep this a plain value type (immutable).
struct Message: Identifiable, Hashable {
    let id: String                   // notmuch message id
    let threadID: String
    let from: EmailAddress
    let to: [EmailAddress]
    let subject: String
    let date: Date
    let snippet: String
    let isUnread: Bool
    let tags: [String]               // notmuch tags (inbox, unread, flagged…)
}

struct EmailAddress: Hashable, Codable {
    let name: String?                // "Jane Doe"
    let address: String              // jane@example.com

    var display: String { name ?? address }
}

extension EmailAddress {
    /// Parse one RFC5322 address: `Name <email>` or bare `email`.
    static func parse(_ raw: String) -> EmailAddress {
        let t = raw.trimmingCharacters(in: .whitespaces)
        if let lt = t.lastIndex(of: "<"), let gt = t.lastIndex(of: ">"), lt < gt {
            let address = String(t[t.index(after: lt)..<gt]).trimmingCharacters(in: .whitespaces)
            let name = String(t[..<lt])
                .trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            return EmailAddress(name: name.isEmpty ? nil : name, address: address)
        }
        return EmailAddress(name: nil, address: t)
    }

    /// Parse a header value that may contain a comma-separated list.
    /// (Naive split — does not handle commas inside quoted display names; good
    /// enough until we add a real header parser.)
    static func parseList(_ raw: String?) -> [EmailAddress] {
        guard let raw, !raw.isEmpty else { return [] }
        return raw.split(separator: ",").map { parse(String($0)) }
    }

    /// True when the string is shaped like a deliverable address — exactly one
    /// "@" with something on both sides. The single bar Send applies to
    /// recipients and Settings applies to send-as identities.
    static func isValidShape(_ address: String) -> Bool {
        let parts = address.split(separator: "@")
        return parts.count == 2 && !parts[0].isEmpty && !parts[1].isEmpty
    }
}
