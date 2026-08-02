import Foundation

/// A visual GROUP of Nests in the sidebar ("Work things") — purely
/// presentational, the MailGroup idiom: it stores only a name, optional
/// icon/color styling, and its slot in the strip (the `MailConfig.nestGroups`
/// array order IS the display order). Membership lives on the nests
/// themselves (`SavedSearch.group`, name-keyed — the Template.folder shape),
/// so a group never owns a nest's query, identity, badge, or settings.
/// An entry with no members still renders (first-class empty groups, the
/// createTemplateFolder precedent). One level deep — no nesting.
struct NestGroup: Identifiable, Codable, Hashable {
    var name: String
    /// Sidebar icon override (SF Symbol name + NestStyle palette key). nil =
    /// the stock group icon in the default grey — same semantics as MailGroup.
    var icon: String?
    var color: String?

    init(name: String, icon: String? = nil, color: String? = nil) {
        self.name = name
        self.icon = icon
        self.color = color
    }

    /// Prefixed so a group's sidebar selection can't collide with a nest's
    /// "saved:" id, an account group's "group:" id, or a smart-mailbox id.
    var id: String { "nestgroup:\(name)" }
}
