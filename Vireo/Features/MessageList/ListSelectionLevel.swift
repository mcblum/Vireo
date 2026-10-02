import CoreGraphics

/// The message list's two selection levels (owner review 2026-10-02: the
/// selected thread's strong fill and the active sub-message's highlight
/// competed for the eye).
///
/// - `.conversation` — the selected thread as a whole: its parent row while
///   one of its child rows is the active message, plus every expanded child
///   and the "Show all" row under it. A subtle accent tint
///   (`Theme.selectionContextFillAlpha`), no edge bar.
/// - `.active` — the ONE row the reader is showing: the focused child, or the
///   parent row itself when no child is active (including any collapsed
///   thread). The existing selected-row treatment: accent wash
///   (`Theme.selectionFillAlpha` / `…Focused`) + the accent edge bar.
///
/// Drawn by `BrandSelectionRowView` (AppKit), never by the hosted SwiftUI row,
/// so the two levels can't drift apart. Pure; pinned by ListSelectionLevelTests.
enum ListSelectionLevel: Equatable {
    case none, conversation, active

    /// A thread (parent) row. `activeChildShown` — one of ITS child rows is
    /// on screen and focused, so that child carries the active treatment.
    static func threadRow(isSelected: Bool, activeChildShown: Bool) -> ListSelectionLevel {
        guard isSelected else { return .none }
        return activeChildShown ? .conversation : .active
    }

    /// An expanded thread's child row.
    static func childRow(isFocused: Bool, threadSelected: Bool) -> ListSelectionLevel {
        if isFocused { return .active }
        return threadSelected ? .conversation : .none
    }

    /// The "Show all N messages" row closes the selected thread's block.
    static func showAllRow(threadSelected: Bool) -> ListSelectionLevel {
        threadSelected ? .conversation : .none
    }

    /// Accent fill alpha. `emphasized` = the table is key/first responder.
    func fillAlpha(emphasized: Bool) -> CGFloat {
        switch self {
        case .none:         return 0
        case .conversation: return Theme.selectionContextFillAlpha
        case .active:       return emphasized ? Theme.selectionFillAlphaFocused : Theme.selectionFillAlpha
        }
    }

    /// Only the active row carries the solid accent bar on the leading edge;
    /// `.conversation` never does.
    var drawsEdgeBar: Bool { self == .active }
}
