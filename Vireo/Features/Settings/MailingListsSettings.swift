import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// Settings ▸ Mailing Lists (0.0.69) — the list library. A clone of the
/// Templates pane by design (Matt's parity ruling 2026-08-27): master-detail,
/// HoverRow list left grouped into ONE level of folders (collapsible,
/// drag-reorderable with the sidebar's placeholder-gap machinery, Move to
/// Folder via the row menu), the selected list's members on the right with
/// CSV import, contact autocomplete, and a hand-add field. Edits apply
/// immediately through MailingListStore (its own SQLite — no OK/Save).
struct MailingListsSettings: View {
    @ObservedObject var store: MailingListStore
    @State private var selectedID: UUID?
    @State private var renamingID: UUID?
    @State private var renameText = ""
    @State private var deleting: MailingList?
    /// "Move to Folder ▸ New Folder…" — which list is waiting on the name;
    /// `creatingEmptyFolder` is the container menu's list-less flow.
    @State private var newFolderForID: UUID?
    @State private var creatingEmptyFolder = false
    @State private var newFolderText = ""
    @State private var renamingFolder: String?
    @State private var renameFolderText = ""
    @State private var deletingFolder: String?
    /// Session-collapsed folders (names) — session-only on purpose, the
    /// Templates-pane precedent.
    @State private var collapsed: Set<String> = []
    /// The list's OWN drag state (never the sidebar's — one live drag per
    /// instance) + the drop-into ring's active folder.
    @StateObject private var listDrag = SidebarDragState()
    @State private var folderRingActive: String?
    /// A parsed CSV awaiting column confirmation (the mapping sheet).
    @State private var importRequest: ImportRequest?
    /// "Added 14, updated 2 — 3 rows skipped" after an import lands.
    @State private var importSummary: String?

    struct ImportRequest: Identifiable {
        let id = UUID()
        var plan: MailingListImport.Plan
        var fileName: String
        /// nil = create a new list named after the file.
        var targetListID: UUID?
    }

    private var selected: MailingList? { store.lists.first { $0.id == selectedID } }

    var body: some View {
        Group {
            if store.lists.isEmpty {
                ContentUnavailableView {
                    Label("No mailing lists yet", systemImage: "person.3")
                } description: {
                    Text("A mailing list is a named group of addresses \u{2014} type its name in To, Cc, or Bcc and one chip stands for everyone in it. Import a CSV of contacts, or start an empty list and add people from any address chip's right-click menu.")
                } actions: {
                    Button("Import CSV\u{2026}") { importCSV(into: nil) }
                    Button("New List") { addList() }
                }
            } else {
                HStack(spacing: 0) {
                    list.frame(width: 220)
                    Divider()
                    detail
                }
            }
        }
        .onAppear { if selected == nil { selectedID = store.lists.first?.id } }
        .sheet(item: $importRequest) { request in
            MailingListImportSheet(request: request) { members, skippedCount in
                applyImport(request, members: members, skippedCount: skippedCount)
            }
        }
        .alert("Import finished", isPresented: Binding(
            get: { importSummary != nil },
            set: { if !$0 { importSummary = nil } }
        )) {
            Button("OK") { importSummary = nil }
        } message: {
            Text(importSummary ?? "")
        }
        .alert("Rename List", isPresented: Binding(
            get: { renamingID != nil },
            set: { if !$0 { renamingID = nil; renameText = "" } }
        )) {
            TextField("Name", text: $renameText)
            Button("Rename") {
                if let id = renamingID { store.rename(id, to: renameText) }
                renamingID = nil; renameText = ""
            }
            Button("Cancel", role: .cancel) { renamingID = nil; renameText = "" }
        }
        .alert("Delete \u{201C}\(deleting?.name ?? "")\u{201D}?", isPresented: Binding(
            get: { deleting != nil },
            set: { if !$0 { deleting = nil } }
        )) {
            Button("Delete List", role: .destructive) {
                if let list = deleting { delete(list) }
                deleting = nil
            }
            Button("Cancel", role: .cancel) { deleting = nil }
        } message: {
            // Blast radius up front (DESIGN.md): drafts hold refs, not copies.
            Text("Any draft or scheduled send still carrying its chip won\u{2019}t send until the chip is removed. This can\u{2019}t be undone.")
        }
    }

