import Foundation

/// A contact harvested from mail headers (`notmuch address`) and ranked by how
/// often / how recently you've corresponded. Powers the To: autocomplete.
struct Contact: Identifiable, Hashable, Codable {
    var id: String { address }       // normalized lowercase email
    let address: String
    var name: String?
    var seenCount: Int
    var lastSeen: Date

    /// Rank score for autocomplete ordering (frequency, tie-broken by recency).
    var rank: Double {
        Double(seenCount) + lastSeen.timeIntervalSince1970 / 1_000_000_000
    }
}
