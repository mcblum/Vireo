import Foundation

/// Where the reading pane sits relative to the message list (Settings ▸
/// Appearance ▸ Reading pane): beside it (the classic three-column layout) or
/// below it (list on top, reader underneath, full window width).
///
/// Persisted as an `@AppStorage(ReadingPaneLayout.storageKey)` raw string so
/// changes re-render the views that read it naturally — NEVER routed through
/// an AppState `@Published` (settings flips are not hot-frequency state, and
/// the store must not invalidate the world for a layout change).
enum ReadingPaneLayout: String, CaseIterable, Identifiable {
    case right
    case bottom

    /// UserDefaults key. Views read it via `@AppStorage(ReadingPaneLayout.storageKey)`.
    static let storageKey = "pmReadingPaneLayout"

    var id: String { rawValue }

    /// Picker label.
    var label: String {
        switch self {
        case .right:  return "Right"
        case .bottom: return "Bottom"
        }
    }

    /// Resolve a stored raw value, tolerating unknown/legacy strings.
    static func from(_ raw: String) -> ReadingPaneLayout { ReadingPaneLayout(rawValue: raw) ?? .right }

    /// The live setting, for AppKit-side code that can't hold an `@AppStorage`
    /// (e.g. ThreadTableView's column-width persister).
    static var current: ReadingPaneLayout {
        from(UserDefaults.standard.string(forKey: storageKey) ?? "")
    }
}
