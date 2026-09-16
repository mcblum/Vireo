import Foundation

/// Which slice of the reader toolbar's action surface renders where, given
/// the open message's state and the reader column's measured width (0.0.76
/// decluttering pass — STYLEGUIDE ▸ Button taxonomy: a design review of
/// 0.0.75 found the icon cluster "much harder to scan" than Reply/Reply All/
/// Forward). PURE: `ReaderView.toolbar(_:)` just follows this decision;
/// `ReaderToolbarPartitionTests` pins the truth table so "which actions are
/// visible vs. folded into the labeled More menu" can't drift silently as
/// the `ReaderColumnLayout` width thresholds change.
enum ReaderToolbarPartition: Equatable {
    /// An unsent draft's own two named buttons (Edit Draft / Discard Draft)
    /// are its whole action surface — no file cluster, no More menu.
    case draftOnly
    /// Fallen (vault-only) mail's minimal Restore / Restore to Original
    /// Folder / Delete Forever verbs — MessageActions.showsTriage already
    /// collapses everything else, so this surface is untouched by the
    /// decluttering pass: shown as icons, or folded into its OWN small
    /// overflow menu when the column is too narrow for them.
    case fallen(overflowed: Bool)
    /// Everything else: the top-frequency file cluster (flag, read/unread,
    /// archive, trash, spam — `ShortcutCatalog` ▸ Triage's single-key,
    /// no-modifier verbs) shows as its own icons UNLESS the column is too
    /// narrow, in which case it folds into the SAME labeled More menu that
    /// already carries the occasional actions (open in window, translate,
    /// snooze, move, labels, save as, view source, print, unsubscribe,
    /// report) — one overflow destination, never a second "…".
    case standard(fileClusterVisible: Bool)

    static func decide(isDraft: Bool, isFallen: Bool, columnWidth: CGFloat) -> ReaderToolbarPartition {
        if isDraft { return .draftOnly }
        let overflowed = ReaderColumnLayout.isOverflow(width: columnWidth)
        if isFallen { return .fallen(overflowed: overflowed) }
        return .standard(fileClusterVisible: !overflowed)
    }

    /// Whether the labeled More menu renders at all for this partition — it
    /// never does for a draft or for Fallen mail, which each have their own
    /// small, already-complete action surface.
    var showsMoreMenu: Bool {
        if case .standard = self { return true }
        return false
    }

    /// Whether the More menu (when shown) additionally carries the file
    /// cluster's own verbs — true exactly when the file cluster ISN'T
    /// visible on its own.
    var moreMenuIncludesFileCluster: Bool {
        if case .standard(let fileClusterVisible) = self { return !fileClusterVisible }
        return false
    }
}
