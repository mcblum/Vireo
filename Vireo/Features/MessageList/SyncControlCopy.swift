import Foundation

/// The wording every "sync now" control shares (2026-10-02): the list header's
/// sync button and the menu bar's File ▸ Sync Now
/// (⇧⌘N — ⌘R is Reply). One source so they can never disagree. The live
/// status (spinner, "Sync failed" + Retry) stays the footer's job (`SyncFooter`).
enum SyncControlCopy {
    /// The menu-bar shortcut, as displayed (ShortcutCatalog mirrors it).
    static let shortcutDisplay = "⇧⌘N"

    /// A menu item's title.
    static func menuTitle(_ status: SyncEngine.Status) -> String {
        switch status {
        case .idle:    return "Sync Now"
        case .syncing: return "Syncing…"
        case .failed:  return "Sync Now (last sync failed)"
        }
    }

    /// The header button's tooltip.
    static func buttonHelp(_ status: SyncEngine.Status) -> String {
        switch status {
        case .idle:           return "Sync mail now (\(shortcutDisplay))"
        case .syncing:        return "Syncing…"
        case .failed(let e):  return "Last sync failed: \(e) — click to retry (\(shortcutDisplay))"
        }
    }

    /// Sync controls disable themselves while a sync is running.
    static func isEnabled(_ status: SyncEngine.Status) -> Bool { status != .syncing }
}
