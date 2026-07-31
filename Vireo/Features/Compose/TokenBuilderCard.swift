import SwiftUI

/// The token builder (0.0.55, Matt's ruling: "those strings are clunky") —
/// click a {{token}} in the TEMPLATE editor and edit it structurally: name
/// field, type picker, a real option-list editor for choices (boxed inputs,
/// hover-revealed remove, drag-reorder with the sidebar's insertion-line
/// pattern — never a hand-typed "|"), a default-value field for text kinds.
/// Apply serializes back through `TemplateVariables.tokenString` and rewrites
/// the ONE clicked token in place. Anchored at the token like the slash menu.
struct TokenBuilderCard: View {
    /// What was clicked, parsed; Apply receives the rebuilt Field.
    let initial: TemplateVariables.Field
    /// Other templates this one may EMBED ({{embed:Name}} partials, ruled
    /// 2026-07-30) — the current template excluded (self-reference is
    /// cycle-guarded anyway, but the picker shouldn't offer it).
    var embeddableTemplates: [String] = []
    let onApply: (TemplateVariables.Field) -> Void
    let onCancel: () -> Void

    private enum KindChoice: String, CaseIterable, Identifiable {
        case text = "Text"
        case multiline = "Multi-line"
        case choice = "Choice"
        case date = "Date"
        case embed = "Embedded"
        var id: String { rawValue }
    }

    // Wide enough for "Default" + its help dot on ONE line (64 wrapped it).
    private static let labelWidth: CGFloat = 78

    @State private var name = ""
    @State private var kind: KindChoice = .text
    @State private var defaultValue = ""
    @State private var options: [String] = []
    @State private var dateFormat: TemplateVariables.DateFormat = .long
    @State private var embedRef = ""
    /// The option list's OWN drag state — never the sidebar's (one live drag
    /// per state instance; the card's drags must not open sidebar gaps).
    @StateObject private var optionDrag = SidebarDragState()
    @FocusState private var nameFocused: Bool

    var body: some View {
        // A sibling PANEL of the template editor (never an overlay — the
        // floating card lost the cursor fight with the NSTextView under it).
        // Header, scrolling fields, pinned footer.
        VStack(alignment: .leading, spacing: 0) {
            Text("Template blank").font(.headline)
                .padding(.horizontal, 14)
                .frame(height: Theme.toolbarHeight)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if kind != .embed {
                        LabeledField(label: "Name", text: $name, labelWidth: Self.labelWidth)
                            .focused($nameFocused)
                    }

                    // LabeledPicker, not segmented: the choices don't fit
                    // the 280pt panel as segments. Embedded appears only
                    // when there's another template to embed.
                    LabeledPicker(label: "Type", selection: $kind) {
                        ForEach(KindChoice.allCases.filter {
                            $0 != .embed || !embeddableTemplates.isEmpty || kind == .embed
                        }) { k in Text(k.rawValue).tag(k) }
                    }

                    switch kind {
                    case .text, .multiline:
                        LabeledField(label: "Default", text: $defaultValue, labelWidth: Self.labelWidth,
                                     help: "Prefilled in the blank when the template is used — accept it with Return or type over it.")
                    case .choice:
                        optionsEditor
                    case .embed:
                        // The partial's target — a picker, never a hand-typed
                        // name. Expanded at insertion; its blanks join the
                        // fill flow.
                        LabeledPicker(label: "Template", selection: $embedRef) {
                            ForEach(embeddableTemplates, id: \.self) { Text($0).tag($0) }
                        }
                        Text("Inserted messages splice this template's content here. Its blanks are asked along with this template's.")
                            .font(.caption).foregroundStyle(.secondary)
                            .padding(.leading, Self.labelWidth + 12)
                    case .date:
                        // Format choice with live examples (ruled 2026-07-30 —
                        // date+time variants included).
                        LabeledPicker(label: "Format", selection: $dateFormat) {
                            ForEach(TemplateVariables.DateFormat.allCases, id: \.self) { f in
                                Text(f.label).tag(f)
                            }
                        }
                        Text("A date picker is offered when the template is used.")
                            .font(.caption).foregroundStyle(.secondary)
                            .padding(.leading, Self.labelWidth + 12)
                    }
                }
                .padding(14)
            }
            Divider()
            HStack {
                Spacer()
                Button("Cancel") { onCancel() }
                    .keyboardShortcut(.cancelAction)
                Button("Apply") { apply() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!applicable)
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear { seed() }
    }

