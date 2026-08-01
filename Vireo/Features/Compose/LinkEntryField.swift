import SwiftUI

/// The ⌘K link entry, drawn over the editor at the selection. Submit links the
/// captured range (or inserts the URL when nothing was selected); Esc dismisses.
struct LinkEntryField: View {
    @ObservedObject var controller: RichTextController
    @State private var url = ""

    var body: some View {
        if controller.linkEntryVisible, let rect = controller.linkEntryRect {
            HStack(spacing: 8) {
                Image(systemName: "link").font(.caption).foregroundStyle(.secondary)
                // AppKit-backed: takes first responder deterministically on appear.
                // A SwiftUI TextField + FocusState raced the editor's NSTextView and
                // could lose — ⌘V then pasted into the previously-focused field.
                AutoFocusTextField(placeholder: "https://…", text: $url,
                                   onSubmit: submit,
                                   onCancel: { controller.dismissLinkEntry() })
                    .frame(width: 210)
                Button("Add", action: submit)
                    .controlSize(.small)
                    .disabled(url.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(.horizontal, 11).padding(.vertical, 8)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Theme.radius))
            .overlay(RoundedRectangle(cornerRadius: Theme.radius).strokeBorder(Color.secondary.opacity(0.18)))
            .shadow(color: .black.opacity(0.18), radius: 14, y: 5)
            .offset(x: rect.minX, y: rect.maxY + 6)
            .onExitCommand { controller.dismissLinkEntry() }   // Esc (fallback path)
            .onAppear { url = "" }
        }
    }

    private func submit() {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { controller.dismissLinkEntry(); return }
        controller.commitLinkEntry(trimmed)
        url = ""
    }
}
