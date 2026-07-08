import Foundation

/// A saved search — a named query pinned to the sidebar as a smart mailbox
/// ("Save as Smart Mailbox" in the search bar). Stores BOTH forms:
/// - the structured definition (chips + text + group operators), so selecting the
///   mailbox loads the query back into the search bar, visible and editable —
///   Datadog's "current view" model, with Save / Save As… once you've diverged;
/// - the compiled notmuch string, used by paths that never touch the bar (unread
///   badges, Mark All as Read) and as the dirty-check baseline.
struct SavedSearch: Identifiable, Codable, Hashable {
    var name: String
    var query: String                     // compiled notmuch snapshot
    var chips: [SearchChip] = []          // structured definition ([] = legacy entry)
    var text: String = ""                 // free-text part of the definition
    var groupOps: [String: String] = [:]  // per-field and/or choices
    var icon: String? = nil               // SF Symbol override (nil = the default bird)
    var color: String? = nil              // NestStyle palette key (nil = default grey)
    var inboxOnly: Bool = false           // narrow this nest to the inbox (list + badge)
    var notify: Bool = false              // system notification when new mail matches

    /// Sidebar id — name-keyed, same convention as "group:<name>".
    var id: String { "saved:\(name)" }

    init(name: String, query: String, chips: [SearchChip] = [],
         text: String = "", groupOps: [String: String] = [:],
         icon: String? = nil, color: String? = nil, inboxOnly: Bool = false,
         notify: Bool = false) {
        self.name = name
        self.query = query
        self.chips = chips
        self.text = text
        self.groupOps = groupOps
        self.icon = icon
        self.color = color
        self.inboxOnly = inboxOnly
        self.notify = notify
    }

    // Decode tolerantly: entries saved before the structured form existed have
    // only name+query. They still work (the raw query loads into the field as
    // editable text); re-saving upgrades them.
    enum CodingKeys: String, CodingKey { case name, query, chips, text, groupOps, icon, color, inboxOnly, notify }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        query = try c.decode(String.self, forKey: .query)
        chips = try c.decodeIfPresent([SearchChip].self, forKey: .chips) ?? []
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        groupOps = try c.decodeIfPresent([String: String].self, forKey: .groupOps) ?? [:]
        icon = try c.decodeIfPresent(String.self, forKey: .icon)
        color = try c.decodeIfPresent(String.self, forKey: .color)
        inboxOnly = try c.decodeIfPresent(Bool.self, forKey: .inboxOnly) ?? false
        notify = try c.decodeIfPresent(Bool.self, forKey: .notify) ?? false
    }
}
