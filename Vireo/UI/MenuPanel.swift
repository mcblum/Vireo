import SwiftUI
import AppKit

// MARK: - Model (pure)

/// One row of a `MenuPanel`. Data, not views: the panel owns the drawing, and
/// the caller resolves a picked row by `id` (so the row set is testable).
struct MenuPanelItem: Identifiable, Equatable {
    let id: String
    let title: String
    /// Every row has an icon — one leading layout for the whole panel.
    let systemImage: String
    /// On / current. Drawn as an accent ✓ in the row's fixed check column —
    /// state, never a tint (the pink wash is reserved for hover/keyboard focus).
    var isActive = false
    var accessibilityID: String? = nil

    /// Whether the check column shows a ✓. The column is there either way.
    var showsCheckmark: Bool { isActive }

    /// The row background: the message list's accent tint WITHOUT a bar
    /// (`.conversation`, `Theme.selectionContextFillAlpha`) under the hover /
    /// keyboard highlight, nothing otherwise — independent of `isActive`, so
    /// "checked" (✓) and "where the cursor is" (pink) never look alike, and
    /// no panel row ever draws the leading bar.
    static func backgroundLevel(highlighted: Bool) -> ListSelectionLevel {
        highlighted ? .conversation : .none
    }
}

/// A titled group of rows. `accessory` is an optional quiet accent text action
/// in the header's trailing corner (the View panel's "Clear") — it sits in the
/// header so showing/hiding it never shifts the rows under the pointer.
struct MenuPanelSection: Identifiable, Equatable {
    let id: String
    let title: String
    var accessory: MenuPanelItem? = nil
    var items: [MenuPanelItem]
}

/// Keyboard highlight movement — pure, pinned by MenuPanelNavigationTests.
enum MenuPanelNavigation {
    /// Every keyboard stop in visual order: each section's header accessory
    /// (when shown), then its rows.
    static func order(_ sections: [MenuPanelSection]) -> [String] {
        sections.flatMap { s in (s.accessory.map { [$0.id] } ?? []) + s.items.map(\.id) }
    }

    /// Step the highlight by `delta` (+1 = ↓, -1 = ↑), wrapping like a native
    /// menu. With nothing highlighted (or a stale id that vanished, e.g. the
    /// Clear link after it cleared), ↓ lands on the first stop and ↑ on the last.
    static func move(from current: String?, by delta: Int, in order: [String]) -> String? {
        guard !order.isEmpty else { return nil }
        guard let current, let i = order.firstIndex(of: current) else {
            return delta >= 0 ? order.first : order.last
        }
        let n = order.count
        return order[((i + delta) % n + n) % n]
    }
}

// MARK: - View

/// A small custom popover menu in Vireo's own selection language (STYLEGUIDE
/// ▸ `MenuPanel`, 2026-10-02) — for option lists a native NSMenu can't draw
/// right: every row shares ONE leading layout — a fixed check column (accent ✓
/// on active rows, empty space otherwise), then a fixed icon column, then the
/// label — so nothing shifts as rows turn on and off.
///
/// Behaviour: a row click calls `onSelect(id)` and the panel STAYS OPEN (pick
/// several filters, flip the sort). ↑/↓ move a highlight (shared with hover —
/// one highlight, like a native menu), Space/Return pick it, Esc or a click
/// outside closes (the popover is transient). The highlight is the list's
/// accent tint without a bar (`MenuPanelItem.backgroundLevel`) + hand cursor.
struct MenuPanel: View {
    let sections: [MenuPanelSection]
    var width: CGFloat = 228   // fits "Multiple-message threads" beside the check + icon columns
    let onSelect: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var highlighted: String?
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(sections.enumerated()), id: \.element.id) { index, section in
                if index > 0 {
                    Divider().padding(.vertical, 5).padding(.horizontal, MenuPanelMetrics.inset)
                }
                header(section)
                ForEach(section.items) { item in
                    MenuPanelRow(item: item, highlighted: highlighted == item.id,
                                 onHover: { hover(item.id, $0) },
                                 onTap: { pick(item.id) })
                }
            }
        }
        // Clear of the popover's rounded corners, so the first/last row's
        // highlight is never clipped by the curve.
        .padding(.vertical, 8)
        .frame(width: width)
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onKeyPress(keys: [.upArrow, .downArrow, .return, .space, .escape]) { press in
            handle(press.key)
        }
        .onAppear { DispatchQueue.main.async { focused = true } }
    }

    @ViewBuilder private func header(_ section: MenuPanelSection) -> some View {
        HStack(spacing: 6) {
            Text(section.title.uppercased())
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 6)
            if let accessory = section.accessory {
                MenuPanelHeaderAction(item: accessory, highlighted: highlighted == accessory.id,
                                      onHover: { hover(accessory.id, $0) },
                                      onTap: { pick(accessory.id) })
            }
        }
        .padding(.leading, MenuPanelMetrics.inset)
        .padding(.trailing, MenuPanelMetrics.inset - 6)
        .frame(height: MenuPanelMetrics.headerHeight)
    }

    private func hover(_ id: String, _ inside: Bool) {
        if inside { highlighted = id } else if highlighted == id { highlighted = nil }
    }

    private func pick(_ id: String) {
        highlighted = id
        onSelect(id)
    }

    private func handle(_ key: KeyEquivalent) -> KeyPress.Result {
        let order = MenuPanelNavigation.order(sections)
        switch key {
        case .downArrow: highlighted = MenuPanelNavigation.move(from: highlighted, by: 1, in: order)
        case .upArrow:   highlighted = MenuPanelNavigation.move(from: highlighted, by: -1, in: order)
        case .return, .space:
            guard let id = highlighted, order.contains(id) else { return .ignored }
            onSelect(id)
        case .escape: dismiss()
        default: return .ignored
        }
        return .handled
    }
}

