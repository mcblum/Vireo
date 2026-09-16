import Foundation

/// The sizing rule for a blocked remote image's placeholder (0.0.76 reader
/// decluttering pass — STYLEGUIDE ▸ "pink's roles"). Before this, EVERY blocked
/// `<img>` — a 1×1 tracking pixel, a 16px footer icon, a full-width hero banner —
/// got the exact same full-bleed dashed box (`reader.css` `.vireo-blocked-img`,
/// 14/16px padding + 8px margin). That is what "oversized placeholder" meant in
/// the field screenshots: five social-media tracking icons in a newsletter footer
/// each drew their own 48pt-tall slab.
///
/// PURE: given only what `HTMLSanitizer` can read off the `<img>` element before
/// substitution, decide whether to draw nothing, a box matching the image's own
/// declared size, or (unknown size) a modest capped-height box — never the old
/// one-size-fits-all slab. `HTMLSanitizer.sanitize` is the one caller; it turns a
/// `.none` into removing the element outright and a `.sized`/`.capped` into the
/// matching placeholder `<div>` + inline `style`.
enum BlockedImagePlaceholder {
    /// What `HTMLSanitizer` knows about one blocked `<img>` before substitution.
    struct ImageInfo: Equatable {
        /// Declared width in CSS pixels — from the `width` attribute or an
        /// inline `width:` style — if either parses as a plain integer.
        var width: Int?
        /// Declared height, same sources.
        var height: Int?
        /// The image's `alt` text, if any. Empty string reads the same as nil
        /// (`alt=""` is how senders mark an image as decorative).
        var alt: String?
        /// The `<img>` is the ONLY content of its parent `<a>` (no other text,
        /// no sibling image) — the newsletter-footer social-icon pattern, where
        /// a placeholder box adds noise a bare link doesn't need.
        var isSoleLinkContent: Bool = false

        init(width: Int? = nil, height: Int? = nil, alt: String? = nil,
             isSoleLinkContent: Bool = false) {
            self.width = width
            self.height = height
            self.alt = alt
            self.isSoleLinkContent = isSoleLinkContent
        }
    }

    enum Decision: Equatable {
        /// No placeholder at all — a tracking pixel, or a decorative link icon
        /// with no alt text and no declared size.
        case none
        /// A muted box matching the image's own declared size exactly.
        case sized(width: CGFloat, height: CGFloat)
        /// Size unknown (or only partially known) — a modest fixed-height box,
        /// clamped into `cappedHeightRange`, never the old full-bleed slab.
        case capped(height: CGFloat)
    }

    /// Either declared dimension at or below this reads as a tracking pixel,
    /// not a real image — "≤ 2px or 1×1" per the design review.
    static let trackingPixelMaxDimension = 2

    /// The capped placeholder's height band — never smaller than a single
    /// text line, never taller than a decorative-icon-sized box.
    static let cappedHeightRange: ClosedRange<CGFloat> = 24...40
    /// The capped height used when nothing more specific is known.
    static let defaultCappedHeight: CGFloat = 28

    static func decide(_ info: ImageInfo) -> Decision {
        if isTrackingPixel(width: info.width, height: info.height) { return .none }
        if isDecorativeLinkIcon(info) { return .none }
        if let w = info.width, let h = info.height, w > 0, h > 0 {
            return .sized(width: CGFloat(w), height: CGFloat(h))
        }
        if let h = info.height, h > 0 {
            return .capped(height: clamped(CGFloat(h)))
        }
        return .capped(height: defaultCappedHeight)
    }

    private static func isTrackingPixel(width: Int?, height: Int?) -> Bool {
        if let w = width, w <= trackingPixelMaxDimension { return true }
        if let h = height, h <= trackingPixelMaxDimension { return true }
        return false
    }

    /// No declared size AND no alt AND it's the sole content of a link — showing
    /// a box here would just be chrome for chrome's sake.
    private static func isDecorativeLinkIcon(_ info: ImageInfo) -> Bool {
        guard info.width == nil, info.height == nil else { return false }
        let hasAlt = !(info.alt?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        return !hasAlt && info.isSoleLinkContent
    }

    private static func clamped(_ h: CGFloat) -> CGFloat {
        min(max(h, cappedHeightRange.lowerBound), cappedHeightRange.upperBound)
    }

    /// Best-effort integer pixel parse of a `width`/`height` HTML attribute or
    /// the matching inline CSS `style` property (`width: 123px`, `width:123 px`,
    /// bare `123`) — senders write both forms. Percentages/`auto`/anything else
    /// non-numeric reads as "not declared" rather than guessed at.
    static func declaredPixels(attr: String?, style: String?, property: String) -> Int? {
        if let attr, let n = Int(attr.trimmingCharacters(in: .whitespaces)) { return n }
        guard let style else { return nil }
        for rule in style.split(separator: ";") {
            let parts = rule.split(separator: ":", maxSplits: 1)
            guard parts.count == 2,
                  parts[0].trimmingCharacters(in: .whitespaces).lowercased() == property
            else { continue }
            let value = parts[1].trimmingCharacters(in: .whitespaces)
                .replacingOccurrences(of: "px", with: "")
                .trimmingCharacters(in: .whitespaces)
            if let n = Int(value) { return n }
        }
        return nil
    }
}
