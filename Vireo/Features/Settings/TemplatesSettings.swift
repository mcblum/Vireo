import SwiftUI

/// Settings ▸ Templates (0.0.55) — the compose-template library. A clone of
/// the Signatures pane by design (DESIGN.md's library-of-rich-bodies pattern):
/// master-detail, HoverRow list left, the COMPOSE editor stack right, edits
/// live-apply through AppState's debounced autosave — no OK/Save. Templates
/// insert in the composer via the slash menu ("/" + the template's name).
///
/// 0.0.55 second wave (Matt's rulings): ONE level of folders (collapsible
/// groups, Move to Folder via the row menu), an optional per-template SUBJECT
/// (fills an empty subject at insertion), and {{variable}} support — see
/// TemplateVariables for the grammar.
struct TemplatesSettings: View {
    @EnvironmentObject var state: AppState
    @State private var selectedID: UUID?
    @State private var renamingID: UUID?
    @State private var renameText = ""
    @State private var deleting: Template?
    @State private var newFolderForID: UUID?
    @State private var creatingEmptyFolder = false
    @State private var newFolderText = ""
    @State private var renamingFolder: String?
    @State private var renameFolderText = ""
    @State private var deletingFolder: String?
    /// Session-collapsed folders (names). Session-only on purpose — a
    /// template library rarely outgrows one screen.
    @State private var collapsed: Set<String> = []
    /// The list's OWN drag state (never the sidebar's — one live drag per
    /// instance) + the drop-into ring's active folder.
    @StateObject private var listDrag = SidebarDragState()
    @State private var folderRingActive: String?

    private var selected: Template? { state.templates.first { $0.id == selectedID } }

