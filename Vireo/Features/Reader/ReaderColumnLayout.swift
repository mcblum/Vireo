import Foundation

/// Pure width → layout decisions for the READER column's action toolbar —
/// `ListColumnLayout`'s pattern: thresholds measured on the COLUMN width
/// (the toolbar lays out at the pane's true width), never the window, so the
/// folding is deterministic and testable.
///
/// Three stages, each folding EARLIER than its natural minimum so nothing in
/// the toolbar ever wraps onto two lines or truncates a label (the labeled
/// buttons are `.fixedSize()` — a wrong threshold here means content shoved
/// past the pane edge, which is exactly the field screenshot this fixes):
///
/// - **Full** (≥ `compactWidth`): labeled Reply / Reply All / Forward, the
///   labeled Load Images pill, the expanded triage cluster. Natural width
///   ≈ 710pt: reply labels ~215 + spacer 8 + open-in-window 24 + 7-icon
///   triage cluster 180 + Load Images pill ~130 + inspector 28 + 7 gaps
///   × 14 + gutters 32.
/// - **Compact** (< `compactWidth`): the reply buttons and Load Images drop
///   their labels → icon-only with `.help` tooltips. The reply group keeps
///   its deliberately distinct borderless treatment (STYLEGUIDE's documented
///   exception) — same buttons, just icon-only, still visually apart from
///   the TriageButton cluster. Natural width ≈ 500pt.
/// - **Overflow** (< `overflowWidth`): the middle icon block folds into one
///   named "…" menu (`ReaderView.overflowTriageMenu`) so the toolbar fits
///   the pane down past the reader's 380pt room floor. Unchanged stage.
enum ReaderColumnLayout {
    /// Reader-column width below which the labeled reply buttons and the
    /// Load Images pill go icon-only. Sized above the full layout's ~710pt
    /// natural width so the labels always fold BEFORE they'd wrap or clip
    /// (the previous 640 left a 640–710 band where Reply / Reply All /
    /// Forward wrapped onto a second line — field screenshot 2026-07-19).
    static let compactWidth: CGFloat = 740

    /// Reader-column width below which the triage cluster overflows into the
    /// "…" menu. The icon-only compact stage needs only ~500pt, so the
    /// compact layout still fits everywhere down to this hand-off — no dead
    /// zone between the stages (asserted in ReaderColumnLayoutTests).
    static let overflowWidth: CGFloat = 560

    /// True when the toolbar should render its icon-only stage. Unmeasured
    /// (≤ 0) widths report the full layout so the first render never flashes
    /// compact (ListColumnLayout's convention; the reader seeds its measured
    /// width with `.infinity`, same outcome).
    static func isCompact(width: CGFloat) -> Bool {
        width > 0 && width < compactWidth
    }

    /// True when the triage cluster should fold into the "…" overflow menu.
    static func isOverflow(width: CGFloat) -> Bool {
        width > 0 && width < overflowWidth
    }
}