    // MARK: - Left: the lists, grouped by folder (the Templates-pane machinery)

    private var list: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 2) {
                    // Top-level lists first, then folders in strip order — the
                    // one-level ruling: no nesting, ever. Fully drag-
                    // reorderable with the sidebar's placeholder-gap machinery
                    // (own drag-state instance): reorder lists, reorder
                    // folders, drop a list ONTO a folder header (ring) or into
                    // its expanded rows.
                    let topLevel = store.lists.filter { $0.folder == nil }
                    ForEach(Array(topLevel.enumerated()), id: \.element.id) { i, list in
                        row(list)
                            .reorderable(id: "mlist:\(list.id.uuidString)",
                                         container: .mailingLists(nil), index: i,
                                         drag: listDrag,
                                         accepts: { $0.hasPrefix("mlist:") },
                                         onMove: handleListMove)
                    }
                    Color.clear.frame(height: 2)
                        .reorderTailTarget(container: .mailingLists(nil), index: topLevel.count,
                                           drag: listDrag,
                                           accepts: { $0.hasPrefix("mlist:") },
                                           onMove: handleListMove)
                    ForEach(Array(store.folders.enumerated()), id: \.element) { fi, folder in
                        folderHeader(folder, index: fi)
                        if !collapsed.contains(folder) {
                            let members = store.lists.filter { $0.folder == folder }
                            ForEach(Array(members.enumerated()), id: \.element.id) { i, list in
                                row(list)
                                    .padding(.leading, 14)
                                    .reorderable(id: "mlist:\(list.id.uuidString)",
                                                 container: .mailingLists(folder), index: i,
                                                 drag: listDrag,
                                                 accepts: { $0.hasPrefix("mlist:") },
                                                 onMove: handleListMove)
                            }
                            Color.clear.frame(height: 2)
                                .reorderTailTarget(container: .mailingLists(folder), index: members.count,
                                                   drag: listDrag,
                                                   accepts: { $0.hasPrefix("mlist:") },
                                                   onMove: handleListMove)
                        }
                    }
                    Color.clear.frame(height: 2)
                        .reorderTailTarget(container: .mailingListFolders,
                                           index: store.folders.count,
                                           drag: listDrag,
                                           accepts: { $0.hasPrefix("mlfolder:") },
                                           onMove: handleFolderMove)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            // Empty-space container menu (row menus win where they exist —
            // DESIGN.md context-menu rule; the Templates-pane precedent).
            .contextMenu {
                Button("New List") { addList() }
                Button("New Folder\u{2026}") { newFolderText = ""; creatingEmptyFolder = true }
            }
            Divider()
            HStack {
                Button { importCSV(into: selected?.id) } label: {
                    Label("Import\u{2026}", systemImage: "square.and.arrow.down").font(.callout)
                }
                .controlSize(.small)
                .help("Import a CSV into the selected list.")
                Spacer()
                Button { addList() } label: { Label("New List", systemImage: "plus") }
            }
            .padding(.horizontal, 12).padding(.vertical, 10)
        }
        // Folder alerts live on the LIST node — the pane root already carries
        // the list rename/delete pair (one presenter per node).
        .alert("New Folder", isPresented: Binding(
            get: { newFolderForID != nil || creatingEmptyFolder },
            set: { if !$0 { newFolderForID = nil; creatingEmptyFolder = false; newFolderText = "" } }
        )) {
            TextField("Name", text: $newFolderText)
            Button("Create") {
                if let id = newFolderForID {
                    store.moveList(id, toFolder: newFolderText)   // move-into flow
                } else {
                    store.createFolder(newFolderText)             // empty folder (container menu)
                }
                newFolderForID = nil; creatingEmptyFolder = false; newFolderText = ""
            }
            Button("Cancel", role: .cancel) {
                newFolderForID = nil; creatingEmptyFolder = false; newFolderText = ""
            }
        }
        .modifier(MailingFolderAlerts(store: store,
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
                Spacer(minLength: 0)
                Text("\(store.lists.filter { $0.folder == folder }.count)")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .contextMenu {
            Button("Rename Folder\u{2026}") { renameFolderText = folder; renamingFolder = folder }
            Button("New Folder\u{2026}") { newFolderText = ""; creatingEmptyFolder = true }
            Button("Delete Folder\u{2026}") { deletingFolder = folder }
        }
        // Folder drag (gap reorder among folders) + the drop-INTO ring for
        // list drags — the sidebar's dual-role header pattern.
        .modifier(ReorderGapVisuals(id: "mlfolder:\(folder)", container: .mailingListFolders,
                                    index: index, drag: listDrag))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.controlRadius)
                .strokeBorder(Theme.accent, lineWidth: 2)
                .background(RoundedRectangle(cornerRadius: Theme.controlRadius)
                    .fill(Theme.accent.opacity(0.12)))
                .opacity(folderRingActive == folder ? 1 : 0)
                .allowsHitTesting(false))
        .onDrop(of: [.text], delegate: MailingFolderHeaderDelegate(
            folder: folder, index: index, drag: listDrag,
            ringActive: $folderRingActive,
            onDropListIn: { id in
                handleListMove(id, .mailingLists(folder), Int.max)   // append
                collapsed.remove(folder)                             // show the landing
            },
            onMoveFolder: handleFolderMove))
    }

    /// Parse an "mlist:<uuid>" drag id into a slot-aware move.
    private func handleListMove(_ dragID: String, _ container: DropContainer, _ slot: Int) {
        guard dragID.hasPrefix("mlist:"),
              let uuid = UUID(uuidString: String(dragID.dropFirst("mlist:".count))),
              case .mailingLists(let folder) = container else { return }
        store.moveList(uuid, toFolder: folder, atIndex: slot == Int.max ? nil : slot)
    }

    /// Parse an "mlfolder:<name>" drag id into a folder-strip reorder.
    private func handleFolderMove(_ dragID: String, _ container: DropContainer, _ slot: Int) {
        guard dragID.hasPrefix("mlfolder:"), case .mailingListFolders = container else { return }
        store.moveFolder(String(dragID.dropFirst("mlfolder:".count)), toIndex: slot)
    }

    private func row(_ list: MailingList) -> some View {
        HoverRow(selected: list.id == selectedID, onTap: { selectedID = list.id }) {
            HStack(spacing: 6) {
                Text(list.name)
                    .fontWeight(list.id == selectedID ? .semibold : .regular)
                    .lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 0)
                Text("\(list.members.count)")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .contextMenu {
            Button("Rename\u{2026}") { renameText = list.name; renamingID = list.id }
            Menu("Move to Folder") {
                if list.folder != nil {
                    Button("Top Level") { store.moveList(list.id, toFolder: nil) }
                }
                ForEach(store.folders.filter { $0 != list.folder }, id: \.self) { folder in
                    Button(folder) { store.moveList(list.id, toFolder: folder) }
                }
                Divider()
                Button("New Folder\u{2026}") { newFolderText = ""; newFolderForID = list.id }
            }
            Button("New Folder\u{2026}") { newFolderText = ""; creatingEmptyFolder = true }
            Button("Delete\u{2026}", role: .destructive) { deleting = list }
        }
    }

    // MARK: - Right: the members

    @ViewBuilder private var detail: some View {
        if let selected {
            MailingListDetail(store: store, list: selected,
                              onImport: { importCSV(into: selected.id) })
                .id(selected.id)
        } else {
            Text("Select a list").foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - Intents

    private func addList() {
        selectedID = store.create(name: "New List").id
    }

    private func delete(_ list: MailingList) {
        store.delete(list.id)
        if selectedID == list.id { selectedID = store.lists.first?.id }
    }

    /// Contact suggestions for the member-add field: the composer's fuzzy
    /// matcher over the harvested contacts, minus people already on the list.
    /// Pure — the over-fetch (limit + existing) keeps the visible count at
    /// `limit` even when the top matches are all members already.
    static func memberSuggestions(_ query: String, contacts: [Contact],
                                  existing: [EmailAddress], limit: Int = 5) -> [Contact] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return [] }
        let taken = Set(existing.map { $0.address.lowercased() })
        return Array(ContactMatcher(contacts: contacts).match(q, limit: limit + existing.count)
            .filter { !taken.contains($0.address.lowercased()) }
            .prefix(limit))
    }

    private func importCSV(into listID: UUID?) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.commaSeparatedText, .plainText]
        // begin(), NOT runModal(): runModal parks the main thread inside the
        // remote panel service's handshake (beginServicePanel → semaphore),
        // and on 2026-08-27 that handshake wedged — the whole app froze on
        // this click (sampled live; a concurrent XCTest host instance of the
        // same bundle was running). begin() keeps the run loop serving while
        // the panel service comes up, so a slow service can't freeze Vireo.
        panel.begin { response in
            guard response == .OK, let url = panel.urls.first else { return }
            // main-actor I/O: the CSV the user just picked in the open panel — a roster, KBs.
            guard let text = try? String(contentsOf: url, encoding: .utf8),
                  let plan = MailingListImport.plan(from: text) else {
                importSummary = "Couldn\u{2019}t read \u{201C}\(url.lastPathComponent)\u{201D} as a CSV."
                return
            }
            importRequest = ImportRequest(plan: plan,
                                          fileName: url.deletingPathExtension().lastPathComponent,
                                          targetListID: listID)
        }
    }

    private func applyImport(_ request: ImportRequest,
                             members: [EmailAddress], skippedCount: Int) {
        let targetID: UUID
        if let id = request.targetListID {
            targetID = id
        } else {
            targetID = store.create(name: request.fileName).id
        }
        let result = store.addMembers(members, to: targetID)
        selectedID = targetID
        importRequest = nil
        var parts: [String] = []
        parts.append(result.added == 1 ? "Added 1 person" : "Added \(result.added) people")
        if result.updated > 0 { parts.append("updated \(result.updated)") }
        if skippedCount > 0 {
            parts.append(skippedCount == 1 ? "1 row skipped (no valid address)"
                                           : "\(skippedCount) rows skipped (no valid address)")
        }
        importSummary = parts.joined(separator: ", ") + "."
    }
}