    var body: some View {
        Group {
            if state.templates.isEmpty {
                ContentUnavailableView {
                    Label("No templates yet", systemImage: "doc.text")
                } description: {
                    Text("A template is a reusable message body. In the composer, type \u{201C}/\u{201D} and the template's name to insert it at the cursor. Use {{to.first}}, {{my.name}}, {{date}} — or any {{blank}} of your own, which asks to be filled in when the template is used.")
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

    // MARK: - Left: the template list, grouped by folder

    private var list: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 2) {
                    // Top-level templates first, then folders in display
                    // order — the one-level ruling: no nesting, ever. Fully
                    // drag-reorderable with the sidebar's placeholder-gap
                    // machinery (own drag-state instance): reorder templates,
                    // reorder folders, drop a template ONTO a folder header
                    // (ring) or into its expanded rows.
                    let topLevel = state.templates.filter { $0.folder == nil }
                    ForEach(Array(topLevel.enumerated()), id: \.element.id) { i, template in
                        row(template)
                            .reorderable(id: "template:\(template.id.uuidString)",
                                         container: .templates(nil), index: i,
                                         drag: listDrag,
                                         accepts: { $0.hasPrefix("template:") },
                                         onMove: handleTemplateMove)
                    }
                    Color.clear.frame(height: 2)
                        .reorderTailTarget(container: .templates(nil), index: topLevel.count,
                                           drag: listDrag,
                                           accepts: { $0.hasPrefix("template:") },
                                           onMove: handleTemplateMove)
                    ForEach(Array(state.templateFolders.enumerated()), id: \.element) { fi, folder in
                        folderHeader(folder, index: fi)
                        if !collapsed.contains(folder) {
                            let members = state.templates.filter { $0.folder == folder }
                            ForEach(Array(members.enumerated()), id: \.element.id) { i, template in
                                row(template)
                                    .padding(.leading, 14)
                                    .reorderable(id: "template:\(template.id.uuidString)",
                                                 container: .templates(folder), index: i,
                                                 drag: listDrag,
                                                 accepts: { $0.hasPrefix("template:") },
                                                 onMove: handleTemplateMove)
                            }
                            Color.clear.frame(height: 2)
                                .reorderTailTarget(container: .templates(folder), index: members.count,
                                                   drag: listDrag,
                                                   accepts: { $0.hasPrefix("template:") },
                                                   onMove: handleTemplateMove)
                        }
                    }
                    Color.clear.frame(height: 2)
                        .reorderTailTarget(container: .templateFolders,
                                           index: state.templateFolders.count,
                                           drag: listDrag,
                                           accepts: { $0.hasPrefix("tfolder:") },
                                           onMove: handleFolderMove)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            // Empty-space container menu (row menus win where they exist —
            // DESIGN.md context-menu rule; owner ask 2026-07-31).
            .contextMenu {
                Button("New Template") { addTemplate() }
                Button("New HTML Template") { addHTMLTemplate() }
                Button("New Folder…") { newFolderText = ""; creatingEmptyFolder = true }
            }
            Divider()
            HStack {
                Button { importTemplatePanel() } label: {
                    Label("Import…", systemImage: "square.and.arrow.down").font(.callout)
                }
                .controlSize(.small)
                Spacer()
                Menu {
                    Button("New Template") { addTemplate() }
                    // The designed-email escape hatch (0.0.81): raw markup,
                    // edited as source beside a live preview, inserted as the
                    // whole body rather than spliced at the caret.
                    Button("New HTML Template") { addHTMLTemplate() }
                } label: {
                    Label("New Template", systemImage: "plus")
                } primaryAction: {
                    addTemplate()
                }
                .menuStyle(.button)
                .fixedSize()
            }
            .padding(.horizontal, 12).padding(.vertical, 10)
        }
        // Folder alerts live on the LIST node — the pane root already carries
        // the template rename/delete pair (one presenter per node).
        .alert("New Folder", isPresented: Binding(
            get: { newFolderForID != nil || creatingEmptyFolder },
            set: { if !$0 { newFolderForID = nil; creatingEmptyFolder = false; newFolderText = "" } }
        )) {
            TextField("Name", text: $newFolderText)
            Button("Create") {
                if let id = newFolderForID {
                    state.moveTemplate(id, toFolder: newFolderText)   // move-into flow
                } else {
                    state.createTemplateFolder(newFolderText)         // empty folder (container menu)
                }
                newFolderForID = nil; creatingEmptyFolder = false; newFolderText = ""
            }
            Button("Cancel", role: .cancel) {
                newFolderForID = nil; creatingEmptyFolder = false; newFolderText = ""
            }
        }
        .modifier(TemplateFolderAlerts(state: state,
                                       renamingFolder: $renamingFolder,
                                       renameFolderText: $renameFolderText,
                                       deletingFolder: $deletingFolder))
    }

    private func folderHeader(_ folder: String, index: Int) -> some View {
        HoverRow(onTap: {
            if collapsed.contains(folder) { collapsed.remove(folder) } else { collapsed.insert(folder) }
        }) {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .rotationEffect(.degrees(collapsed.contains(folder) ? 0 : 90))
                    .foregroundStyle(.secondary)
                Image(systemName: "folder").font(.caption).foregroundStyle(.secondary)
                Text(folder).font(.callout.weight(.medium)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.tail)
            }
        }
        .contextMenu {
            Button("Rename Folder…") { renameFolderText = folder; renamingFolder = folder }
            Button("Delete Folder…") { deletingFolder = folder }
        }
        // Folder drag (gap reorder among folders) + the drop-INTO ring for
        // template drags — the sidebar's dual-role header pattern.
        .modifier(ReorderGapVisuals(id: "tfolder:\(folder)", container: .templateFolders,
                                    index: index, drag: listDrag))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.controlRadius)
                .strokeBorder(Theme.accent, lineWidth: 2)
                .background(RoundedRectangle(cornerRadius: Theme.controlRadius)
                    .fill(Theme.accent.opacity(0.12)))
                .opacity(folderRingActive == folder ? 1 : 0)
                .allowsHitTesting(false))
        .onDrop(of: [.text], delegate: TemplateFolderHeaderDelegate(
            folder: folder, index: index, drag: listDrag,
            ringActive: $folderRingActive,
            onDropTemplateIn: { id in
                handleTemplateMove(id, .templates(folder), Int.max)   // append
                collapsed.remove(folder)                              // show the landing
            },
            onMoveFolder: handleFolderMove))
    }

    /// Parse a "template:<uuid>" drag id into a slot-aware move.
    private func handleTemplateMove(_ dragID: String, _ container: DropContainer, _ slot: Int) {
        guard dragID.hasPrefix("template:"),
              let uuid = UUID(uuidString: String(dragID.dropFirst("template:".count))),
              case .templates(let folder) = container else { return }
        state.moveTemplate(uuid, toFolder: folder, atIndex: slot == Int.max ? nil : slot)
    }

    /// Parse a "tfolder:<name>" drag id into a folder-strip reorder.
    private func handleFolderMove(_ dragID: String, _ container: DropContainer, _ slot: Int) {
        guard dragID.hasPrefix("tfolder:"), case .templateFolders = container else { return }
        state.moveTemplateFolder(String(dragID.dropFirst("tfolder:".count)), toIndex: slot)
    }

    private func row(_ template: Template) -> some View {
        HoverRow(selected: template.id == selectedID, onTap: { selectedID = template.id }) {
            Text(template.name)
                .fontWeight(template.id == selectedID ? .semibold : .regular)
                .lineLimit(1).truncationMode(.tail)
        }
        .contextMenu {
            Button("Rename…") { renameText = template.name; renamingID = template.id }
            Button("Export…") { exportTemplate(template) }
            Menu("Move to Folder") {
                if template.folder != nil {
                    Button("Top Level") { state.moveTemplate(template.id, toFolder: nil) }
                }
                ForEach(state.templateFolders.filter { $0 != template.folder }, id: \.self) { folder in
                    Button(folder) { state.moveTemplate(template.id, toFolder: folder) }
                }
                Divider()
                Button("New Folder…") { newFolderText = ""; newFolderForID = template.id }
            }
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

    private func addHTMLTemplate() {
        selectedID = state.addHTMLTemplate().id
    }

    private func addTemplate() {
        selectedID = state.addTemplate().id
    }

    private func delete(_ template: Template) {
        state.deleteTemplate(template.id)
        if selectedID == template.id { selectedID = state.templates.first?.id }
    }

    // MARK: - Import / export (.vireotemplate, ruled 2026-07-30)

    // main-actor I/O: one template (KBs) to the file the user just chose in a modal save panel.
    private func exportTemplate(_ template: Template) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = template.name + ".vireotemplate"
        guard panel.runModal() == .OK, let url = panel.url,
              let data = TemplateShare.exportData(
                  for: template,
                  body: state.templateBody(id: template.id) ?? NSAttributedString())
        else { return }
        try? data.write(to: url)
    }

    // main-actor I/O: the template file(s) the user just picked in a modal open panel (KBs each).
    private func importTemplatePanel() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            guard let data = try? Data(contentsOf: url),
                  let imported = TemplateShare.importTemplate(from: data) else { continue }
            selectedID = state.importTemplate(imported.template, body: imported.body).id
        }
    }
}

