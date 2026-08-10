import SwiftUI
import AppKit

/// The app's mode switch (STYLEGUIDE ▸ Inputs) — replaces every
/// `.pickerStyle(.segmented)`: a capsule track whose selected segment sits on
/// a raised capsule thumb that SLIDES between segments (`matchedGeometryEffect`
/// + `Theme.spring`; instant under reduced motion). Segments are text or icon
/// views supplied by the caller (put `.help` on icon labels there). Rule #0
/// per segment: hover capsule + pointing-hand cursor. Sizes follow
/// `.controlSize` (`.small` = caption font, tighter padding). Never wraps —
/// fold the surrounding cluster instead.
struct CapsulePicker<T: Hashable, SegLabel: View>: View {
    @Binding var selection: T
    let options: [T]
    @ViewBuilder let label: (T) -> SegLabel

    @Environment(\.controlSize) private var controlSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Measured segment frames in the picker's own space — the thumb is
    /// positioned by plain `.frame`/`.offset` from these. NOT
    /// `matchedGeometryEffect`: two implementations of that (per-segment
    /// conditional thumb, then a persistent id-retargeting thumb) both
    /// rendered as an instant SWAP on AppKit-backed SwiftUI (macOS 26, field
    /// find 2026-08-03 ×2). Offset animation is a plain layout property and
    /// always interpolates. The slide is driven IMPLICITLY —
    /// `.animation(value: selection)` on the thumb, NOT `withAnimation` in
    /// `select()`: the reader hosts this picker in an `NSHostingView` whose
    /// `rootView` is REASSIGNED on every update (HorizontalReaderScroller), and an
    /// outer `withAnimation` transaction is lost across that imperative AppKit swap
    /// (the thumb snapped instead of sliding) — an implicit animation inside the
    /// hosted tree re-evaluates during the rootView update and survives it (field
    /// find 2026-08-05, reader Reader/Original slide).
    @State private var frames: [AnyHashable: CGRect] = [:]

    private static var spaceName: String { "capsule-picker" }

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.self) { opt in
                Segment(isSelected: opt == selection,
                        font: font, hPad: hPad, vPad: vPad,
                        select: { select(opt) },
                        label: { label(opt) })
                    .background(GeometryReader { g in
                        Color.clear.preference(key: SegmentFramesKey.self,
                                               value: [AnyHashable(opt): g.frame(in: .named(Self.spaceName))])
                    })
            }
        }
        .padding(2)
        .background(alignment: .topLeading) {
            if let f = frames[AnyHashable(selection)] {
                Capsule(style: .continuous)
                    .fill(Color(nsColor: .controlColor))
                    .overlay(Capsule(style: .continuous)
                        .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.10), radius: 1.5, y: 0.5)
                    .frame(width: f.width, height: f.height)
                    .offset(x: f.minX, y: f.minY)
                    // Implicit + value-scoped so it survives the reader's
                    // NSHostingView rootView reassignment (see `frames`).
                    .animation(reduceMotion ? nil : Theme.spring, value: selection)
            }
        }
        .coordinateSpace(name: Self.spaceName)
        .background(Capsule(style: .continuous).fill(Color.secondary.opacity(0.10)))
        .fixedSize()
        .onPreferenceChange(SegmentFramesKey.self) { frames = $0 }
    }

    private struct SegmentFramesKey: PreferenceKey {
        static var defaultValue: [AnyHashable: CGRect] { [:] }
        static func reduce(value: inout [AnyHashable: CGRect],
                           nextValue: () -> [AnyHashable: CGRect]) {
            value.merge(nextValue()) { $1 }
        }
    }

    private func select(_ opt: T) {
        guard opt != selection else { return }
        // The thumb animates implicitly via `.animation(value: selection)` (see
        // `frames`) — no `withAnimation` here: that transaction wouldn't survive the
        // reader's NSHostingView rootView swap, and would double up elsewhere.
        selection = opt
    }

    private var font: Font { controlSize == .small ? .caption : .callout }
    private var hPad: CGFloat { controlSize == .small ? 8 : 10 }
    private var vPad: CGFloat { controlSize == .small ? 2 : 3 }

    /// One segment: its own hover state + cursor push (the TextPillButton
    /// contract). The sliding thumb lives on the container, not here.
    // (CapsuleActionButton below shares this file: one capsule family,
    // one place to tune the silhouette.)
    private struct Segment<Content: View>: View {
        let isSelected: Bool
        let font: Font
        let hPad: CGFloat
        let vPad: CGFloat
        let select: () -> Void
        @ViewBuilder let label: () -> Content

        @State private var hovering = false
        @State private var pushedCursor = false

        var body: some View {
            Button(action: select) {
                label()
                    .font(font.weight(isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                    .padding(.horizontal, hPad).padding(.vertical, vPad)
                    .background {
                        if hovering, !isSelected {
                            Capsule(style: .continuous).fill(Color.secondary.opacity(0.12))
                        }
                    }
                    .contentShape(Capsule(style: .continuous))
            }
            .buttonStyle(.plain)
            .onHover { inside in
                withAnimation(.easeInOut(duration: 0.12)) { hovering = inside }
                if inside {
                    if !pushedCursor, !isSelected { NSCursor.pointingHand.push(); pushedCursor = true }
                } else if pushedCursor { NSCursor.pop(); pushedCursor = false }
            }
            .onDisappear { if pushedCursor { NSCursor.pop(); pushedCursor = false } }
        }
    }
}

/// Label-left / pill-right form row — the `CapsulePicker` analogue of
/// `LabeledPicker`, for a SMALL fixed set of options (2–4 short labels). Bigger or
/// dynamic lists stay a `LabeledPicker` dropdown. Optional ⓘ help dot after the label.
struct LabeledCapsulePicker<T: Hashable, SegLabel: View>: View {
    let label: String
    var help: String? = nil
    @Binding var selection: T
    let options: [T]
    @ViewBuilder let segment: (T) -> SegLabel

    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 5) {
                Text(label).foregroundStyle(.secondary)
                if let help { FieldHelpDot(text: help) }
            }
            Spacer(minLength: 12)
            CapsulePicker(selection: $selection, options: options, label: segment)
        }
    }
}

/// The `CapsulePicker` silhouette as a single ACTION button (STYLEGUIDE ▸
/// Inputs): accent-filled capsule, white label, hover deepen + hand cursor
/// (Rule #0). For the one primary action sitting flush beside a picker in a
/// control cluster (the reader's Load Images). `title: nil` = icon-only.
struct CapsuleActionButton: View {
    let title: String?
    let systemImage: String
    var help: String = ""
    let action: () -> Void

    @Environment(\.controlSize) private var controlSize
    @State private var hovering = false
    @State private var pushedCursor = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: systemImage)
                if let title { Text(title) }
            }
            .font((controlSize == .small ? Font.caption : .callout).weight(.medium))
            .foregroundStyle(.white)
            .padding(.horizontal, controlSize == .small ? 10 : 12)
            .padding(.vertical, controlSize == .small ? 4 : 5)
            .background(
                Capsule(style: .continuous)
                    .fill(Theme.accent)
                    .brightness(hovering ? 0.08 : 0)
            )
            .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help(help)
        .onHover { inside in
            withAnimation(.easeInOut(duration: 0.12)) { hovering = inside }
            if inside {
                if !pushedCursor { NSCursor.pointingHand.push(); pushedCursor = true }
            } else if pushedCursor { NSCursor.pop(); pushedCursor = false }
        }
        .onDisappear { if pushedCursor { NSCursor.pop(); pushedCursor = false } }
    }
}
