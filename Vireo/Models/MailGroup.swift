import Foundation

/// A named view across several accounts at once (Postbox-style "account group").
/// Purely presentational — it's a saved OR-query over its members' maildirs.
struct MailGroup: Identifiable, Codable, Hashable {
    var name: String
    var accounts: [String]   // member account addresses (Account.id)
    /// Sidebar icon override (SF Symbol name + NestStyle palette key). nil =
    /// the stock group icon in the default grey.
    var icon: String?
    var color: String?

    /// Prefixed so a group's sidebar selection can't collide with an account
    /// address or a smart-mailbox id.
    var id: String { "group:\(name)" }
}