/// The folder header's dual drop role, the sidebar's SectionHeaderDropDelegate
/// pattern: a FOLDER drag reorders the folder strip (placeholder-gap UX, same
/// midpoint math), a TEMPLATE drag drops INTO the folder (highlight ring,
/// appended, folder expands to show the landing).
private struct TemplateFolderHeaderDelegate: DropDelegate {
    let folder: String
    let index: Int
    let drag: SidebarDragState
    @Binding var ringActive: String?
    let onDropTemplateIn: (String) -> Void
    let onMoveFolder: (String, DropContainer, Int) -> Void

    private var isFolderDrag: Bool { drag.draggedID?.hasPrefix("tfolder:") == true }
    private var isTemplateDrag: Bool { drag.draggedID?.hasPrefix("template:") == true }

    func validateDrop(info: DropInfo) -> Bool {
        guard info.hasItemsConforming(to: [.text]) else { return false }
        return isFolderDrag || isTemplateDrag
    }

    func dropEntered(info: DropInfo) {
        if isTemplateDrag { ringActive = folder }
    }

    func dropExited(info: DropInfo) {
        if ringActive == folder { ringActive = nil }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        if isFolderDrag {
            // Midpoint slot proposal against the folder strip (the shared
            // proposeRowSlot is private to SidebarDnD — same math inline).
            let mySlot = DropSlot(container: .templateFolders, index: index)
            let gap: CGFloat = drag.gapOpen(at: mySlot) ? SidebarDnD.gapHeight : 0
            let y = info.location.y - gap
            let proposed = DropSlot(container: .templateFolders,
                                    index: y > SidebarDnD.rowHeight / 2 ? index + 1 : index)
            if drag.slot != proposed {
                withAnimation(SidebarDnD.spring) { drag.slot = proposed }
            }
            return DropProposal(operation: .move)
        }
        if isTemplateDrag { return DropProposal(operation: .move) }
        return DropProposal(operation: .forbidden)
    }

