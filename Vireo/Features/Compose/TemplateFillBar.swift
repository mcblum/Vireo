import SwiftUI

/// One template-fill session (0.0.55, Matt's footer ruling): the body already
/// inserted with its custom tokens LITERAL; the composer's footer swaps to
/// this bar, the message pane locks, and the current token highlights while
/// the fields walk Typeform-style — Return advances, Esc bows out (skipped
/// tokens stay literal; the send-time placeholder confirm backstops).
struct TemplateFillSession: Identifiable {
    let id = UUID()
    let templateName: String
    let fields: [TemplateVariables.Field]
}

/// The footer bar itself: progress + the CURRENT field's typed input.
/// Text → field (Return advances) · Multi-line → growing field (⌥↩ for a
/// new line) · Choice → dropdown (choosing advances) · Date → picker + Next.
struct TemplateFillBar: View {
    let session: TemplateFillSession
    let index: Int
    /// Commit the current field (nil/empty = skip — token stays literal).
    let onCommit: (String?) -> Void
    let onCancel: () -> Void

    @State private var text = ""
    @State private var date = Date()
    @FocusState private var focused: Bool

    private var field: TemplateVariables.Field { session.fields[index] }

    var body: some View {
        // Progress caption ABOVE the row, then the field name baseline-
        // aligned to the input's FIRST line (Matt's line-height find): a
        // single-line input reads as one row with its label, and a growing
        // multiline box keeps the label pinned to its top line for free.
        VStack(alignment: .leading, spacing: 4) {
            Text("\(session.templateName) — \(index + 1) of \(session.fields.count)")
                .font(.caption2).foregroundStyle(.tertiary)
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(field.name).font(.callout.weight(.semibold))
                    .lineLimit(1).truncationMode(.tail)
                    .frame(minWidth: 120, alignment: .leading)

                input
                    .frame(maxWidth: 340, alignment: .leading)

                Spacer(minLength: 8)

                // The buttons keep center alignment among THEMSELVES (the ✕
                // is an icon with no useful baseline); the group rides the
                // row's baseline via Skip's.
                HStack(spacing: 8) {
                    Button("Skip") { onCommit(nil) }
                    // Return advances: text kinds submit through the focused
                    // field's onSubmit; choice/date have no submitting field,
                    // so Next carries the default action THERE (never on text
                    // kinds — a focused field's Return would double-fire and
                    // skip a step).
                    switch field.kind {
                    case .choice, .date:
                        Button("Next") { commit() }
                            .buttonStyle(.borderedProminent)
                            .keyboardShortcut(.defaultAction)
                            .disabled(!committable)
                    case .text, .multiline:
                        Button("Next") { commit() }
                            .buttonStyle(.borderedProminent)
                            .disabled(!committable)
                    }
                    HoverIconButton(action: onCancel) {
                        Image(systemName: "xmark").font(.caption).foregroundStyle(.secondary)
                    }
                    .help("Stop filling — remaining blanks stay as placeholders")
                    // Esc anywhere in the bar bows out.
                    .keyboardShortcut(.cancelAction)
                }
            }
        }
        .padding(.horizontal, 24).padding(.vertical, 12)
        // The Typeform beat: each field slides up into place. Identity comes
        // from the PARENT (.id on the bar itself) so @State resets per field.
        .transition(.asymmetric(insertion: .move(edge: .bottom).combined(with: .opacity),
                                removal: .move(edge: .top).combined(with: .opacity)))
        .onAppear {
            switch field.kind {
            case .text, .multiline:
                text = field.defaultValue ?? ""      // defaults prefill, ready to accept
            case .choice(let options):
                text = options.first ?? ""           // first option preselected (field-find ruling)
            case .date:
                break
            }
            date = Date()
            // Autofocus must land AFTER the composer resigns its responder
            // (same-turn focus assignment loses that race — the field find:
            // the flow demanded the mouse).
            DispatchQueue.main.async { focused = true }
        }
    }

    @ViewBuilder private var input: some View {
        switch field.kind {
        case .text:
            TextField("", text: $text)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onSubmit { commit() }
        case .multiline:
            VStack(alignment: .leading, spacing: 2) {
                TextField("", text: $text, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1...4)
                    .focused($focused)
                    .onSubmit { commit() }
                Text("⌥↩ for a new line").font(.caption2).foregroundStyle(.tertiary)
            }
        case .choice(let options):
            // First option preselected (Next accepts it); picking a different
            // one commits in the same gesture (the Typeform beat). The inner
            // HStack + trailing Spacer pins the intrinsic-width menu to the
            // slot's LEADING edge, where every other input starts — a flex
            // frame's alignment quietly centered it (field find).
            HStack(spacing: 0) {
                Menu {
                    ForEach(options, id: \.self) { option in
                        Button(option) { onCommit(option) }
                    }
                } label: {
                    HStack {
                        Text(text.isEmpty ? "Choose…" : text)
                        Image(systemName: "chevron.up.chevron.down").font(.caption2)
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                Spacer(minLength: 0)
            }
        case .date:
            HStack(spacing: 0) {
                DatePicker("", selection: $date, displayedComponents: .date)
                    .datePickerStyle(.field)
                    .labelsHidden()
                    .focused($focused)
                    .fixedSize()
                Spacer(minLength: 0)
            }
        }
    }

    private var committable: Bool {
        switch field.kind {
        case .text, .multiline: return !text.trimmingCharacters(in: .whitespaces).isEmpty
        case .choice:           return !text.isEmpty   // the preselected option
        case .date:             return true
        }
    }

    private func commit() {
        switch field.kind {
        case .text, .multiline, .choice:
            let value = text.trimmingCharacters(in: .whitespaces)
            onCommit(value.isEmpty ? nil : value)
        case .date:
            onCommit(date.formatted(date: .long, time: .omitted))
        }
    }
}
