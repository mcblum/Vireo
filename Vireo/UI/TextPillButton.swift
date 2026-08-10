import SwiftUI
import AppKit

/// Small text-only chip button (Claude-style): reads as text with an optional
/// tinted background rather than a heavy push button.
///
/// - `filled`: a subtle colored fill in `tint` (e.g. the spam red), matching the
///   verdict pills. Otherwise the background is transparent and it's plain text.
/// - `check`: draws a `CheckmarkDraw` before the title while true — the copy
///   ceremony ("Copied"); the stroke animates on, the reset is instant.
/// Both variants gain a faint hover background and the hand cursor.
struct TextPillButton: View {
    let title: String
    var tint: Color = .secondary
    var filled: Bool = false
    var check: Bool = false
    let action: () -> Void

    @State private var hovering = false
    @State private var pushedCursor = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if check {
                    CheckmarkDraw(drawn: check, tint: tint, lineWidth: 1.6)
                        .frame(width: 9, height: 9)
                }
                Text(title)
            }
                .font(.caption.weight(.medium))
                .padding(.horizontal, 8).padding(.vertical, 2)
                .background(Capsule().fill(background))
                .foregroundStyle(tint)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            hovering = inside
            if inside { if !pushedCursor { NSCursor.pointingHand.push(); pushedCursor = true } }
            else if pushedCursor { NSCursor.pop(); pushedCursor = false }
        }
        .onDisappear { if pushedCursor { NSCursor.pop(); pushedCursor = false } }
    }

    private var background: Color {
        if filled { return tint.opacity(hovering ? 0.30 : 0.18) }   // matches the verdict pill fill
        return hovering ? tint.opacity(0.12) : .clear
    }
}
