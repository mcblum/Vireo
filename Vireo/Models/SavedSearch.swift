import Foundation

/// A saved search — a named query pinned to the sidebar as a smart mailbox
/// ("Save as Smart Mailbox" in the search bar). Stores BOTH forms:
/// - the structured definition (chips + text + group operators), so selecting the
///   mailbox loads the query back into the search bar, visible and editable —
///   Datadog's "current view" model, with Save / Save As… once you've diverged;
/// - the compiled notmuch string, used by paths that never touch the bar (unread
///   badges, Mark All as Read) and as the dirty-check baseline.
struct SavedSearch: Identifiable, Codable, Hashable {
    /// Stable identity (the Workflow idiom): the name is a label, freely
    /// renamable — selection and active-search state key on this instead.
    var uuid: UUID = UUID()
    var name: String
    var query: String                     // compiled notmuch snapshot
    var chips: [SearchChip] = []          // structured definition ([] = legacy entry)
    var text: String = ""                 // free-text part of the definition
    var groupOps: [String: String] = [:]  // per-field and/or choices
    var icon: String? = nil               // SF Symbol override (nil = the default bird)
    var color: String? = nil              // NestStyle palette key (nil = default grey)
    var inboxOnly: Bool = false           // narrow this nest to the inbox (list + badge)
    var notify: Bool = false              // system notification when new mail matches
    /// Sidebar group membership (NestGroup name; the Template.folder shape).
    /// nil = top level. Purely presentational — the query, identity, badge,
    /// and settings are untouched by grouping.
    var group: String? = nil

    /// Transient decode note (never encoded): this entry came from a pre-uuid
    /// config and was minted an identity — loadConfig persists it promptly so
    /// the minted uuid survives the session.
    var uuidWasMinted: Bool = false

    /// Sidebar id — uuid-keyed, "saved:" prefix kept so the sidebarSelection
    /// namespace stays structurally unchanged (same convention as "group:<name>").
    var id: String { "saved:\(uuid.uuidString)" }

    init(uuid: UUID = UUID(), name: String, query: String, chips: [SearchChip] = [],
         text: String = "", groupOps: [String: String] = [:],
         icon: String? = nil, color: String? = nil, inboxOnly: Bool = false,
         notify: Bool = false, group: String? = nil) {
        self.uuid = uuid
        self.name = name
        self.query = query
        self.chips = chips
        self.text = text
        self.groupOps = groupOps
        self.icon = icon
        self.color = color
        self.inboxOnly = inboxOnly
        self.notify = notify
        self.group = group
    }

    // Decode tolerantly: entries saved before the structured form existed have
    // only name+query. They still work (the raw query loads into the field as
    // editable text); re-saving upgrades them. Entries saved before `uuid`
    // existed mint one on first decode (and flag it for a prompt persist).
    enum CodingKeys: String, CodingKey { case uuid, name, query, chips, text, groupOps, icon, color, inboxOnly, notify, group }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let storedUUID = try c.decodeIfPresent(UUID.self, forKey: .uuid)
        uuid = storedUUID ?? UUID()
        uuidWasMinted = storedUUID == nil
        name = try c.decode(String.self, forKey: .name)
        query = try c.decode(String.self, forKey: .query)
        chips = try c.decodeIfPresent([SearchChip].self, forKey: .chips) ?? []
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        groupOps = try c.decodeIfPresent([String: String].self, forKey: .groupOps) ?? [:]
        icon = try c.decodeIfPresent(String.self, forKey: .icon)
        color = try c.decodeIfPresent(String.self, forKey: .color)
        inboxOnly = try c.decodeIfPresent(Bool.self, forKey: .inboxOnly) ?? false
        notify = try c.decodeIfPresent(Bool.self, forKey: .notify) ?? false
        group = try c.decodeIfPresent(String.self, forKey: .group)
    }

    // Encode the uuid unconditionally — a minted identity must round-trip, or
    // the sidebar id (and any persisted selection) changes every launch.
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(uuid, forKey: .uuid)
        try c.encode(name, forKey: .name)
        try c.encode(query, forKey: .query)
        try c.encode(chips, forKey: .chips)
        try c.encode(text, forKey: .text)
        try c.encode(groupOps, forKey: .groupOps)
        try c.encodeIfPresent(icon, forKey: .icon)
        try c.encodeIfPresent(color, forKey: .color)
        try c.encode(inboxOnly, forKey: .inboxOnly)
        try c.encode(notify, forKey: .notify)
        try c.encodeIfPresent(group, forKey: .group)
    }

    // Identity + content equality, EXCLUDING the transient decode note — a
    // legacy entry re-decoded after its migration save must still compare
    // equal to its persisted self.
    static func == (lhs: SavedSearch, rhs: SavedSearch) -> Bool {
        lhs.uuid == rhs.uuid && lhs.name == rhs.name && lhs.query == rhs.query
            && lhs.chips == rhs.chips && lhs.text == rhs.text
            && lhs.groupOps == rhs.groupOps && lhs.icon == rhs.icon
            && lhs.color == rhs.color && lhs.inboxOnly == rhs.inboxOnly
            && lhs.notify == rhs.notify && lhs.group == rhs.group
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(uuid)
    }
}