/// The folder header's dual drop role — the TemplateFolderHeaderDelegate
/// shape: a FOLDER drag reorders the folder strip (placeholder-gap UX, same
/// midpoint math), a LIST drag drops INTO the folder (highlight ring,
/// appended, folder expands to show the landing).
private struct MailingFolderHeaderDelegate: DropDelegate {
    let folder: String
    let index: Int
    let drag: SidebarDragState
    @Binding var ringActive: String?
    let onDropListIn: (String) -> Void
    let onMoveFolder: (String, DropContainer, Int) -> Void

    private var isFolderDrag: Bool { drag.draggedID?.hasPrefix("mlfolder:") == true }
    private var isListDrag: Bool { drag.draggedID?.hasPrefix("mlist:") == true }

    func validateDrop(info: DropInfo) -> Bool {
        guard info.hasItemsConforming(to: [.text]) else { return false }
        return isFolderDrag || isListDrag
    }

    func dropEntered(info: DropInfo) {
        if isListDrag { ringActive = folder }
    }

    func dropExited(info: DropInfo) {
        if ringActive == folder { ringActive = nil }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        if isFolderDrag {
            // Midpoint slot proposal against the folder strip (the shared
            // proposeRowSlot is private to SidebarDnD — same math inline).
            let mySlot = DropSlot(container: .mailingListFolders, index: index)
            let gap: CGFloat = drag.gapOpen(at: mySlot) ? SidebarDnD.gapHeight : 0
            let y = info.location.y - gap
            let proposed = DropSlot(container: .mailingListFolders,
                                    index: y > SidebarDnD.rowHeight / 2 ? index + 1 : index)
            if drag.slot != proposed {
                withAnimation(SidebarDnD.spring) { drag.slot = proposed }
            }
            return DropProposal(operation: .move)
        }
        if isListDrag { return DropProposal(operation: .move) }
        return DropProposal(operation: .forbidden)
    }

