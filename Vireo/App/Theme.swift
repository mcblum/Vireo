import SwiftUI
import AppKit

/// Design tokens — typography, spacing, and the color ramp that also feeds
/// the Reader view's CSS variables. Single source of truth for "the look".
enum Theme {
    // Spacing scale (keep it small and consistent).
    static let gutter: CGFloat = 16

    /// Leading indent for rows INSIDE an expanded sidebar group (account
    /// members, nest members). Deliberately subtle — Notion-style: one clear
    /// step against the 18pt icon column, not a full column's worth.
    static let sidebarMemberIndent: CGFloat = 10

    // Corner radii — reference these, never a literal (see STYLEGUIDE.md).
    static let controlRadius: CGFloat = 6   // buttons, rows, inputs, small chips
    static let radius: CGFloat = 8          // larger container surfaces
    static let cardRadius: CGFloat = 12     // large content cards (conversation message blocks)

    /// Height of the top toolbars (list search bar, reader action bar) so their
    /// bottom dividers line up across columns.
    static let toolbarHeight: CGFloat = 48

    /// Height of the bottom bars (sidebar Settings row, list sync/count footer)
    /// so their top dividers line up across columns.
    static let bottomBarHeight: CGFloat = 40

    /// The composer's readable-width cap for the EDITOR BODY (design review,
    /// 0.0.76): an unconstrained line at the panel's ~880pt max width ran well
    /// past a comfortable reading measure. The recipient/subject fields were
    /// capped too and no longer are — they are fields, not prose, and
    /// recipients need the room to wrap (owner ruling 2026-09-16).
    /// ~72–80 characters at `Theme.body`. A MAX, never a forced width — a
    /// narrower surface (the 560pt floor) still gets the whole thing; see
    /// `ComposeContentWidthLayout`.
    static let composeContentMaxWidth: CGFloat = 680

    // Motion tokens (STYLEGUIDE ▸ Motion). Reference these, never inline
    // curves: motion is only ever a response to the user's own action.
    /// The micro-interaction spring — same curve as `SidebarDnD.spring` (the
    /// sidebar chevron/reorder motion), promoted app-wide for the sweetness
    /// pass (capsule slide, star pop, toast entry).
    static let spring = Animation.spring(response: 0.28, dampingFraction: 0.85)
    /// One-shot draw-on strokes (the checkmark ceremony). Short and done.
    static let draw = Animation.easeOut(duration: 0.35)

    /// The macOS 26 (Tahoe) sidebar floats with a small bottom inset, so the list
    /// footer (anchored to the window edge) must be this much taller for its top
    /// divider to meet the sidebar's bottom row. Tune here if the OS changes it.
    static let sidebarBottomInset: CGFloat = 8

    // Type scale.
    static let body = Font.system(size: 14)
    static let subject = Font.system(size: 14, weight: .semibold)
    static let title = Font.system(size: 20, weight: .semibold)

    // Message-list row typography, scaled by the user's Text Size setting
    // (Settings ▸ Advanced). Rows read the setting via @AppStorage and pass it
    // here — same tokens, one knob. Bases: sender 15, body/subject 14, detail
    // 11, summary 12, caption (dates) 10.
    static func listBody(_ ts: TextSize) -> Font { .system(size: ts.scaled(14)) }
    /// The sender line — a point larger than the subject (15 vs 14) so the
    /// person reads as the row's headline and rows separate by eye without extra
    /// whitespace. Semibold unread, regular read (the size + brighter color
    /// carry the read-state contrast; see `senderColor` in ThreadRow).
    static func listSender(_ ts: TextSize, unread: Bool) -> Font {
        .system(size: ts.scaled(15), weight: unread ? .semibold : .regular)
    }
    static func listDetail(_ ts: TextSize) -> Font { .system(size: ts.scaled(11)) }
    static func listSummary(_ ts: TextSize) -> Font { .system(size: ts.scaled(12)) }
    static func listCaption(_ ts: TextSize) -> Font { .system(size: ts.scaled(10)) }