    func performDrop(info: DropInfo) -> Bool {
        guard let id = drag.draggedID else { return false }
        ringActive = nil
        if id.hasPrefix("tfolder:") {
            if let slot = drag.slot, slot.container == .templateFolders, !drag.isNoOp(slot) {
                withAnimation(SidebarDnD.spring) { onMoveFolder(id, slot.container, slot.index) }
            }
            drag.end()
            return true
        }
        if id.hasPrefix("template:") {
            withAnimation(SidebarDnD.spring) { onDropTemplateIn(id) }
            drag.end()
            return true
        }
        return false
    }
}

/// Folder rename/delete alerts — their own ViewModifier node (one presenter
/// per view node; the list node already carries New Folder).
private struct TemplateFolderAlerts: ViewModifier {
    let state: AppState
    @Binding var renamingFolder: String?
    @Binding var renameFolderText: String
    @Binding var deletingFolder: String?

    func body(content: Content) -> some View {
        content
            .alert("Rename Folder", isPresented: Binding(
                get: { renamingFolder != nil },
                set: { if !$0 { renamingFolder = nil; renameFolderText = "" } }
            )) {
                TextField("Name", text: $renameFolderText)
                Button("Rename") {
                    if let old = renamingFolder { state.renameTemplateFolder(old, to: renameFolderText) }
                    renamingFolder = nil; renameFolderText = ""
                }
                Button("Cancel", role: .cancel) { renamingFolder = nil; renameFolderText = "" }
            }
            .modifier(TemplateFolderDeleteAlert(state: state, deletingFolder: $deletingFolder))
    }
}

private struct TemplateFolderDeleteAlert: ViewModifier {
    let state: AppState
    @Binding var deletingFolder: String?

    func body(content: Content) -> some View {
        content
            .alert("Delete “\(deletingFolder ?? "")”?", isPresented: Binding(
                get: { deletingFolder != nil },
                set: { if !$0 { deletingFolder = nil } }
            )) {
                Button("Delete Folder") {
                    if let folder = deletingFolder { state.deleteTemplateFolder(folder) }
                    deletingFolder = nil
                }
                Button("Cancel", role: .cancel) { deletingFolder = nil }
            } message: {
                Text("Its templates move to the top level — nothing is deleted.")
            }
    }
}

/// The right-hand editor: subject row + variables menu above the compose
/// stack (the SignatureEditor shape). The slash menu here offers only the
/// BLOCK commands (no template insertion inside the template editor — the
/// provider is composer-only, so recursion can't happen).
private struct TemplateEditor: View {
    @EnvironmentObject var state: AppState
    let template: Template
    @StateObject private var draft: ComposeDraft
    @StateObject private var controller: RichTextController
    @State private var subjectText: String
    @State private var triggerText: String
    @State private var toText: String
    @State private var ccText: String
    @State private var subjectDebounce: Task<Void, Never>?
    /// A clicked (or freshly inserted) token being edited in the builder card.
    @State private var editingToken: EditingToken?
    /// The builder panel's width — drag-resizable (assistant-panel pattern),
    /// persisted across sessions.
    @AppStorage("templateBuilderWidth") private var builderWidth: Double = 280
    private static let builderWidthBounds: ClosedRange<CGFloat> = 240...420
    /// The editor keeps at least this much — the panel yields first.
    private static let editorFloor: CGFloat = 300
    private var clampedBuilderWidth: CGFloat {
        min(max(CGFloat(builderWidth), Self.builderWidthBounds.lowerBound),
            Self.builderWidthBounds.upperBound)
    }
    /// The panel's rendered width: the user's chosen width, capped so the
    /// editor NEVER drops below its floor. No lower clamp — when the window
    /// can't fit floor+panel, the PANEL is what shrinks (the first version's
    /// max(240,…) floor re-created the reader-pane squeeze: below ~540pt the
    /// panel held 240 and the editor got the sliver).
    private func panelWidth(available: CGFloat) -> CGFloat {
        max(0, min(clampedBuilderWidth, available - Self.editorFloor))
    }

    struct EditingToken: Identifiable {
        let id = UUID()
        let range: NSRange
        let field: TemplateVariables.Field
        let rect: CGRect
    }

