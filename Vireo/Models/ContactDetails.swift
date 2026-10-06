import Foundation

/// Everything the contact card shows for one person: the always-available
/// harvested baseline (name, address) merged with optional macOS Contacts
/// enrichment (photo, phone, org, alternate emails). How much mail you share
/// is NOT here — that's `ContactCorrespondence`, counted on its own so the
/// card never waits on the index.
struct ContactDetails: Identifiable {
    let address: String                 // the address the card was opened for
    var id: String { address }

    var displayName: String
    var organization: String?
    var phones: [(label: String, number: String)]
    var emails: [String]                // de-duped, primary address first
    var imageData: Data?

    // macOS Contacts linkage.
    var systemIdentifier: String?
    var inSystemContacts: Bool { systemIdentifier != nil }

    /// Up-to-two-letter initials for the fallback avatar.
    var initials: String {
        let source = displayName.isEmpty ? address : displayName
        let parts = source.split(whereSeparator: { $0 == " " || $0 == "." || $0 == "@" })
        let letters = parts.prefix(2).compactMap { $0.first }
        let s = String(letters).uppercased()
        return s.isEmpty ? "?" : s
    }
}

/// The card's "N messages · last 3d ago" line, counted from the index when the
/// card opens. It used to read the harvested `Contact.seenCount` — a RANK
/// (1 = merely seen, 100 + times you wrote to them = correspondent), not a
/// count — and `lastSeen`, the harvest time: so someone who'd sent 35 messages
/// read "1 message", and someone you'd written to 18 times read "118".
struct ContactCorrespondence: Equatable {
    /// Messages from or to the address (To/Cc/Bcc), trash and spam excluded.
    let count: Int
    /// Date of the newest of those messages.
    let lastMessage: Date?

    /// The line itself; nil when there's nothing to say (an address-book
    /// person you've never exchanged mail with).
    func summary(relativeTo now: Date = Date()) -> String? {
        guard count > 0 else { return nil }
        let n = count == 1 ? "1 message" : "\(count) messages"
        guard let lastMessage else { return n }
        let f = RelativeDateTimeFormatter(); f.unitsStyle = .abbreviated
        return "\(n) · last \(f.localizedString(for: lastMessage, relativeTo: now))"
    }
}
