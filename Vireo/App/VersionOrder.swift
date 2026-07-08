import Foundation

/// Dotted numeric version ordering (e.g. "0.0.25" vs "0.0.9"), used by the
/// What's New gate so it triggers on *newer*, never on mere *different*.
///
/// A plain `!=` compare ping-ponged on one machine: dev/test builds share the
/// real `lastSeenWhatsNewVersion` (it's `@AppStorage`/UserDefaults, keyed by
/// bundle id — `VIREO_DATA_DIR` doesn't touch it), so a lower-numbered dev build
/// alternating with the installed release kept re-arming the window and replaying
/// old notes. Comparing numerically and only moving the marker *forward* fixes it.
enum VersionOrder {
    /// Split a dotted version into integer components; non-numeric fields → 0 so a
    /// stray build suffix can't crash the compare (it just sorts as 0).
    static func components(_ v: String) -> [Int] {
        v.split(separator: ".").map { Int($0) ?? 0 }
    }

    /// Ordered numeric comparison; shorter versions are zero-padded ("1.0" == "1.0.0").
    /// Returns .orderedAscending when `a` < `b`.
    static func compare(_ a: String, _ b: String) -> ComparisonResult {
        let x = components(a), y = components(b)
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0
            let r = i < y.count ? y[i] : 0
            if l != r { return l < r ? .orderedAscending : .orderedDescending }
        }
        return .orderedSame
    }

    /// True when `a` is a strictly newer version than `b`.
    static func isNewer(_ a: String, than b: String) -> Bool {
        compare(a, b) == .orderedDescending
    }
}