    init(template: Template, initialBody: NSAttributedString) {
        self.template = template
        // Both StateObjects capture the SAME instance (the .id on the editor
        // recreates both when the selection moves to another template).
        let draft = ComposeDraft(body: initialBody)
        // An HTML template edits markup instead: the same scratch draft in
        // HTML mode, so HTMLSourceEditor works here unchanged.
        if template.isHTML { draft.htmlBody = template.htmlBody ?? "" }
        _draft = StateObject(wrappedValue: draft)
        _controller = StateObject(wrappedValue: RichTextController(draft: draft))
        _subjectText = State(initialValue: template.subject ?? "")
        _triggerText = State(initialValue: template.trigger ?? "")
        _toText = State(initialValue: template.to ?? "")
        _ccText = State(initialValue: template.cc ?? "")
    }

    var body: some View {
        // The builder is a SIBLING panel, never an overlay: a card floating
        // over the NSTextView lost the cursor fight (the text view's tracking
        // kept the I-beam under it — the AssistantPanel lesson, owner ruling
        // 2026-07-30). Opening it compresses the editor; the edited token
        // highlights in the body since the panel no longer anchors at it.
        // GeometryReader caps the panel at what's ACTUALLY available (0.0.37
        // lesson: a fixed-width sibling whose width exceeds the column doesn't
        // compress — the split view shoves content off BOTH window edges).
        GeometryReader { geo in
        HStack(spacing: 0) {
            editorColumn
            if let editing = editingToken {
                Divider()
                TokenBuilderCard(
                    initial: editing.field,
                    embeddableTemplates: state.templates
                        .filter { $0.id != template.id }.map(\.name),
                    onApply: { field in
                        closeBuilder()
                        controller.rewriteToken(in: editing.range,
                                                with: TemplateVariables.tokenString(for: field))
                    },
                    onCancel: { closeBuilder() })
                    .frame(width: panelWidth(available: geo.size.width))
                    // Rebuild the panel when a DIFFERENT token is clicked.
                    .id(editing.id)
                    // Drag-resizable like the assistant panel: the handle
                    // straddles the divider as a zero-layout-width overlay.
                    .overlay(alignment: .leading) {
                        PaneResizeHandle(.width, value: $builderWidth,
                                         bounds: Self.builderWidthBounds)
                            .frame(width: 12)
                            .frame(maxHeight: .infinity)
                            .offset(x: -6.5)
                    }
            }
        }
        // Pin to the measured size and CLIP: children with hard intrinsic
        // minimums (LabeledField's 150pt input, FormatBar) must never paint
        // past the window edge, whatever the compression.
        .frame(width: geo.size.width, alignment: .leading)
        .clipped()
        }
        .onAppear {
            // Click-to-edit: a caret landing inside a token opens the builder.
            controller.tokenEditHandler = { range in
                openBuilder(forTokenAt: range)
            }
        }
        .onReceive(draft.$body.dropFirst()) {
            state.updateTemplateBody(template.id, body: $0)
            // Any body edit invalidates the panel's stored range — close it
            // (Apply already cleared it before rewriting, so this only fires
            // for real typing while the panel is open).
            if editingToken != nil { closeBuilder() }
        }
        .onReceive(draft.$htmlBody.dropFirst().compactMap { $0 }) {
            state.updateTemplateHTML(template.id, html: $0)
        }
        .onChange(of: subjectText) { scheduleMetaSave() }
        .onChange(of: triggerText) { scheduleMetaSave() }
        .onChange(of: toText) { scheduleMetaSave() }
        .onChange(of: ccText) { scheduleMetaSave() }
        .onDisappear {
            subjectDebounce?.cancel()
            saveMeta()
            state.flushTemplateBodySave()
        }
    }

