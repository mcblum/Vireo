import SwiftUI

/// The fill-in request a template with unresolved variables raises at
/// insertion (0.0.55, Matt's ruling: Typeform-spirit form, Mimestream
/// parity). Carries everything needed to render + insert once values land.
struct TemplateFillRequest: Identifiable {
    let id = UUID()
    let templateName: String
    /// Field names in document order (subject's tokens first), deduped.
    let fields: [String]
    /// Auto values already resolved (to.first, my.name, date, …) — merged
    /// under the user's entries at render time.
    let auto: [String: String]
    /// Applies the merged values (render + insert + subject fill).
    let apply: ([String: String]) -> Void
}

/// A compact keyboard-driven form: fields in order, Return advances, Return
/// on the last field inserts, Esc cancels the whole insertion. A field left
/// EMPTY keeps its {{token}} literal in the body — visible, and caught again
/// by the send-time placeholder warning.
struct TemplateFillSheet: View {
    let request: TemplateFillRequest
    let dismiss: () -> Void

    @State private var values: [String] = []
    @FocusState private var focusedIndex: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text(request.templateName).font(.headline)
                Text("Fill in the template's blanks — an empty field keeps its placeholder.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            VStack(spacing: 8) {
                // LabeledField's visual spec (label-left secondary, boxed
                // right-side input) hand-built here because the Return-
                // advances-to-next-field chain needs an EXTERNAL FocusState,
                // which the shared component deliberately doesn't expose
                // (its focus is self-contained for Settings forms). Same
                // tokens, same layout — only the focus plumbing differs.
                ForEach(Array(request.fields.enumerated()), id: \.offset) { idx, name in
                    HStack(spacing: 12) {
                        Text(name).foregroundStyle(.secondary)
                            .frame(width: 110, alignment: .leading)
                            .lineLimit(1).truncationMode(.tail)
                        TextField("", text: Binding(
                            get: { idx < values.count ? values[idx] : "" },
                            set: { if idx < values.count { values[idx] = $0 } }
                        ))
                        .textFieldStyle(.plain)
                        .multilineTextAlignment(.trailing)
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: Theme.controlRadius)
                            .fill(Color.secondary.opacity(focusedIndex == idx ? 0.14 : 0.08)))
                        .focused($focusedIndex, equals: idx)
                        .onSubmit {
                            if idx + 1 < request.fields.count {
                                focusedIndex = idx + 1
                            } else {
                                insert()
                            }
                        }
                    }
                }
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Insert") { insert() }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(18)
        .frame(width: 360)
        .onAppear {
            values = Array(repeating: "", count: request.fields.count)
            focusedIndex = 0
        }
    }

    private func insert() {
        var merged = request.auto
        for (idx, name) in request.fields.enumerated() where idx < values.count {
            let v = values[idx].trimmingCharacters(in: .whitespaces)
            if !v.isEmpty { merged[name] = v }
        }
        request.apply(merged)
        dismiss()
    }
}
