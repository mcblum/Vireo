import SwiftUI
import AppKit

/// One sidebar row: selectable, hover-highlighted, optional disclosure chevron
/// and a trailing ⋯ menu shown on hover.
struct SidebarRow: View {
    let title: String
    let icon: String?                // nil = no icon (grouped accounts w/ icons off)
    var iconColor: Color? = nil      // custom tint (Nest icons); nil = the default grey
    /// How the row is marked (`SidebarRowState.resolve`, 2026-10-02). No
    /// state draws a fill or an accent: `.active` and `.scope` sit at full
    /// strength, `.inactive` dims its label + icon to
    /// `Theme.sidebarInactiveScopeOpacity` (full again on hover), so the
    /// active row reads by contrast. `.active` tells VoiceOver "selected",
    /// `.scope` "Current scope". Utility rows (Settings, "Show N hidden")
    /// keep the default `.none`.
    var state: SidebarRowState = .none
    var badge: Int? = nil            // trailing count, right-aligned in one column
    /// What `badge` counts — drives its visual treatment (0.0.76) and whether
    /// the label goes bold (`SidebarCountKind.emphasizesLabel`). Mailbox,
    /// account, group, Nest and Flock counts are unread (the default);
    /// Snoozed/Reminders/Scheduled/Fallen count presence and pass `.total`.
    var badgeKind: SidebarCountKind = .unread
    /// Override for the count's `.help()` tooltip. nil uses
    /// `badgeKind.defaultHelp(count:)`.
    var badgeHelp: String? = nil
    var indent: CGFloat = 0
    var chevron: String? = nil
    /// Rotates the chevron 90° (expanded) with a quick spring — one glyph,
    /// animated, instead of a down/right swap (the 0.57 sweetness pass's
    /// first item, folded into the nest-groups branch).
    var chevronRotated: Bool = false
    var menu: AnyView? = nil
    let onTap: () -> Void

    @State private var hovering = false
    @State private var pushedCursor = false

    var body: some View {
        HStack(spacing: 6) {
            // No leading chevron slot at all: every row's icon starts at the
            // same left edge, and expandable rows read "Personal ›" — the
            // chevron TRAILS the label (owner ruling 2026-08-02; member rows
            // still read deeper via their `indent` alone).
            if let icon {
                Image(systemName: icon)
                    .frame(width: 18)
                    .foregroundStyle(iconColor ?? Color.secondary)
                    .opacity(contentOpacity)
            }
            // Bold (semibold) means ONE thing: unread mail waits there
            // (2026-10-02). Active/scope rows without unread read medium;
            // their main mark is contrast (every other row dims).
            Text(title).lineLimit(1)
                .fontWeight(SidebarRowState.labelWeight(
                    isUnread: badgeKind.emphasizesLabel(count: badge),
                    isActiveOrScope: state.isActiveOrScope))
                .foregroundStyle(Color.primary)
                .opacity(contentOpacity)
                // The dimming is visual only; VoiceOver hears the marking here.
                .accessibilityAddTraits(state == .active ? .isSelected : [])
                .accessibilityValue(state == .scope ? "Current scope" : "")
            if let chevron {
                Image(systemName: chevron).font(.caption2)
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(chevronRotated ? 90 : 0))
                    .animation(SidebarDnD.spring, value: chevronRotated)
            }
            Spacer(minLength: 4)
            // ⋯ sits to the LEFT of the count so hovering never shifts the pill.
            if hovering, let menu {
                menu.foregroundStyle(.secondary)
            }
            if let badge, badge > 0 { countBadge(badge) }
        }
        .padding(.leading, 16 + indent).padding(.trailing, Theme.sidebarCountTrailingInset)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        // Full-bleed hover wash — no margin to the window edge (matches the
        // list/reader). No selection fill: the active row is marked by the
        // other rows dimming. Content leads at 16 (the chevron slot) to line
        // up with the headers.
        .background(hovering ? Color.secondary.opacity(0.14) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
        .onHover { inside in
            hovering = inside
            if inside { if !pushedCursor { NSCursor.pointingHand.push(); pushedCursor = true } }
            else if pushedCursor { NSCursor.pop(); pushedCursor = false }
        }
        .onDisappear { if pushedCursor { NSCursor.pop(); pushedCursor = false } }
    }

    /// Label + icon strength: `.inactive` rows dim, everything else (and any
    /// hovered row) is full strength. Counts never dim.
    private var contentOpacity: Double {
        SidebarRowState.contentOpacity(state: state, isHovering: hovering)
    }

    /// The trailing count. `.unread` is the accent-filled capsule (no row
    /// ever wears a fill or accent behind it); `.total` is a
    /// plain muted number, so the two meanings never look interchangeable
    /// (0.0.76). Every count gets a `.help()` naming exactly what it counts.
    ///
    /// One count COLUMN on every row type (2026-10-02): both kinds share the
    /// font, the 6pt inner padding and `Theme.sidebarCountMinWidth`, and every
    /// row shares `Theme.sidebarCountTrailingInset`, so a lone digit, a pill
    /// and a muted number all end on the same right edge.
    @ViewBuilder private func countBadge(_ count: Int) -> some View {
        Group {
            switch badgeKind {
            case .unread:
                Text("\(count)").font(.caption2.weight(.semibold)).monospacedDigit()
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .frame(minWidth: Theme.sidebarCountMinWidth)
                    .background(Capsule().fill(Theme.accent))
            case .total:
                Text("\(count)").font(.caption2.weight(.semibold)).monospacedDigit()
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .frame(minWidth: Theme.sidebarCountMinWidth)
            }
        }
        .help(badgeHelp ?? badgeKind.defaultHelp(count: count))
    }
}

/// Full-width collapsible section header (ACCOUNTS/NESTS): caption caps + a
/// rotating chevron, hover background + hand cursor (DESIGN Rule 0). Collapsed
/// state persists via the view's @AppStorage.
struct CollapsibleSectionHeader: View {
    let title: String
    let collapsed: Bool
    /// One-line explanation shown on hover (`SidebarSectionCopy`). nil = no
    /// tooltip (an empty `.help` still draws a blank hover bubble, so this is
    /// applied only when there's real text).
    var help: String? = nil
    let toggle: () -> Void

    var body: some View {
        Group {
            if let help {
                SectionHeaderToggle(title: title, collapsed: collapsed, toggle: toggle)
                    .help(help)
            } else {
                SectionHeaderToggle(title: title, collapsed: collapsed, toggle: toggle)
            }
        }
        .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The bare title+chevron toggle — embeddable in composite headers (FOLDERS
/// keeps its ＋ button beside it).
struct SectionHeaderToggle: View {
    let title: String
    let collapsed: Bool
    let toggle: () -> Void

    @State private var hovering = false
    @State private var pushedCursor = false

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 4) {
                Text(title).font(.caption2.weight(.semibold))
                    .foregroundStyle(hovering ? .primary : .secondary)
                Image(systemName: "chevron.right")
                    .font(.system(size: 7, weight: .bold))
                    .rotationEffect(.degrees(collapsed ? 0 : 90))
                    .foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            hovering = inside
            if inside { if !pushedCursor { NSCursor.pointingHand.push(); pushedCursor = true } }
            else if pushedCursor { NSCursor.pop(); pushedCursor = false }
        }
        .onDisappear { if pushedCursor { NSCursor.pop(); pushedCursor = false } }
    }
}