    /// The editor column: subject row, format bar, the compose editor stack.
    /// Flexible width with layout priority — it wins the space fight; the
    /// builder panel yields (the reader-pane rule).
    private var editorColumn: some View {
            VStack(spacing: 0) {
            HStack(spacing: 10) {
                // Height pinned to Theme.toolbarHeight so this row's divider
                // runs CONTINUOUSLY into the builder panel's header divider
                // (they read as one stroke across both columns).
                LabeledField(label: "Subject", text: $subjectText,
                             placeholder: "Optional — fills the subject when it's empty",
                             help: "Inserted with the template when the draft's subject line is still empty. Variables work here too.")
                // The variable vocabulary, one insert away (the Superhuman
                // sidebar's job, menu-sized). Inserts at the caret. The typed
                // blanks are the TextExpander primitive set (ruled 2026-07-30):
                // text, multi-line, choice dropdown, date — filled from the
                // composer's footer flow.
                TriageMenu(systemName: "curlybraces", help: "Insert a variable") {
                    Section("Fills in automatically") {
                        ForEach(TemplateVariables.autoNames, id: \.self) { name in
                            Button("{{\(name)}}") { insertToken(name) }
                        }
                    }
                    Section("Asks when used") {
                        // Each opens the builder on the fresh token — nobody
                        // hand-edits the string syntax.
                        Button("Text blank") { insertToken("Blank", thenEdit: true) }
                        Button("Multi-line blank") { insertToken("Notes:multiline", thenEdit: true) }
                        Button("Choice (dropdown)") { insertToken("Choice:choice:Option 1|Option 2", thenEdit: true) }
                        Button("Date") { insertToken("When:date", thenEdit: true) }
                        Button("Embedded template") {
                            let first = state.templates.first { $0.id != template.id }?.name ?? "Template Name"
                            insertToken("embed:" + first, thenEdit: true)
                        }
                        .disabled(state.templates.count < 2)
                    }
                }
            }
            .padding(.horizontal, 14)
            .frame(height: Theme.toolbarHeight)
            Divider()
            // Second header row (ruled 2026-07-30): the slash-trigger alias
            // and the To/Cc prefill (Mimestream parity — fills only EMPTY
            // recipient fields at insertion).
            HStack(spacing: 10) {
                LabeledField(label: "Trigger", text: $triggerText,
                             placeholder: "/alias",
                             help: "A slash alias: type / plus this word in the composer to match this template regardless of its name.",
                             inputMinWidth: 60)
                    .frame(maxWidth: 180)
                LabeledField(label: "To", text: $toText,
                             placeholder: "Optional, comma-separated",
                             help: "Fills the To field at insertion — only when it's still empty.",
                             inputMinWidth: 70)
                LabeledField(label: "Cc", text: $ccText,
                             placeholder: "Optional",
                             help: "Fills the Cc field at insertion — only when it's still empty.",
                             inputMinWidth: 70)
            }
            .padding(.horizontal, 14).padding(.vertical, 6)
            Divider()
            if template.isHTML {
                // Markup has no format vocabulary and no caret to insert a
                // variable at — the source/preview pair is the whole editor.
                HTMLSourceEditor(draft: draft)
            } else {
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
                EmojiPickerMenu(controller: controller)
                LinkEntryField(controller: controller)
            }
            }
        }
        .frame(maxWidth: .infinity)
        .layoutPriority(1)
    }

    /// Debounced like the body — a per-keystroke saveConfig would rewrite
    /// config.json continuously.
    private func scheduleMetaSave() {
        subjectDebounce?.cancel()
        subjectDebounce = Task {
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
            saveMeta()
        }
    }

    private func saveMeta() {
        state.updateTemplateMeta(template.id, subject: subjectText,
                                 trigger: triggerText, to: toText, cc: ccText)
    }

    private func insertToken(_ inner: String, thenEdit: Bool = false) {
        let token = "{{\(inner)}}"
        controller.insertTemplate(NSAttributedString(string: token,
                                                     attributes: DraftBody.bodyAttributes))
        guard thenEdit, let tv = controller.textView else { return }
        let length = (token as NSString).length
        let location = tv.selectedRange().location - length
        guard location >= 0 else { return }
        openBuilder(forTokenAt: NSRange(location: location, length: length))
    }

    private func openBuilder(forTokenAt range: NSRange) {
        guard let tv = controller.textView,
              NSMaxRange(range) <= (tv.string as NSString).length else { return }
        let token = (tv.string as NSString).substring(with: range)
        guard let field = TemplateVariables.parseTokenString(token) else { return }
        editingToken = EditingToken(range: range, field: field, rect: .zero)
        // The panel isn't anchored at the token — the body shows which one
        // it's about instead.
        controller.highlightTokenRange(range)
    }

    private func closeBuilder() {
        controller.clearTokenHighlight()
        editingToken = nil
    }
}
