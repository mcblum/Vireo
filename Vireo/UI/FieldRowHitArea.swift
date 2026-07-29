import SwiftUI
import AppKit

/// Makes an entire form row a text-entry target: clicking anywhere on the band
/// — the label, the padding, the blank trailing space — drops the caret into
/// the row's field, and the I-beam cursor spans the whole band so the target
/// is visible BEFORE the click (field report 2026-07-29: the compose To/Subject
/// rows were only clickable directly on the text, with no cursor hint).
///
/// Apply AFTER the row's padding so the full band is active. Child controls
/// (buttons, pills) keep precedence over the row tap; anything clickable
/// inside the row should push its own pointing-hand on hover — the NSCursor
/// stack restores the row's I-beam on exit.
struct FieldRowHitArea: ViewModifier {
    let focusField: () -> Void
    @State private var pushedCursor = false

    func body(content: Content) -> some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture(perform: focusField)
            .onHover { inside in
                if inside { if !pushedCursor { NSCursor.iBeam.push(); pushedCursor = true } }
                else if pushedCursor { NSCursor.pop(); pushedCursor = false }
            }
            .onDisappear { if pushedCursor { NSCursor.pop(); pushedCursor = false } }
    }
}

extension View {
    /// The whole row focuses `focus`'s field on click, with a row-wide I-beam.
    func fieldRowHitArea(focus: @escaping () -> Void) -> some View {
        modifier(FieldRowHitArea(focusField: focus))
    }
}
