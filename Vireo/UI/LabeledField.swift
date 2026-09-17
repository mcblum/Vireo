import SwiftUI
import AppKit

/// Standard form input row (see DESIGN.md): a left-aligned label with no
/// background, and the input **right-justified inside a rounded background box**.
/// The whole box is clickable to focus, highlights when focused, and shows an
/// I-beam cursor on hover.
struct LabeledField: View {
    let label: String
    @Binding var text: String
    var placeholder: String = ""
    var secure: Bool = false
    /// Fixed label column width — pass the same value across a form's rows so the
    /// input boxes align into one column (nil = natural label width).
    var labelWidth: CGFloat? = nil
    /// Plain-English explanation behind a little ⓘ next to the label (click for
    /// a popover; hover shows it as a tooltip too). For fields whose meaning
    /// isn't obvious from the label alone — e.g. which name recipients see.
    var help: String? = nil
    /// Multi-line entry (vertical-axis TextField, left-aligned, grows to a few
    /// lines) — for prose-shaped values like an llm prompt template.
    var multiline: Bool = false
    /// The input box's minimum width. The 150 default fits Settings forms;
    /// dense multi-field rows (the template header's Trigger/To/Cc) pass a
    /// smaller floor so the row can compress instead of shoving the split
    /// view's columns off the window (the 0.0.55 bleed class).
    var inputMinWidth: CGFloat = 150
    /// Leading layout: the input hugs the label and fills the remaining row,
    /// text leading-aligned — for wide detail-pane rows (the mailing-list
    /// alias field). The default trailing layout is for Settings FORMS, where
    /// the boxes right-align into a column; in a wide pane that reads as a
    /// stray box floating far from its label (field find 2026-08-27).
    var fill: Bool = false

    @FocusState private var focused: Bool
    @State private var pushedCursor = false

    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 5) {
                Text(label).foregroundStyle(.secondary)
                if let help { FieldHelpDot(text: help) }
            }
            .frame(width: labelWidth, alignment: .leading)
            if !fill { Spacer(minLength: 12) }
            input
                .textFieldStyle(.plain)
                .multilineTextAlignment(multiline || fill ? .leading : .trailing)
                .focused($focused)
                .padding(.horizontal, 8).padding(.vertical, 5)
                .frame(minWidth: inputMinWidth, maxWidth: multiline || fill ? .infinity : 280)
                .background(
                    RoundedRectangle(cornerRadius: Theme.controlRadius)
                        .fill(Color.secondary.opacity(focused ? 0.20 : 0.10))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.controlRadius)
                        .strokeBorder(focused ? Theme.accent : .clear, lineWidth: 1)
                )
                .contentShape(RoundedRectangle(cornerRadius: Theme.controlRadius))
                .simultaneousGesture(TapGesture().onEnded { focused = true })
                .onHover { inside in
                    if inside { if !pushedCursor { NSCursor.iBeam.push(); pushedCursor = true } }
                    else if pushedCursor { NSCursor.pop(); pushedCursor = false }
                }
                .onDisappear { if pushedCursor { NSCursor.pop(); pushedCursor = false } }
        }
    }

    @ViewBuilder private var input: some View {
        if secure { SecureField(placeholder, text: $text) }
        else if multiline { TextField(placeholder, text: $text, axis: .vertical).lineLimit(3...10) }
        else { TextField(placeholder, text: $text) }
    }
}

/// The little ⓘ beside a form label: hover for a tooltip, click for a popover
/// with the same text (tooltips are easy to miss; the popover is deliberate).
/// Standard hover background + hand cursor via HoverIconButton.
struct FieldHelpDot: View {
    let text: String
    @State private var showing = false

    var body: some View {
        HoverIconButton(size: CGSize(width: 18, height: 18), action: { showing.toggle() }) {
            Image(systemName: "info.circle")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
        .help(text)
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            // LocalizedStringKey so **bold** and inline markdown render.
            Text(.init(text))
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: 260, alignment: .leading)
                .padding(14)
        }
    }
}

/// Matching label-left / control-right row for pickers.
struct LabeledPicker<S: Hashable, Content: View>: View {
    let label: String
    @Binding var selection: S
    /// Plain-English explanation behind a little ⓘ next to the label (same as
    /// `LabeledField.help`).
    var help: String? = nil
    @ViewBuilder var content: () -> Content

    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 5) {
                Text(label).foregroundStyle(.secondary)
                if let help { FieldHelpDot(text: help) }
            }
            Spacer(minLength: 12)
            Picker("", selection: $selection) { content() }
                .labelsHidden().fixedSize()
        }
    }
}

extension Binding where Value == Int {
    /// String proxy so an Int can drive a LabeledField.
    var asText: Binding<String> {
        Binding<String>(
            get: { String(wrappedValue) },
            set: { wrappedValue = Int($0.filter(\.isNumber)) ?? wrappedValue }
        )
    }
}

extension Binding where Value == String? {
    /// Non-optional proxy so an optional String can drive a LabeledField.
    /// Writing whitespace-only text stores nil, so a field the user cleared
    /// reads back as "unset" rather than as an empty-but-present value.
    var orEmpty: Binding<String> {
        Binding<String>(
            get: { wrappedValue ?? "" },
            set: {
                let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
                wrappedValue = trimmed.isEmpty ? nil : $0
            }
        )
    }
}