    func performDrop(info: DropInfo) -> Bool {
        guard let id = drag.draggedID else { return false }
        ringActive = nil
        if id.hasPrefix("mlfolder:") {
            if let slot = drag.slot, slot.container == .mailingListFolders, !drag.isNoOp(slot) {
                withAnimation(SidebarDnD.spring) { onMoveFolder(id, slot.container, slot.index) }
            }
            drag.end()
            return true
        }
        if id.hasPrefix("mlist:") {
            withAnimation(SidebarDnD.spring) { onDropListIn(id) }
            drag.end()
            return true
        }
        return false
    }
}

/// Folder rename/delete alerts — their own ViewModifier node (one presenter
/// per view node; the list node already carries New Folder).
private struct MailingFolderAlerts: ViewModifier {
    let store: MailingListStore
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
                    if let old = renamingFolder { store.renameFolder(old, to: renameFolderText) }
                    renamingFolder = nil; renameFolderText = ""
                }
                Button("Cancel", role: .cancel) { renamingFolder = nil; renameFolderText = "" }
            }
            .modifier(MailingFolderDeleteAlert(store: store, deletingFolder: $deletingFolder))
    }
}

private struct MailingFolderDeleteAlert: ViewModifier {
    let store: MailingListStore
    @Binding var deletingFolder: String?