    // MARK: - The choice-option list

    /// One boxed input row per option: grip + field + hover-revealed remove,
    /// draggable with the sidebar's placeholder-gap reorder (C19: never a
    /// position-less drag).
    private var optionsEditor: some View {
        HStack(alignment: .top, spacing: 12) {
            Text("Options").foregroundStyle(.secondary)
                .frame(width: Self.labelWidth, alignment: .leading)
                .padding(.top, 5)
            VStack(spacing: 4) {
                ForEach(options.indices, id: \.self) { idx in
                    OptionRow(
                        prompt: "Option \(idx + 1)",
                        text: Binding(
                            get: { idx < options.count ? options[idx] : "" },
                            set: { if idx < options.count { options[idx] = $0 } }),
                        removable: options.count > 1,
                        onRemove: { options.remove(at: idx) })
                        .reorderable(id: "option:\(idx)", container: .tokenOptions, index: idx,
                                     drag: optionDrag,
                                     accepts: { $0.hasPrefix("option:") },
                                     onMove: { id, _, slot in moveOption(id: id, to: slot) })
                }
                Button { options.append("") } label: {
                    Label("Add Option", systemImage: "plus").font(.callout)
                }
                .controlSize(.small)
                // Aligned with the input column (past the 14pt grip + 8
                // spacing), with air above — it's an action on the list, not
                // another row in it.
                .padding(.leading, 22)
                .padding(.top, 6)
                // The tail target: dragging below the last row shows the
                // placeholder gap HERE and lands the option at the end.
                .frame(maxWidth: .infinity, alignment: .leading)
                .reorderTailTarget(container: .tokenOptions, index: options.count,
                                   drag: optionDrag,
                                   accepts: { $0.hasPrefix("option:") },
                                   onMove: { id, _, slot in moveOption(id: id, to: slot) })
            }
        }
    }

    private func moveOption(id: String, to slot: Int) {
        guard let from = Int(id.dropFirst("option:".count)), from < options.count else { return }
        let value = options.remove(at: from)
        options.insert(value, at: from < slot ? slot - 1 : slot)
    }

    // MARK: - Validation / seed / apply

    private var applicable: Bool {
        if kind == .embed { return !embedRef.isEmpty }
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
        case .date(let format):
            kind = .date
            dateFormat = format
        case .embed(let ref):
            kind = .embed
            embedRef = embeddableTemplates.first {
                $0.caseInsensitiveCompare(ref) == .orderedSame
            } ?? ref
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
            field = .init(name: trimmedName, kind: .date(dateFormat))
        case .embed:
            field = .init(name: embedRef, kind: .embed(embedRef))
        case .choice:
            let cleaned = options.map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && !$0.contains("|") && !$0.contains("{") && !$0.contains("}") }
            field = .init(name: trimmedName, kind: .choice(cleaned))
        }
        onApply(field)
    }
}

/// One option row: drag grip, a BOXED left-aligned input (the LabeledField
/// box vocabulary — these are content values, not label:value settings rows,
/// so the text sits left), and a hover-revealed remove with reserved space
/// (DESIGN.md interactive-row rules).
private struct OptionRow: View {
    let prompt: String
    @Binding var text: String
    let removable: Bool
    let onRemove: () -> Void

    @FocusState private var focused: Bool
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "line.3.horizontal")
                .font(.caption).foregroundStyle(.tertiary)
                .frame(width: 14)   // fixed grip column — Add Option aligns to the fields
                .help("Drag to reorder")
                // The grab affordance: open hand over the grip (re-asserted
                // per move — the neighboring field's I-beam wins otherwise).
                .onContinuousHover { phase in
                    if case .active = phase { NSCursor.openHand.set() } else { NSCursor.arrow.set() }
                }
            TextField(prompt, text: $text)
                .textFieldStyle(.plain)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: Theme.controlRadius)
                    .fill(Color.secondary.opacity(focused ? 0.14 : 0.08)))
                .focused($focused)
            HoverIconButton(size: CGSize(width: 18, height: 18), action: onRemove) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .help("Remove option")
            .opacity(hovering && removable ? 1 : 0)          // hover-revealed,
            .allowsHitTesting(hovering && removable)         // space reserved
        }
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}
