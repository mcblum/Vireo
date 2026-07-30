import SwiftUI

/// The token builder (0.0.55, Matt's ruling: "those strings are clunky") —
/// click a {{token}} in the TEMPLATE editor and edit it structurally: name
/// field, type picker, a real option-list editor for choices (never a
/// hand-typed "|"), a default-value field for text kinds. Apply serializes
/// back through `TemplateVariables.tokenString` and rewrites the ONE clicked
/// token in place. Anchored at the token like the slash menu.
struct TokenBuilderCard: View {
    /// What was clicked, parsed; Apply receives the rebuilt Field.
    let initial: TemplateVariables.Field
    let onApply: (TemplateVariables.Field) -> Void
    let onCancel: () -> Void

    private enum KindChoice: String, CaseIterable, Identifiable {
        case text = "Text"
        case multiline = "Multi-line"
        case choice = "Choice"
        case date = "Date"
        var id: String { rawValue }
    }

    @State private var name = ""
    @State private var kind: KindChoice = .text
    @State private var defaultValue = ""
    @State private var options: [String] = []
    @FocusState private var nameFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Template blank").font(.headline)

            LabeledField(label: "Name", text: $name, labelWidth: 60)
                .focused($nameFocused)

            HStack(spacing: 12) {
                Text("Type").foregroundStyle(.secondary).frame(width: 60, alignment: .leading)
                Picker("", selection: $kind) {
                    ForEach(KindChoice.allCases) { k in Text(k.rawValue).tag(k) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }

            switch kind {
            case .text, .multiline:
                LabeledField(label: "Default", text: $defaultValue, labelWidth: 60,
                             help: "Prefilled in the blank when the template is used — accept it with Return or type over it.")
            case .choice:
                optionsEditor
            case .date:
                Text("A date picker is offered when the template is used.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            HStack {
                Spacer()
                Button("Cancel") { onCancel() }
                    .keyboardShortcut(.cancelAction)
                Button("Apply") { apply() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!applicable)
            }
        }
        .padding(14)
        .frame(width: 320)
        .background(RoundedRectangle(cornerRadius: Theme.radius)
            .fill(.regularMaterial)
            .shadow(color: .black.opacity(0.25), radius: 12, y: 4))
        .overlay(RoundedRectangle(cornerRadius: Theme.radius)
            .strokeBorder(Color.secondary.opacity(0.25)))
        .onAppear { seed() }
    }

    /// The choice editor: one row per option, remove ✕ on hover, Add Option.
    private var optionsEditor: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Options").font(.caption).foregroundStyle(.secondary)
            ForEach(options.indices, id: \.self) { idx in
                HoverRow {
                    TextField("Option \(idx + 1)", text: Binding(
                        get: { idx < options.count ? options[idx] : "" },
                        set: { if idx < options.count { options[idx] = $0 } }
                    ))
                    .textFieldStyle(.plain)
                } trailing: {
                    HoverIconButton(action: { options.remove(at: idx) }) {
                        Image(systemName: "xmark").font(.caption2).foregroundStyle(.secondary)
                    }
                    .help("Remove option")
                }
            }
            Button { options.append("") } label: {
                Label("Add Option", systemImage: "plus").font(.callout)
            }
        }
    }

    private var applicable: Bool {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.first?.isLetter == true,
              !trimmed.contains("{"), !trimmed.contains("}"), !trimmed.contains(":"),
              !trimmed.contains("|") else { return false }
        if kind == .choice {
            return options.contains { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        }
        return true
    }

    private func seed() {
        name = initial.name
        defaultValue = initial.defaultValue ?? ""
        switch initial.kind {
        case .text:      kind = .text
        case .multiline: kind = .multiline
        case .date:      kind = .date
        case .choice(let opts):
            kind = .choice
            options = opts.isEmpty ? ["", ""] : opts
        }
        nameFocused = true
    }

    private func apply() {
        let trimmedName = name.trimmingCharacters(in: .whitespaces)
        let trimmedDefault = defaultValue.trimmingCharacters(in: .whitespaces)
        let field: TemplateVariables.Field
        switch kind {
        case .text:
            field = .init(name: trimmedName, kind: .text,
                          defaultValue: trimmedDefault.isEmpty ? nil : trimmedDefault)
        case .multiline:
            field = .init(name: trimmedName, kind: .multiline,
                          defaultValue: trimmedDefault.isEmpty ? nil : trimmedDefault)
        case .date:
            field = .init(name: trimmedName, kind: .date)
        case .choice:
            let cleaned = options.map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && !$0.contains("|") && !$0.contains("{") && !$0.contains("}") }
            field = .init(name: trimmedName, kind: .choice(cleaned))
        }
        onApply(field)
    }
}