    func body(content: Content) -> some View {
        content
            .alert("Delete \u{201C}\(deletingFolder ?? "")\u{201D}?", isPresented: Binding(
                get: { deletingFolder != nil },
                set: { if !$0 { deletingFolder = nil } }
            )) {
                Button("Delete Folder") {
                    if let folder = deletingFolder { store.deleteFolder(folder) }
                    deletingFolder = nil
                }
                Button("Cancel", role: .cancel) { deletingFolder = nil }
            } message: {
                Text("Its lists move to the top level \u{2014} nothing is deleted.")
            }
    }
}

/// The selected list's members + the alias field and add/import rows.
private struct MailingListDetail: View {
    /// Harvested contacts for the add field's autocomplete — same matcher as
    /// the composer's To field. Injected in the Settings scene (VireoApp keeps
    /// its env list in step with RootView), the only place this pane lives.
    @EnvironmentObject var contactStore: ContactStore
    @ObservedObject var store: MailingListStore
    let list: MailingList
    var onImport: () -> Void
    @State private var newAddress = ""
    /// The name box beside the address one. A member is a name AND an address,
    /// and the field only ever offered the second — so putting a name on
    /// someone meant knowing to type "Jane Doe jane@example.com" into a box
    /// labelled for an address (owner, 2026-09-19).
    @State private var newName = ""
    /// The member being edited, by its ORIGINAL address — the edit may change
    /// the address itself, so the row can't be found by the field's contents.
    @State private var editingAddress: String?
    @State private var addError: String?
    @State private var suggestions: [Contact] = []
    @State private var highlighted = 0
    /// The alias field's live text; committed debounced + on leaving the pane
    /// (writing through per keystroke would rewrite the list row per key).
    /// Seeded in onAppear — the .id(list.id) on this view means a selection
    /// change recreates it, so the seed can't go stale.
    @State private var keywordsText = ""
    @State private var keywordsDebounce: Task<Void, Never>?

