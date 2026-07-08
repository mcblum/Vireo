import AppKit

/// The user's light/dark preference (Settings ▸ Appearance). `system` follows
/// macOS (the default and the pre-0.0.26 behavior); light/dark pin the whole
/// app via `NSApp.appearance`, which flows through SwiftUI's `colorScheme` into
/// everything that already adapts (Reader dark mode, theme tokens, web views).
///
/// Persisted as `@AppStorage(AppearanceMode.storageKey)` — same pattern as
/// TextSize: settings flips are not hot-frequency state and must never route
/// through an AppState `@Published`.
enum AppearanceMode: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    static let storageKey = "appearanceMode"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .system: return "System"
        case .light:  return "Light"
        case .dark:   return "Dark"
        }
    }

    /// The NSAppearance to pin, or nil to follow the system.
    var nsAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light:  return NSAppearance(named: .aqua)
        case .dark:   return NSAppearance(named: .darkAqua)
        }
    }

    /// Resolve a stored raw value, tolerating unknown/legacy strings.
    static func from(_ raw: String) -> AppearanceMode { AppearanceMode(rawValue: raw) ?? .system }

    /// Apply the persisted preference to the app — called at launch and
    /// whenever the Settings picker changes.
    static func applyCurrent() {
        let raw = UserDefaults.standard.string(forKey: storageKey) ?? AppearanceMode.system.rawValue
        NSApp.appearance = from(raw).nsAppearance
    }
}