    /// Uniform list row height for a Text Size (base 56, or 86 with the
    /// AI-summary line) — the fixed-height NSTableView path needs the height to
    /// scale WITH the type or Large clips the second line.
    ///
    /// The summary height is nearly EXACTLY consumed, so it moves with the
    /// padding: 18 (15pt sender) + 3 + 17 (14pt subject) + 3 + 30 (two 12pt
    /// summary lines) = 71 of content, plus `listRowVerticalPadding` top and
    /// bottom (14) = 85, inside 86. Shrink the padding or grow the type without
    /// revisiting this and the second summary line clips.
    static func listRowHeight(withSummary: Bool, textSize ts: TextSize) -> CGFloat {
        ts.scaled(withSummary ? 86 : 56)
    }

    /// Single-line row height for the BOTTOM reading-pane layout. A full-width
    /// horizontal list wants the classic columns-style density every
    /// bottom-preview client (Apple Mail classic, Outlook, Thunderbird) switches
    /// to — the two-line card row reads as bloat there. One line of list type
    /// plus breathing room.
    static func compactListRowHeight(textSize ts: TextSize) -> CGFloat { ts.scaled(30) }

    /// The compact row's fixed sender column, so subjects align down the
    /// full-width list like a real column view.
    static func compactSenderWidth(_ ts: TextSize) -> CGFloat { ts.scaled(180) }

    // MARK: - Message-list row margins
    //
    // Top, bottom, and trailing sit at an even 12pt. The LEADING side is wider
    // by design: it carries the unread-dot gutter, and a dot squeezed into a
    // 12pt margin (as it briefly was) had no room to read as a row marker. A
    // margin with a dot in it isn't perceived as whitespace the way the empty
    // trailing margin is — the eye discounts the dot's column — so a wider
    // leading inset still reads as balanced against the 12pt trailing one.
    //
    // Prior states this replaces: a 4pt trailing inset against 21pt leading
    // (invisible until the always-present preview line ran full width), and then
    // a fully even 12pt box that left the dot cramped.

    /// Leading cell-edge → dot. Small: the dot reads as an edge marker.
    static let listRowEdgePadding: CGFloat = 5
    /// The unread dot.
    static let listRowDotWidth: CGFloat = 7
    /// Dot → text. The real gutter — this is the "room for the dot".
    static let listRowDotGap: CGFloat = 8
    /// Where a row's text begins: edge + dot + gap. Wider than the trailing
    /// inset on purpose (the dot lives in here).
    static let listRowLeadingInset: CGFloat = listRowEdgePadding + listRowDotWidth + listRowDotGap
    /// Trailing inset for the date/pill/summary, matching top and bottom. Parent
    /// and child rows share it so their right edges line up in an expanded thread.
    static let listRowTrailingInset: CGFloat = 12
    /// Top and bottom — the most compact margin (rows separate by the sender's
    /// size/contrast, not by whitespace). Baked into `listRowHeight` — the two
    /// must move together. Deliberately smaller than the horizontal insets.
    static let listRowVerticalPadding: CGFloat = 7

    /// Colors exported to `reader.css` as `--ink`, `--muted`, etc.
    /// Resolve against the active color scheme before injecting.
    /// `--accent` (message links) is the brand violet on light, brand raspberry
    /// on dark — raspberry has the contrast violet lacks on the dark surface.
    /// `--body-size` scales the reader body type with the Text Size setting.
    static func cssVariables(for scheme: ColorScheme,
                             textSize: TextSize = .standard) -> [String: String] {
        var vars = scheme == .dark
            ? ["--ink": "#ececf1", "--muted": "#9b9ba4", "--surface": "#1e1e22",
               "--surface2": "#27272c", "--line": "#3a3a42", "--accent": "#c95792"]
            : ["--ink": "#1c1c1e", "--muted": "#6b6b70", "--surface": "#ffffff",
               "--surface2": "#f4f4f5", "--line": "#d4d4da", "--accent": "#7c4585"]
        vars["--body-size"] = "\(textSize.readerBodyPx)px"
        vars.merge(findCSSVariables(dark: scheme == .dark)) { current, _ in current }
        return vars
    }

