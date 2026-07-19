import SwiftUI
import AppKit

/// The text-link treatment (STYLEGUIDE Rule #0's link pattern, extracted from
/// ContactCardView): plain text — no fill, no chip — that underlines and shows
/// the pointing-hand cursor on hover. Use it for quiet inline actions where a
/// pill/chip would read as a badge or a second identity chip (field find
/// 2026-07-19: the reader header's Unsubscribe pill next to the sender chip
/// read as a SECOND SENDER).
///
/// - `tint`: the resting color — `Theme.accent` for primary links (contact
///   card addresses), `.secondary` for quiet metadata affordances.
/// - `help`: optional tooltip.
struct HoverLinkText: View {
    let text: String
    var font: Font = .callout
    var tint: Color = Theme.accent
    var help: String? = nil
    let action: () -> Void

    @State private var hovering = false
    @State private var pushedCursor = false

    var body: some View {
        Text(text)
            .font(font)
            .foregroundStyle(tint)
            .underline(hovering)
            .lineLimit(1)
            .contentShape(Rectangle())
            .onTapGesture(perform: action)
            .help(help ?? "")
            .onHover { inside in
                hovering = inside
                if inside {
                    if !pushedCursor { NSCursor.pointingHand.push(); pushedCursor = true }
                } else if pushedCursor {
                    NSCursor.pop(); pushedCursor = false
                }
            }
            .onDisappear { if pushedCursor { NSCursor.pop(); pushedCursor = false } }
    }
}
