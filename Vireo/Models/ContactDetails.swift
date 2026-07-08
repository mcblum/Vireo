import Foundation

/// Everything the contact card shows for one person: the always-available
/// harvested baseline (name, address, how often you've corresponded) merged with
/// optional macOS Contacts enrichment (photo, phone, org, alternate emails).
struct ContactDetails: Identifiable {
    let address: String                 // the address the card was opened for
    var id: String { address }

    var displayName: String
    var organization: String?
    var phones: [(label: String, number: String)]
    var emails: [String]                // de-duped, primary address first
    var imageData: Data?

    // Harvested correspondence stats (nil if we've never indexed them).
    var messageCount: Int?
    var lastSeen: Date?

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
