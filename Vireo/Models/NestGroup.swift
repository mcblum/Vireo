import Foundation

/// A visual GROUP of Nests in the sidebar ("Work things") — purely
/// presentational, the MailGroup idiom: it stores only a name and optional
/// icon/color styling. Its sidebar position lives in
/// `MailConfig.nestSidebarOrder`, the unified top-level sequence where groups
/// interleave among loose nests. Membership lives on the nests themselves
/// (`SavedSearch.group`, name-keyed — the Template.folder shape),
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

    /// The wire form of `route` (`SidebarRoute.nestGroup`) — prefixed so it
    /// can't collide with a nest's, an account group's, or a smart-mailbox id.
    var id: String { route.rawString }
}
