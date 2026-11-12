import SwiftUI

/// Settings ▸ Signatures — the signature library. Master-detail: a scrollable
/// list of signatures on the left (HoverRow rows, selection = grey fill +
/// semibold per DESIGN.md rule 4), and the COMPOSE editor stack on the right
/// editing the selection — same RichTextView/RichTextController/FormatBar as
/// the composer, so a signature is written with exactly the vocabulary it will
/// render with. Edits live-apply (debounced autosave via AppState) — no
/// OK/Save button, the NestIconPicker precedent.
struct SignaturesSettings: View {
    @EnvironmentObject var state: AppState
    @State private var selectedID: UUID?
    @State private var renamingID: UUID?
    @State private var renameText = ""
    @State private var deleting: Signature?

    private var selected: Signature? { state.signatures.first { $0.id == selectedID } }

    var body: some View {
        Group {
            if state.signatures.isEmpty {
                ContentUnavailableView {
                    Label("No signatures yet", systemImage: "signature")
                } description: {
                    Text("A signature is inserted below your text on new messages, replies, and forwards. Create one here, then assign it on the Accounts tab.")
                } actions: {
                    Button("New Signature") { addSignature() }
                }
            } else {
                HStack(spacing: 0) {
                    list.frame(width: 220)
                    Divider()
                    detail
                }
            }
        }
        .onAppear { if selected == nil { selectedID = state.signatures.first?.id } }
        .alert("Rename Signature", isPresented: Binding(
            get: { renamingID != nil },
            set: { if !$0 { renamingID = nil; renameText = "" } }
        )) {
            TextField("Name", text: $renameText)
            Button("Rename") {
                if let id = renamingID { state.renameSignature(id, to: renameText) }
                renamingID = nil; renameText = ""
            }
            Button("Cancel", role: .cancel) { renamingID = nil; renameText = "" }
        }
        .alert("Delete “\(deleting?.name ?? "")”?", isPresented: Binding(
            get: { deleting != nil },
            set: { if !$0 { deleting = nil } }
        )) {
            Button("Delete Signature", role: .destructive) {
                if let sig = deleting { delete(sig) }
                deleting = nil
            }
            Button("Cancel", role: .cancel) { deleting = nil }
        } message: {
            Text(deleteMessage)
        }
    }

    // MARK: - Left: the signature list

    private var list: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(state.signatures) { signature in
                        row(signature)
                    }
                }
                .padding(8)
            }
            Divider()
            HStack {
                Spacer()
                Button { addSignature() } label: { Label("New Signature", systemImage: "plus") }
            }
            .padding(.horizontal, 12).padding(.vertical, 10)
        }
    }

    private func row(_ signature: Signature) -> some View {
        HoverRow(selected: signature.id == selectedID, onTap: { selectedID = signature.id }) {
            Text(signature.name)
                .fontWeight(signature.id == selectedID ? .semibold : .regular)
                .lineLimit(1).truncationMode(.tail)
        }
        .contextMenu {
            Button("Rename…") { renameText = signature.name; renamingID = signature.id }
            Button("Delete…", role: .destructive) { deleting = signature }
        }
    }

    // MARK: - Right: the editor

    @ViewBuilder private var detail: some View {
        if let selected {
            // .id ties the editor's AppKit text view to the SELECTED signature —
            // switching rows rebuilds it around the other body. The body comes
            // from the cache-first accessor, NOT selected.body: live edits never
            // flow back into the @Published array (keystroke-invalidation rule),
            // so the array copy is stale the moment the user types.
            SignatureEditor(signature: selected,
                            initialBody: state.signatureBody(id: selected.id) ?? NSAttributedString())
                .id(selected.id)
        } else {
            VStack(spacing: 6) {
                Text("Select a signature").foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - Intents

    private func addSignature() {
        selectedID = state.addSignature().id
    }

    private func delete(_ signature: Signature) {
        state.deleteSignature(signature.id)
        if selectedID == signature.id { selectedID = state.signatures.first?.id }
    }

    /// The confirm copy says up front that referencing accounts fall back to
    /// None (DESIGN.md: destructive actions explain their blast radius).
    private var deleteMessage: String {
        let count = state.accounts.filter { $0.signatureID == deleting?.id }.count
        let base = "This can't be undone."
        switch count {
        case 0:  return base
        case 1:  return "1 account uses this signature — it will be set to None. " + base
        default: return "\(count) accounts use this signature — they will be set to None. " + base
        }
    }
}

/// The right-hand editor: the compose stack, minus the To/Cc/Subject chrome.
/// A throwaway ComposeDraft carries the body so RichTextView /
/// RichTextController / FormatBar — plus the slash menu, markdown shortcuts,
/// and ⌘K link entry — work here completely unchanged. Every text change
/// publishes through the draft into AppState's debounced autosave.
private struct SignatureEditor: View {
    @EnvironmentObject var state: AppState
    let signature: Signature
    @StateObject private var draft: ComposeDraft
    @StateObject private var controller: RichTextController

    init(signature: Signature, initialBody: NSAttributedString) {
        self.signature = signature
        // Both StateObjects capture the SAME instance, so the controller edits
        // the draft this view observes (the .id on the editor recreates both
        // when the selection moves to another signature).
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
                // Same empty-body placeholder rule as ComposeView: only while no
                // block style is active, so it never overlaps a styled caret.
                if draft.body.length == 0 && controller.activeBlock == .body {
                    Text("Write your signature…")
                        .foregroundStyle(.tertiary).font(Theme.body)
                        .padding(.horizontal, 25).padding(.vertical, 18)
                        .allowsHitTesting(false)
                }
                SlashCommandMenu(controller: controller)
                EmojiPickerMenu(controller: controller)
                LinkEntryField(controller: controller)
            }
        }
        .onReceive(draft.$body.dropFirst()) { state.updateSignatureBody(signature.id, body: $0) }
        .onDisappear { state.flushSignatureBodySave() }
    }
}