    /// Live copy — `list` is the array value at render time; reading through
    /// the store keeps the member rows fresh after add/remove.
    private var members: [EmailAddress] { store.members(for: list.id) ?? [] }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(members.count == 1 ? "1 member" : "\(members.count) members")
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Import CSV\u{2026}") { onImport() }
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            // Autocomplete aliases (the template trigger-alias idea): typing
            // any of these in To/Cc/Bcc finds this list even when its NAME is
            // unguessable ("hock" → "LDN 2026-2027 B3"). LabeledField — the
            // Settings-form input component, so it READS as typable (field
            // find 2026-08-27: the bare bordered field didn't).
            HStack {
                LabeledField(label: "Also matches", text: $keywordsText,
                             placeholder: "hockey, team \u{2014} words that find this list",
                             help: "Comma-separated words that match this list in the composer's To/Cc/Bcc autocomplete, beyond its name. For when you remember what a list is about, not what it's called.",
                             fill: true)
            }
            .padding(.horizontal, 16).padding(.bottom, 10)
            .onAppear { keywordsText = list.keywordsText }
            .onChange(of: keywordsText) { scheduleKeywordsSave() }
            .onDisappear {
                keywordsDebounce?.cancel()
                store.setKeywords(list.id, fromText: keywordsText)
            }
            Divider()
            if members.isEmpty {
                ContentUnavailableView {
                    Label("No members yet", systemImage: "person.crop.circle.badge.plus")
                } description: {
                    Text("Import a CSV, add a person below, or right-click any address chip and choose \u{201C}Add to Mailing List\u{201D}.")
                }
            } else {
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(members, id: \.address) { member in
                            memberRow(member)
                        }
                    }
                    .padding(8)
                }
            }
            // Contact matches sit ABOVE the add field (the field hugs the
            // pane's bottom edge, so a drop-DOWN would clip): a plain inserted
            // panel, not a floating overlay — a settings pane can afford the
            // reflow the composer can't.
            if !suggestions.isEmpty {
                Divider()
                VStack(spacing: 0) {
                    ForEach(Array(suggestions.enumerated()), id: \.element.id) { index, contact in
                        suggestionRow(contact, highlighted: index == highlighted)
                    }
                }
                .padding(4)
            }
            Divider()
            HStack(spacing: 8) {
                TextField(text: $newName, prompt: Text("Name (optional)")) { Text("Name") }
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .frame(minWidth: 110, idealWidth: 150, maxWidth: 170)
                    .onSubmit(acceptCurrent)
                TextField(text: $newAddress, prompt: Text("name@example.com")) { Text("Email") }
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(acceptCurrent)
                    .onChange(of: newAddress) { _, text in
                        addError = nil
                        // No suggestions while correcting a row: the dropdown
                        // exists to find someone NEW, and offering to swap in a
                        // different person mid-edit is the opposite of the job.
                        guard editingAddress == nil else { suggestions = []; return }
                        suggestions = MailingListsSettings.memberSuggestions(
                            text, contacts: contactStore.contacts, existing: members)
                        highlighted = 0
                    }
                    .onKeyPress(.downArrow) {
                        guard !suggestions.isEmpty else { return .ignored }
                        highlighted = min(highlighted + 1, suggestions.count - 1); return .handled
                    }
                    .onKeyPress(.upArrow) {
                        guard !suggestions.isEmpty else { return .ignored }
                        highlighted = max(highlighted - 1, 0); return .handled
                    }
                    .onKeyPress(.escape) {
                        guard !suggestions.isEmpty else { return .ignored }
                        suggestions = []; return .handled
                    }
                if editingAddress != nil {
                    Button("Cancel") { clearEntry() }
                }
                Button(editingAddress == nil ? "Add" : "Save") { acceptCurrent() }
                    .disabled(newAddress.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            if let addError {
                Text(addError).font(.caption).foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16).padding(.bottom, 8)
            }
        }
    }

    /// Debounced like template meta — a per-keystroke store write would
    /// rewrite the list row continuously.
    private func scheduleKeywordsSave() {
        keywordsDebounce?.cancel()
        keywordsDebounce = Task {
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
            store.setKeywords(list.id, fromText: keywordsText)
        }
    }

    private func suggestionRow(_ contact: Contact, highlighted: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "person.crop.circle")
                .foregroundStyle(highlighted ? Color.white : .secondary)
            if let name = contact.name {
                Text(name).foregroundStyle(highlighted ? Color.white : .primary)
                Text(contact.address).font(.caption)
                    .foregroundStyle(highlighted ? Color.white.opacity(0.85) : .secondary)
            } else {
                Text(contact.address).foregroundStyle(highlighted ? Color.white : .primary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: Theme.controlRadius)
            .fill(highlighted ? Theme.accent : .clear))
        .contentShape(Rectangle())
        .onTapGesture { accept(contact) }
        .onHover { hovering in if hovering { self.highlighted = suggestions.firstIndex { $0.id == contact.id } ?? 0 } }
        .onContinuousHover { phase in
            if case .active = phase { NSCursor.pointingHand.set() } else { NSCursor.arrow.set() }
        }
    }

    /// Return/Add: the highlighted suggestion when the dropdown is up, else
    /// whatever was typed (the composer's acceptCurrent contract).
    private func acceptCurrent() {
        // Editing an existing row commits what's in the boxes, full stop:
        // suggestions are for finding someone new, and swapping in a
        // fuzzy match here would silently replace the person being corrected.
        if editingAddress != nil { addTyped(); return }
        // A complete address wins over the highlighted suggestion. The matcher
        // is a fuzzy subsequence over every harvested contact, so a short or
        // unlucky string can surface someone unrelated at index 0 — and
        // committing THAT when the user has typed a whole address puts the
        // wrong person on the list. Arrowing to a suggestion is still explicit
        // and still wins (highlighted != 0).
        if case .member = MailingListMemberEntry.parse(newAddress), highlighted == 0 {
            addTyped()
            return
        }
        if !suggestions.isEmpty, suggestions.indices.contains(highlighted) {
            accept(suggestions[highlighted])
        } else {
            addTyped()
        }
    }

    private func accept(_ contact: Contact) {
        add(EmailAddress(name: contact.name, address: contact.address))
    }

    /// The ONE place a member is added, so every path reports the same way.
    ///
    /// `addMembers` returns what it did, and before 0.0.81 every caller threw
    /// that away and cleared the field regardless — so adding someone already
    /// on the list looked exactly like success: the text vanished and nothing
    /// appeared (owner report, 2026-09-18, on a 20-person list where the
    /// existing row was far off screen). A no-op now says so and KEEPS the
    /// text, so it can be corrected rather than retyped.
    private func clearEntry() {
        newName = ""; newAddress = ""; editingAddress = nil; addError = nil; suggestions = []
    }

    /// Load a member into the entry row for correction. The ORIGINAL address is
    /// remembered separately — the edit may change it.
    private func beginEdit(_ member: EmailAddress) {
        editingAddress = member.address
        newName = member.name ?? ""
        newAddress = member.address
        addError = nil
        suggestions = []
    }

    private func add(_ member: EmailAddress) {
        let result = store.addMembers([member], to: list.id)
        guard result.added > 0 || result.updated > 0 else {
            addError = "\(member.address) is already on this list."
            suggestions = []
            return
        }
        clearEntry()
    }

    private func memberRow(_ member: EmailAddress) -> some View {
        // Clicking a row loads it into the entry boxes for correction (0.0.81).
        // It used to be inert — "when I click on a name in a mailing list, I
        // cannot edit it" (owner, 2026-09-19) — which left a typo'd address or
        // a missing name with no way back short of removing the person and
        // adding them again, losing their place in the roster.
        HoverRow(onTap: { beginEdit(member) }) {
            HStack(spacing: 8) {
                Image(systemName: "person.crop.circle").foregroundStyle(.secondary)
                if let name = member.name {
                    Text(name).lineLimit(1)
                    Text(member.address).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                } else {
                    Text(member.address).lineLimit(1)
                }
            }
        } trailing: {
            HStack(spacing: 4) {
                Button { beginEdit(member) } label: {
                    Image(systemName: "pencil").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .onContinuousHover { phase in
                    if case .active = phase { NSCursor.pointingHand.set() } else { NSCursor.arrow.set() }
                }
                .help("Edit this person")
                Button {
                    if editingAddress == member.address { clearEntry() }
                    store.removeMember(member.address, from: list.id)
                } label: {
                    Image(systemName: "minus.circle").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .onContinuousHover { phase in
                    if case .active = phase { NSCursor.pointingHand.set() } else { NSCursor.arrow.set() }
                }
                .help("Remove from this list")
            }
        }
        .contextMenu {
            Button("Edit\u{2026}") { beginEdit(member) }
            Button("Remove from List") {
                if editingAddress == member.address { clearEntry() }
                store.removeMember(member.address, from: list.id)
            }
        }
    }

    private func addTyped() {
        // Both boxes, one grammar: the address box still accepts "Jane Doe
        // jane@example.com" on its own (paste from anywhere), and a name typed
        // in its own box joins it the same way.
        let combined = [newName, newAddress]
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        switch MailingListMemberEntry.parse(combined) {
        case .member(let member):
            addError = nil
            if let original = editingAddress {
                guard store.updateMember(original, to: member, in: list.id) else {
                    addError = "\(member.address) is already on this list."
                    return
                }
                clearEntry()
                return
            }
            add(member)
        case .missingAddress:
            // The person may not be in your mail at all — that's exactly the
            // case this field exists for, so name the syntax rather than
            // just refusing.
            addError = "Add an email address too \u{2014} like \u{201C}Jane Doe jane@example.com\u{201D}."
        case .malformed(let address):
            addError = "\u{201C}\(address)\u{201D} doesn\u{2019}t look like an email address."
        }
    }
}

/// The column-mapping sheet: confirm (or fix) which columns hold the email
/// and the name, previewed live as the people it will produce. Real-world
/// CSVs never agree on headers — guessing silently would mangle lists.
private struct MailingListImportSheet: View {
    let request: MailingListsSettings.ImportRequest
    /// Called with the extracted members + skipped-row count on Import.
    var onImport: ([EmailAddress], Int) -> Void
    @Environment(\.dismiss) private var dismiss

    private enum NameChoice: Hashable {
        case none
        case column(Int)
        case firstLast(Int, Int)
    }
    @State private var emailColumn: Int = -1        // -1 = not chosen
    @State private var nameChoice: NameChoice = .none

    private var plan: MailingListImport.Plan { request.plan }

    private var result: MailingListImport.Result? {
        guard emailColumn >= 0 else { return nil }
        switch nameChoice {
        case .none:
            return MailingListImport.members(rows: plan.rows, emailColumn: emailColumn)
        case .column(let c):
            return MailingListImport.members(rows: plan.rows, emailColumn: emailColumn, nameColumn: c)
        case .firstLast(let f, let l):
            return MailingListImport.members(rows: plan.rows, emailColumn: emailColumn,
                                             firstNameColumn: f, lastNameColumn: l)
        }
    }

    /// What sat on a skipped row, for finding it in the file: its non-empty
    /// cells joined — the email cell alone is often blank, which identifies
    /// nothing.
    private func skippedRowSummary(_ skip: MailingListImport.SkippedRow) -> String {
        guard plan.rows.indices.contains(skip.rowNumber - 1) else { return "(empty row)" }
        let cells = plan.rows[skip.rowNumber - 1]
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return cells.isEmpty ? "(empty row)" : cells.joined(separator: " \u{00B7} ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Import \u{201C}\(request.fileName)\u{201D}")
                .font(.headline)
            Text(plan.rows.count == 1 ? "1 row" : "\(plan.rows.count) rows")
                .font(.caption).foregroundStyle(.secondary)

            Picker("Email column", selection: $emailColumn) {
                Text("Choose\u{2026}").tag(-1)
                ForEach(Array(plan.headers.enumerated()), id: \.offset) { index, header in
                    Text(header).tag(index)
                }
            }
            Picker("Name column", selection: $nameChoice) {
                Text("None").tag(NameChoice.none)
                if let f = plan.firstNameColumn, let l = plan.lastNameColumn {
                    Text("\(plan.headers[f]) + \(plan.headers[l])").tag(NameChoice.firstLast(f, l))
                }
                ForEach(Array(plan.headers.enumerated()), id: \.offset) { index, header in
                    Text(header).tag(NameChoice.column(index))
                }
            }

            if let result {
                Divider()
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(result.members.prefix(4), id: \.address) { member in
                        Text(member.name.map { "\($0) <\(member.address)>" } ?? member.address)
                            .font(.callout.monospaced()).lineLimit(1)
                    }
                    if result.members.count > 4 {
                        Text("\u{2026} and \(result.members.count - 4) more")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if !result.skipped.isEmpty {
                        // Name the casualties (an import must never silently
                        // drop people — and "1 row skipped" with no WHICH is
                        // only half-honest; field find 2026-08-26). Line
                        // numbers match the file as a spreadsheet shows it.
                        Text(result.skipped.count == 1
                             ? "1 row has no valid address in the email column and will be skipped:"
                             : "\(result.skipped.count) rows have no valid address in the email column and will be skipped:")
                            .font(.caption).foregroundStyle(.orange)
                        ForEach(result.skipped.prefix(3), id: \.rowNumber) { skip in
                            Text("Line \(skip.rowNumber + (plan.hasHeader ? 1 : 0)): \(skippedRowSummary(skip))")
                                .font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                        }
                        if result.skipped.count > 3 {
                            Text("\u{2026} and \(result.skipped.count - 3) more")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }

            Spacer(minLength: 0)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Import") {
                    if let result { onImport(result.members, result.skipped.count) }
                }
                .keyboardShortcut(.defaultAction)
                .disabled((result?.members.isEmpty ?? true))
            }
        }
        .padding(20)
        .frame(width: 460, height: 430)   // room for the skipped-row listing
        .onAppear {
            emailColumn = plan.emailColumn ?? -1
            if let n = plan.nameColumn {
                nameChoice = .column(n)
            } else if let f = plan.firstNameColumn, let l = plan.lastNameColumn {
                nameChoice = .firstLast(f, l)
            }
        }
    }
}