    /// ⌘F highlight colors (CSS Custom Highlight API — see ReaderFindModel):
    /// every match gets an amber wash, the ACTIVE match a solid flag-amber
    /// fill with dark ink — unmistakable on mail backgrounds, unlike the
    /// gray inactive text selection it replaced. Derived from `Theme.flag`
    /// (deep amber `#D9912F` on light, brand amber `#F8B55F` on dark — keep
    /// in step with `flag` above). Split out of `cssVariables` so ORIGINAL
    /// mode — which injects no reader theme — can still inject these (find
    /// works in both modes; Original is pinned light, so it takes the light
    /// values). Consumed by `MailWebView.findHighlightCSS`.
    static func findCSSVariables(dark: Bool) -> [String: String] {
        dark
            ? ["--find-wash": "rgba(248, 181, 95, 0.32)",
               "--find-active": "#f8b55f",
               "--find-active-ink": "#1c1c1e"]
            : ["--find-wash": "rgba(217, 145, 47, 0.28)",
               "--find-active": "#d9912f",
               "--find-active-ink": "#1c1c1e"]
    }

    /// The Reader's page surface as a native SwiftUI color, so the conversation's
    /// SwiftUI chrome (headers, timeline rail) sits on the exact same color as the
    /// web-rendered message bodies (`--surface`) and the thread reads as one sheet.
    /// Dark mirrors `--surface` #1e1e22; light is plain white.
    static func readerSurfaceColor(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0x1e / 255, green: 0x1e / 255, blue: 0x22 / 255)
            : .white
    }

    /// Brand accent — violet on light, raspberry on dark. Self-contained on purpose:
    /// the system `Color.accentColor` is overridden by whatever accent the user picks
    /// in System Settings (macOS honors an app's AccentColor asset only when the system
    /// accent is "Multicolor"), so Vireo's brand would vanish. This always shows.
    /// AppKit form of the brand accent (dynamic light/dark) — for NSView code that can't
    /// read the SwiftUI `accent`, e.g. the message list's native selection fill.
    static let accentNSColor = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 0xC9 / 255, green: 0x57 / 255, blue: 0x92 / 255, alpha: 1)
            : NSColor(srgbRed: 0x7C / 255, green: 0x45 / 255, blue: 0x85 / 255, alpha: 1)
    }
    static let accent = Color(nsColor: accentNSColor)

    /// The app icon's background gradient (Packaging/make-icon.swift) — the launch
    /// overlay uses it so the splash reads as the icon come to life. Same in both
    /// appearances on purpose: it's the icon, not a surface.
    static let iconGradientTop = Color(.sRGB, red: 0.66, green: 0.58, blue: 0.88)
    static let iconGradientBottom = Color(.sRGB, red: 0.47, green: 0.38, blue: 0.74)

    /// Brand amber, used for the flag/star accent — the warm pop against the cool
    /// violet/raspberry accents. Deepened in light mode so a small filled star stays
    /// legible on white; full brand amber on dark where it sings.
    static let flag = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 0xF8 / 255, green: 0xB5 / 255, blue: 0x5F / 255, alpha: 1)
            : NSColor(srgbRed: 0xD9 / 255, green: 0x91 / 255, blue: 0x2F / 255, alpha: 1)
    })

    // MARK: - Message-list selection (0.0.76)
    //
    // The list's selected-row fill moved from a SOLID `accentNSColor` wash (it
    // dominated the whole window and fought with every other pink control —
    // design pass, 0.0.75 screenshots) to a muted accent wash + a solid accent
    // bar on the row's leading edge — see `BrandSelectionRowView.drawSelection`.
    // Text on a selected row no longer switches to white: the fill is a wash
    // now, not an accent-FILLED surface, so the "white only on an accent fill"
    // rule (STYLEGUIDE ▸ Typography & color) no longer applies to it.

    /// Selected-row fill alpha when the table is NOT the key/first-responder
    /// view (`!isEmphasized`) — a selection that exists but doesn't currently
    /// have keyboard focus.
    static let selectionFillAlpha: CGFloat = 0.12
    /// Selected-row fill alpha when the table IS emphasized (key window, first
    /// responder) — deliberately stronger than `selectionFillAlpha` so a
    /// keyboard-focused selection stays visually distinct from a
    /// selected-but-unfocused row (e.g. after clicking into the reader).
    static let selectionFillAlphaFocused: CGFloat = 0.18
    /// Width of the solid accent bar on a selected row's leading edge — the
    /// "stronger edge indicator" the muted fill needs to still read clearly as
    /// selection at a glance.
    static let selectionEdgeBarWidth: CGFloat = 3
}
