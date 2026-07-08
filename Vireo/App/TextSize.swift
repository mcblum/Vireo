import Foundation

/// The user's reading-typography preference (Settings ▸ Advanced ▸ Text size).
/// Scales the message-list row type and the reader's HTML body — the compose
/// editor and sidebar are deliberately untouched.
///
/// Persisted as an `@AppStorage(TextSize.storageKey)` raw string so changes
/// re-render the views that read it naturally — NEVER routed through an
/// AppState `@Published` (settings flips are not hot-frequency state, and the
/// store must not invalidate the world for a typography change).
enum TextSize: String, CaseIterable, Identifiable {
    case small
    case standard = "default"
    case large

    /// UserDefaults key. Views read it via `@AppStorage(TextSize.storageKey)`.
    static let storageKey = "textSize"

    var id: String { rawValue }

    /// Picker label.
    var label: String {
        switch self {
        case .small:    return "Small"
        case .standard: return "Default"
        case .large:    return "Large"
        }
    }

    /// The scale applied to every affected size.
    var factor: CGFloat {
        switch self {
        case .small:    return 0.85
        case .standard: return 1.0
        case .large:    return 1.15
        }
    }

    /// A point size scaled by this setting, rounded to a whole point so text
    /// stays crisp (14 → 12 / 14 / 16).
    func scaled(_ base: CGFloat) -> CGFloat { (base * factor).rounded() }

    /// The reader body's CSS font-size (reader.css `--body-size`; base 15px
    /// → 13 / 15 / 17). Reader mode only — Original mode keeps sender markup.
    var readerBodyPx: Int { Int((15.0 * factor).rounded()) }

    /// Resolve a stored raw value, tolerating unknown/legacy strings.
    static func from(_ raw: String) -> TextSize { TextSize(rawValue: raw) ?? .standard }
}
