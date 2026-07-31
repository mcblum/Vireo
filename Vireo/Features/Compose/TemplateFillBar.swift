import SwiftUI
import AppKit

/// One template-fill session (0.0.55, Matt's footer ruling): the body already
/// inserted with its custom tokens LITERAL; the composer's footer swaps to
/// this bar, the message pane locks, and the current token highlights while
/// the fields walk Typeform-style — Return advances, Back revisits (answers
/// prefill; the body rebuilds from the session base on every commit), Esc
/// bows out (skipped tokens stay literal; the send-time placeholder confirm
/// backstops).
struct TemplateFillSession: Identifiable {
    let id = UUID()
    let templateName: String
    let fields: [TemplateVariables.Field]
}

/// The footer bar itself: progress + Back + the CURRENT field's typed input.
/// Text → field (Return advances) · Multi-line → a real 3–6 line box
/// (⌘↩/⌥↩ for a new line, Return advances) · Choice → dropdown (choosing
/// advances; first option preselected) · Date → picker + Next.
struct TemplateFillBar: View {
    let session: TemplateFillSession
    let index: Int
    /// A previously committed answer (Back revisit) — prefills the input.
    var committedText: String?
    var committedDate: Date?
    /// Commit the current field (nil = skip — token stays literal). The raw
    /// Date rides along for date fields so Back can prefill the picker.
    let onCommit: (String?, Date?) -> Void
    let onBack: () -> Void
    let onCancel: () -> Void

    @State private var text = ""
    @State private var date = Date()
    @State private var newlineMonitor: Any?
    @FocusState private var focused: Bool

    private var field: TemplateVariables.Field { session.fields[index] }

    var body: some View {
        // Progress caption ABOVE the row, then the field name baseline-
        // aligned to the input's FIRST line: a single-line input reads as one
        // row with its label, and a growing multiline box keeps the label
        // pinned to its top line for free.
        VStack(alignment: .leading, spacing: 4) {
            Text("\(session.templateName) — \(index + 1) of \(session.fields.count)")
                .font(.caption2).foregroundStyle(.tertiary)
            // TOP alignment, not baseline (owner ruling on the multiline
            // look): label, the input's FIRST line, and the buttons share one
            // line; a growing box extends DOWNWARD under stationary controls.
            HStack(alignment: .top, spacing: 12) {
                Text(field.name).font(.callout.weight(.semibold))
                    .lineLimit(1).truncationMode(.tail)
                    .frame(minWidth: 120, alignment: .leading)
                    .padding(.top, 5)   // optical: match the field's first text line

                input
                    .frame(maxWidth: 340, alignment: .leading)

                Spacer(minLength: 8)

                // The buttons keep center alignment among THEMSELVES and pin
                // to the row TOP beside the input's first line.
                HStack(spacing: 8) {
                    Button("Back") { onBack() }
                        .disabled(index == 0)
                        .keyboardShortcut(.leftArrow, modifiers: .command)
                    Button("Skip") { onCommit(nil, nil) }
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
                    case .text, .multiline, .embed:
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
                text = committedText ?? field.defaultValue ?? ""
            case .choice(let options):
                text = committedText ?? options.first ?? ""   // first option preselected
            case .date:
                date = committedDate ?? Date()
            case .embed:
                break   // never a fill field (customFields filters embeds)
            }
            // Autofocus must land AFTER the composer resigns its responder
            // (same-turn focus assignment loses that race).
            DispatchQueue.main.async { focused = true }
            installNewlineMonitorIfNeeded()
        }
        .onDisappear {
            if let newlineMonitor { NSEvent.removeMonitor(newlineMonitor) }
            newlineMonitor = nil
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
                // A REAL multi-line box (Matt's find: one line read as a text
                // field) — reserves three rows, grows to six.
                TextField("", text: $text, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(3...6)
                    .focused($focused)
                    .onSubmit { commit() }
                Text("↩ next · ⇧↩ new line").font(.caption2).foregroundStyle(.tertiary)
            }
        case .choice(let options):
            // First option preselected (Next accepts it); picking a different
            // one commits in the same gesture (the Typeform beat). The inner
            // HStack + trailing Spacer pins the intrinsic-width menu to the
            // slot's LEADING edge, where every other input starts.
            HStack(spacing: 0) {
                Menu {
                    ForEach(options, id: \.self) { option in
                        Button(option) { onCommit(option, nil) }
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
        case .date(let format):
            HStack(spacing: 0) {
                DatePicker("", selection: $date,
                           displayedComponents: format.includesTime ? [.date, .hourAndMinute] : [.date])
                    .datePickerStyle(.field)
                    .labelsHidden()
                    .focused($focused)
                    .fixedSize()
                Spacer(minLength: 0)
            }
        case .embed:
            EmptyView()   // filtered out of fill sessions
        }
    }

    private var committable: Bool {
        switch field.kind {
        case .text, .multiline: return !text.trimmingCharacters(in: .whitespaces).isEmpty
        case .choice:           return !text.isEmpty   // the preselected option
        case .date:             return true
        case .embed:            return false
        }
    }

    private func commit() {
        switch field.kind {
        case .text, .multiline, .choice:
            let value = text.trimmingCharacters(in: .whitespaces)
            onCommit(value.isEmpty ? nil : value, nil)
        case .date(let format):
            onCommit(format.string(from: date), date)
        case .embed:
            break
        }
    }

    /// ⇧↩ or ⌘↩ inserts a newline at the CARET in the multi-line field
    /// (owner rulings — both submitted before). An NSEvent monitor (the
    /// RecipientBackspace precedent) because SwiftUI can't reach the field
    /// editor's insertion point; scoped to this bar instance's lifetime and
    /// guarded to the field editor so it can't touch other responders.
    private func installNewlineMonitorIfNeeded() {
        guard case .multiline = field.kind, newlineMonitor == nil else { return }
        newlineMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.keyCode == 36,
                  !event.modifierFlags.intersection([.command, .shift]).isEmpty,
                  let editor = NSApp.keyWindow?.firstResponder as? NSTextView,
                  editor.isFieldEditor else { return event }
            editor.insertNewlineIgnoringFieldEditor(nil)
            return nil
        }
    }
}
