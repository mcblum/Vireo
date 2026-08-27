import Foundation

/// A named recipient group ("Book Club") the composer can address as one chip.
/// Members are plain addresses; the list expands to individual recipients at
/// SEND time (never at insert), so editing a roster updates every draft — and
/// every not-yet-fired scheduled send — that carries the chip.
struct MailingList: Identifiable, Codable, Hashable {
    let id: UUID
    var name: String
    var members: [EmailAddress]
    /// Extra autocomplete hooks ("hockey, team" on a list named "LDN
    /// 2026-2027 B3") — the template trigger-alias idea, for the "I know what
    /// it IS, not what I CALLED it" recall problem. Never displayed as the
    /// name; matched beside it.
    var keywords: [String] = []
    /// One-level folder for the Settings pane's list (nil = top level).
    /// Purely organizational — autocomplete searches across all folders.
    /// DERIVED existence: a folder exists while some list is in it (no
    /// separate registry, unlike templateFolders).
    var folder: String? = nil

    var ref: MailingListRef { MailingListRef(id: id, name: name) }

    /// "hockey, team, lightning" ⇄ ["hockey", "team", "lightning"].
    static func parseKeywords(_ text: String) -> [String] {
        text.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }
    var keywordsText: String { keywords.joined(separator: ", ") }
}

/// What a draft carries for a list chip: identity + the display name at the
/// time it was added. Membership is deliberately NOT here — it resolves
/// against the store when the message is assembled.
struct MailingListRef: Identifiable, Codable, Hashable {
    let id: UUID
    var name: String
}

/// Send-time expansion of list chips into recipients. Pure — the store hands
/// in a resolver, tests hand in dictionaries.
enum MailingListExpansion {
    /// The field's explicit addresses first, then each list's members in list
    /// order, deduplicated case-insensitively on address (the token field
    /// keys its pills by address, and SwiftUI misbehaves on duplicates —
    /// beyond just not emailing anyone twice from one field).
    static func expand(_ base: [EmailAddress], refs: [MailingListRef],
                       resolve: (UUID) -> [EmailAddress]?) -> [EmailAddress] {
        var seen = Set(base.map { $0.address.lowercased() })
        var out = base
        for ref in refs {
            for member in resolve(ref.id) ?? [] where seen.insert(member.address.lowercased()).inserted {
                out.append(member)
            }
        }
        return out
    }

    /// Refs whose list no longer exists — a send carrying one must stop
    /// (composer error / scheduled park), never silently address nobody.
    static func unresolved(_ refs: [MailingListRef],
                           resolve: (UUID) -> [EmailAddress]?) -> [MailingListRef] {
        refs.filter { resolve($0.id) == nil }
    }
}
