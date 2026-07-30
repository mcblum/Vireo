import SwiftUI

/// Settings ▸ Templates (0.0.55) — the compose-template library. A clone of
/// the Signatures pane by design (DESIGN.md's library-of-rich-bodies pattern):
/// master-detail, HoverRow list left, the COMPOSE editor stack right, edits
/// live-apply through AppState's debounced autosave — no OK/Save. Templates
/// insert in the composer via the slash menu ("/" + the template's name).
struct TemplatesSettings: View {
    @EnvironmentObject var state: AppState
    @State private var selectedID: UUID?
    @State private var renamingID: UUID?
    @State private var renameText = ""
    @State private var deleting: Template?

    private var selected: Template? { state.templates.first { $0.id == selectedID } }

    var body: some View {
        Group {
            if state.templates.isEmpty {
                ContentUnavailableView {
                    Label("No templates yet", systemImage: "doc.text")
                } description: {
                    Text("A template is a reusable message body. In the composer, type \u{201C}/\u{201D} and the template's name to insert it at the cursor.")
                } actions: {
                    Button("New Template") { addTemplate() }
                }
            } else {
                HStack(spacing: 0) {
                    list.frame(width: 220)
                    Divider()
                    detail
                }
            }
        }
        .onAppear { if selected == nil { selectedID = state.templates.first?.id } }
        .alert("Rename Template", isPresented: Binding(
            get: { renamingID != nil },
            set: { if !$0 { renamingID = nil; renameText = "" } }
        )) {
            TextField("Name", text: $renameText)
            Button("Rename") {
                if let id = renamingID { state.renameTemplate(id, to: renameText) }
                renamingID = nil; renameText = ""
            }
            Button("Cancel", role: .cancel) { renamingID = nil; renameText = "" }
        }
        .alert("Delete “\(deleting?.name ?? "")”?", isPresented: Binding(
            get: { deleting != nil },
            set: { if !$0 { deleting = nil } }
        )) {
            Button("Delete Template", role: .destructive) {
                if let tpl = deleting { delete(tpl) }
                deleting = nil
            }
            Button("Cancel", role: .cancel) { deleting = nil }
        } message: {
            Text("This can't be undone.")
        }
    }

    // MARK: - Left: the template list

    private var list: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(state.templates) { template in
                        row(template)
                    }
                }
                .padding(8)
            }
            Divider()
            HStack {
                Spacer()
                Button { addTemplate() } label: { Label("New Template", systemImage: "plus") }
            }
            .padding(.horizontal, 12).padding(.vertical, 10)
        }
    }

    private func row(_ template: Template) -> some View {
        HoverRow(selected: template.id == selectedID, onTap: { selectedID = template.id }) {
            Text(template.name)
                .fontWeight(template.id == selectedID ? .semibold : .regular)
                .lineLimit(1).truncationMode(.tail)
        }
        .contextMenu {
            Button("Rename…") { renameText = template.name; renamingID = template.id }
            Button("Delete…", role: .destructive) { deleting = template }
        }
    }

    // MARK: - Right: the editor

    @ViewBuilder private var detail: some View {
        if let selected {
            // .id ties the editor's AppKit text view to the SELECTED template —
            // switching rows rebuilds it around the other body. The body comes
            // from the cache-first accessor, NOT selected.body (stale the
            // moment the user types — the keystroke-invalidation rule).
            TemplateEditor(template: selected,
                           initialBody: state.templateBody(id: selected.id) ?? NSAttributedString())
                .id(selected.id)
        } else {
            VStack(spacing: 6) {
                Text("Select a template").foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - Intents

    private func addTemplate() {
        selectedID = state.addTemplate().id
    }

    private func delete(_ template: Template) {
        state.deleteTemplate(template.id)
        if selectedID == template.id { selectedID = state.templates.first?.id }
    }
}

/// The right-hand editor: the compose stack, minus the To/Cc/Subject chrome —
/// the SignatureEditor shape exactly. The slash menu here offers only the
/// BLOCK commands (no template insertion inside the template editor — the
/// provider is composer-only, so recursion can't happen).
private struct TemplateEditor: View {
    @EnvironmentObject var state: AppState
    let template: Template
    @StateObject private var draft: ComposeDraft
    @StateObject private var controller: RichTextController

    init(template: Template, initialBody: NSAttributedString) {
        self.template = template
        // Both StateObjects capture the SAME instance (the .id on the editor
        // recreates both when the selection moves to another template).
        let draft = ComposeDraft(body: initialBody)
        _draft = StateObject(wrappedValue: draft)
        _controller = StateObject(wrappedValue: RichTextController(draft: draft))
    }

    var body: some View {
        VStack(spacing: 0) {
            FormatBar(controller: controller)
            Divider()
            ZStack(alignment: .topLeading) {
                RichTextView(
                    controller: controller,
                    attachBandHeight: 0,   // no attachments here — the whole area is body
                    onInlineImage: { data, mime in controller.insertImage(data: data, mimeType: mime) })
                if draft.body.length == 0 && controller.activeBlock == .body {
                    Text("Write your template…")
                        .foregroundStyle(.tertiary).font(Theme.body)
                        .padding(.horizontal, 25).padding(.vertical, 18)
                        .allowsHitTesting(false)
                }
                SlashCommandMenu(controller: controller)
                LinkEntryField(controller: controller)
            }
        }
        .onReceive(draft.$body.dropFirst()) { state.updateTemplateBody(template.id, body: $0) }
        .onDisappear { state.flushTemplateBodySave() }
    }
}