enum MenuPanelMetrics {
    /// The one leading inset every row and header shares.
    static let inset: CGFloat = 12
    /// The ✓ column, first on every row (empty when the row is off).
    static let checkColumn: CGFloat = 12
    static let iconColumn: CGFloat = 16
    static let rowHeight: CGFloat = 26
    static let headerHeight: CGFloat = 22
}

/// A full-bleed row: the highlight paints edge to edge; content sits at the
/// shared inset as check column → icon column → label.
private struct MenuPanelRow: View {
    let item: MenuPanelItem
    let highlighted: Bool
    let onHover: (Bool) -> Void
    let onTap: () -> Void

    @State private var pushedCursor = false

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "checkmark")
                .font(.caption.weight(.bold))
                .foregroundStyle(Theme.accent)
                .opacity(item.showsCheckmark ? 1 : 0)   // keeps its space when off
                .frame(width: MenuPanelMetrics.checkColumn, alignment: .center)
                .accessibilityHidden(true)
            Image(systemName: item.systemImage)
                .font(.callout)
                .foregroundStyle(Color.secondary)
                .frame(width: MenuPanelMetrics.iconColumn, alignment: .center)
                .padding(.trailing, 2)
            Text(item.title)
                .font(.callout)
                .foregroundStyle(Color.primary)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, MenuPanelMetrics.inset)
        .frame(maxWidth: .infinity, minHeight: MenuPanelMetrics.rowHeight, alignment: .leading)
        .background {
            SelectionLevelBackground(level: MenuPanelItem.backgroundLevel(highlighted: highlighted))
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
        .onHover { inside in
            onHover(inside)
            if inside {
                if !pushedCursor { NSCursor.pointingHand.push(); pushedCursor = true }
            } else if pushedCursor {
                NSCursor.pop(); pushedCursor = false
            }
        }
        .onDisappear { if pushedCursor { NSCursor.pop(); pushedCursor = false } }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(item.title)
        .accessibilityAddTraits(item.isActive ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { onTap() }
        .modifier(MenuPanelAccessibilityID(id: item.accessibilityID))
    }
}

/// The header's quiet accent text action (e.g. "Clear"): accent text, hover /
/// keyboard highlight = the rows' accent tint as a small chip + underline,
/// hand cursor.
private struct MenuPanelHeaderAction: View {
    let item: MenuPanelItem
    let highlighted: Bool
    let onHover: (Bool) -> Void
    let onTap: () -> Void

    @State private var pushedCursor = false

    var body: some View {
        Text(item.title)
            .font(.caption.weight(.medium))
            .underline(highlighted)
            .foregroundStyle(Theme.accent)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(SelectionLevelBackground(level: MenuPanelItem.backgroundLevel(highlighted: highlighted))
                .clipShape(RoundedRectangle(cornerRadius: Theme.controlRadius)))
            .contentShape(Rectangle())
            .onTapGesture(perform: onTap)
            .onHover { inside in
                onHover(inside)
                if inside {
                    if !pushedCursor { NSCursor.pointingHand.push(); pushedCursor = true }
                } else if pushedCursor {
                    NSCursor.pop(); pushedCursor = false
                }
            }
            .onDisappear { if pushedCursor { NSCursor.pop(); pushedCursor = false } }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(item.title)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { onTap() }
            .modifier(MenuPanelAccessibilityID(id: item.accessibilityID))
    }
}

private struct MenuPanelAccessibilityID: ViewModifier {
    let id: String?
    func body(content: Content) -> some View {
        if let id { content.accessibilityIdentifier(id) } else { content }
    }
}
