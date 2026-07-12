import Foundation

/// User preference for how often Vireo auto-syncs mail in the background.
///
/// Stored as whole minutes in `UserDefaults` (written by Settings ▸ Appearance,
/// read by `AppState`'s sync timer). Every read is floored at `minMinutes` and
/// capped at `maxMinutes`, so a stray `0` — a hand-edited default, or a value
/// typed mid-edit — can never spin the sync loop tight or leave it effectively
/// off. First launch (no stored value) resolves to `defaultMinutes`.
enum SyncInterval {
    static let storageKey = "pmSyncIntervalMinutes"
    static let defaultMinutes = 5
    static let minMinutes = 1
    static let maxMinutes = 120

    /// The effective interval in whole minutes, clamped to `[minMinutes, maxMinutes]`.
    static func minutes(from defaults: UserDefaults = .standard) -> Int {
        let stored = defaults.object(forKey: storageKey) as? Int ?? defaultMinutes
        return clamp(stored)
    }

    /// The effective interval in seconds, for scheduling a `Timer`.
    static func seconds(from defaults: UserDefaults = .standard) -> TimeInterval {
        TimeInterval(minutes(from: defaults) * 60)
    }

    /// Clamp a candidate minute value into the allowed range.
    static func clamp(_ value: Int) -> Int { min(max(value, minMinutes), maxMinutes) }
}
