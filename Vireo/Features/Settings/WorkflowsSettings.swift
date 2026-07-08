import SwiftUI

/// Settings ▸ Workflows (WORKFLOWS.md §7): the review surface AND the editor.
/// Authoring can start anywhere — Claude via MCP, the JSON in Settings ▸
/// Advanced, "Create Workflow" from the search bar or a Nest's context menu,
/// or the New Workflow button here — and this pane is where a human shapes the
/// actions, watches what WOULD happen (the Datadog-style preview pane), and
/// flips it on. The preview is one surface with three jobs: the review step
/// for a pending MCP-created workflow, the Test button, and the gateway to
/// retroactive apply.
struct WorkflowsSettings: View {
    @EnvironmentObject var state: AppState

    @State private var selectedID: UUID?
    // Staged edits — applied with the Save pill, never mid-keystroke (a live
    // condition edit on an ENABLED workflow could act on mail while half-typed).
    @State private var stagedName = ""
    @State private var stagedCondition = ""
    @State private var stagedStop = false
    @State private var stagedDrafts: [WorkflowActionDraft] = []
    @State private var preview: AppState.WorkflowPreview?
    @State private var previewTask: Task<Void, Never>?
    @State private var consentRequest: WebhookConsentRequest?
    @State private var deleteRequest: Workflow?
    @State private var applyRequest: Workflow?
    @State private var applyResult: String?

    struct WebhookConsentRequest: Identifiable {
        var id: UUID { workflow.id }
        let workflow: Workflow
        let hosts: [String]
    }

    private var selected: Workflow? { state.workflows.first { $0.id == selectedID } }

    var body: some View {
        Form {
            listSection
            if let workflow = selected {
                detailSections(workflow)
            }
            webhookHostsSection
        }
        .formStyle(.grouped).padding()
        .onAppear(perform: consumeRequestedWorkflow)
        .onChange(of: state.requestedWorkflowID) { consumeRequestedWorkflow() }
        .onChange(of: selectedID) { stageSelection() }
        .onChange(of: stagedCondition) { schedulePreview() }
        .onChange(of: stagedDrafts) { schedulePreview() }
        .alert(item: $consentRequest) { request in
            Alert(title: Text("Allow webhooks to \(request.hosts.joined(separator: ", "))?"),
                  message: Text("When “\(request.workflow.name)” fires, Vireo will send an HTTPS request to \(request.hosts.count == 1 ? "this host" : "these hosts") with the message details its template names. Nothing else ever leaves your machine. You can revoke this below at any time."),
                  primaryButton: .default(Text("Allow and Enable")) {
                      state.authorizeWebhookHosts(request.hosts)
                      enable(request.workflow)
                  },
                  secondaryButton: .cancel())
        }
        .alert(item: $deleteRequest) { workflow in
            Alert(title: Text("Delete “\(workflow.name)”?"),
                  message: Text("The workflow stops running and its definition is removed. Mail it already acted on is untouched."),
                  primaryButton: .destructive(Text("Delete")) {
                      if selectedID == workflow.id { selectedID = nil }
                      state.removeWorkflow(workflow.id)
                  },
                  secondaryButton: .cancel())
        }
        .alert(item: $applyRequest) { workflow in
            Alert(title: Text("Apply “\(workflow.name)” to \(preview?.totalMatches ?? 0) existing message\((preview?.totalMatches ?? 0) == 1 ? "" : "s")?"),
                  message: Text("Runs every action on the messages shown in the preview — logged, undoable as one group (⌘Z). Webhook firings are capped at \(AppState.workflowApplyWebhookCap) per apply."),
                  primaryButton: .default(Text("Apply")) { runApply(workflow) },
                  secondaryButton: .cancel())
        }
    }

    private func consumeRequestedWorkflow() {
        guard let id = state.requestedWorkflowID else { return }
        selectedID = id
        state.requestedWorkflowID = nil
    }

    // MARK: - List

    private var listSection: some View {
        Section("Workflows") {
            Text("Automations on search semantics: **when mail matching a query arrives, act on it**. Start from the search bar's save menu (\u{201C}Create Workflow from Search\u{201D}), a Nest's right-click menu, the button below — or ask Claude via the MCP server.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if state.workflows.isEmpty {
                Text("No workflows yet.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            ForEach(state.workflows) { workflow in
                workflowRow(workflow)
            }

            HStack {
                TextPillButton(title: "New Workflow", tint: Theme.accent) {
                    let starter = state.createWorkflow(named: "New workflow",
                                                       condition: "from:someone@example.com")
                    selectedID = starter.id
                }
                Spacer()
            }
        }
    }

    private func workflowRow(_ workflow: Workflow) -> some View {
        HoverRow(selected: selectedID == workflow.id,
                 onTap: { selectedID = workflow.id }) {
            Toggle("", isOn: Binding(
                get: { workflow.enabled },
                set: { setEnabled(workflow, $0) }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.mini)
            .disabled(workflow.needsNewerVireo || workflow.actions.isEmpty)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(workflow.name)
                        .fontWeight(selectedID == workflow.id ? .semibold : .regular)
                    if workflow.source == .mcp {
                        badge("Claude", tint: Theme.accent)
                    }
                    if workflow.pendingReview {
                        badge("Needs review", tint: .orange)
                    }
                    if workflow.needsNewerVireo {
                        badge("Needs a newer Vireo", tint: .secondary)
                    }
                }
                Text(workflow.summary)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
        } trailing: {
            let fired = state.workflowActivity.count(for: workflow.id)
            if fired > 0 {
                Text("\(fired) firing\(fired == 1 ? "" : "s")")
                    .font(.caption).foregroundStyle(.secondary)
            }
            TextPillButton(title: "Delete", tint: .red) { deleteRequest = workflow }
        }
    }

    private func badge(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(Capsule().fill(tint.opacity(0.15)))
            .foregroundStyle(tint)
    }

    // MARK: - Detail: definition + action editor

    @ViewBuilder
    private func detailSections(_ workflow: Workflow) -> some View {
        Section("Workflow") {
            if workflow.pendingReview {
                HStack(spacing: 8) {
                    Image(systemName: "eyes")
                    Text("Claude proposed this workflow. It stays off until you review the preview below and enable it.")
                        .font(.caption)
                    Spacer()
                    TextPillButton(title: "Enable", tint: Theme.accent) { setEnabled(workflow, true) }
                }
                .foregroundStyle(.orange)
            }

            LabeledField(label: "Name", text: $stagedName)
            LabeledField(label: "Condition", text: $stagedCondition,
                         help: "Friendly search syntax — the same language as the search bar. Paste it there to see exactly what matches.")
            Toggle("Stop later workflows on match", isOn: $stagedStop)
        }

        Section("Actions — run in order") {
            if stagedDrafts.isEmpty {
                Text("No actions yet. A workflow can't be enabled until it does something.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach($stagedDrafts) { $draft in
                WorkflowActionDraftRow(draft: $draft,
                                       index: stagedDrafts.firstIndex(where: { $0.id == draft.id }) ?? 0,
                                       count: stagedDrafts.count,
                                       knownFolders: knownFolderNames,
                                       onMoveUp: { move(draft, by: -1) },
                                       onMoveDown: { move(draft, by: 1) },
                                       onRemove: { stagedDrafts.removeAll { $0.id == draft.id } })
            }
            HStack {
                Menu {
                    ForEach(WorkflowActionDraft.Kind.allCases) { kind in
                        Button(kind.rawValue) { stagedDrafts.append(WorkflowActionDraft(kind: kind)) }
                    }
                } label: {
                    Label("Add Action", systemImage: "plus")
                }
                .fixedSize()
                Spacer()
            }

            let problems = draftProblems
            if !problems.isEmpty {
                ForEach(problems, id: \.self) { p in
                    Label(p, systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
            if isDirty(workflow) {
                HStack {
                    Text("Unsaved changes — the running workflow still uses the last saved version.")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    TextPillButton(title: "Save Changes", tint: Theme.accent) { saveStaged(workflow) }
                }
                .disabled(!problems.isEmpty)
            }
        }

        previewSection(workflow)

        let recent = state.workflowActivity.recent(for: workflow.id, limit: 10)
        if !recent.isEmpty {
            Section("Recent activity") {
                ForEach(recent) { entry in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(entry.subject.isEmpty ? entry.messageID : entry.subject)
                                .font(.callout).lineLimit(1)
                            if entry.retroactive {
                                badge("apply", tint: .secondary)
                            }
                            Spacer()
                            Text(Self.when.string(from: entry.date))
                                .font(.caption).foregroundStyle(.tertiary)
                        }
                        if !entry.actions.isEmpty {
                            Text(entry.actions.joined(separator: " · "))
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        if !entry.failures.isEmpty {
                            Text(entry.failures.joined(separator: " · "))
                                .font(.caption).foregroundStyle(.red).lineLimit(2)
                        }
                    }
                    .padding(.vertical, 1)
                }
            }
        }
    }

    // MARK: - Preview

    @ViewBuilder
    private func previewSection(_ workflow: Workflow) -> some View {
        Section("Preview — what would happen") {
            if let preview {
                HStack {
                    Text("\(preview.totalMatches) matching message\(preview.totalMatches == 1 ? "" : "s") in the store")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if workflow.enabled && preview.totalMatches > 0 && !isDirty(workflow) {
                        TextPillButton(title: "Apply to these \(min(preview.totalMatches, AppState.workflowApplyCap)) message\(preview.totalMatches == 1 ? "" : "s")…",
                                       tint: Theme.accent) { applyRequest = workflow }
                    }
                }
                if !workflow.enabled && preview.totalMatches > 0 {
                    Text(workflow.actions.isEmpty
                         ? "Add at least one action, save, and enable to apply."
                         : "Enable the workflow to apply it to existing matches.")
                        .font(.caption).foregroundStyle(.tertiary)
                }
                if let applyResult {
                    Text(applyResult).font(.caption).foregroundStyle(.secondary)
                }
                ForEach(preview.items) { item in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(item.thread.subject.isEmpty ? "(no subject)" : item.thread.subject)
                                .font(.callout).lineLimit(1)
                            Spacer()
                            Text(item.thread.dateRelative)
                                .font(.caption).foregroundStyle(.tertiary)
                        }
                        Text(item.thread.authors)
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        Text("→ " + item.planLines.joined(separator: " · "))
                            .font(.caption)
                            .foregroundStyle(Theme.accent)
                            .lineLimit(2)
                    }
                    .padding(.vertical, 2)
                }
                if preview.items.count < preview.totalMatches {
                    Text("Showing the newest \(preview.items.count).")
                        .font(.caption).foregroundStyle(.tertiary)
                }
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Evaluating against your mail…")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: - Webhook hosts

    private var webhookHostsSection: some View {
        Section("Webhook access") {
            if state.authorizedWebhookHosts.isEmpty {
                Text("No hosts authorized. A workflow with a webhook action asks for its host the first time you enable it — nothing leaves your machine without that consent.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ForEach(state.authorizedWebhookHosts, id: \.self) { host in
                    HoverRow {
                        Label(host, systemImage: "arrow.up.right.square")
                            .font(.callout)
                    } trailing: {
                        TextPillButton(title: "Revoke", tint: .red) {
                            state.revokeWebhookHost(host)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Plumbing

    private static let when: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .short
        f.timeStyle = .short
        return f
    }()

    /// Distinct folder names across every account, for the move action's picker.
    private var knownFolderNames: [String] {
        var seen = Set<String>()
        var out: [String] = []
        for account in state.accounts {
            for folder in state.folders(forAccountID: account.id) {
                let key = folder.relativePath.lowercased()
                if !seen.contains(key) {
                    seen.insert(key)
                    out.append(folder.relativePath)
                }
            }
        }
        return out.sorted()
    }

    private func move(_ draft: WorkflowActionDraft, by offset: Int) {
        guard let i = stagedDrafts.firstIndex(where: { $0.id == draft.id }) else { return }
        let j = i + offset
        guard stagedDrafts.indices.contains(j) else { return }
        stagedDrafts.swapAt(i, j)
    }

    private func stageSelection() {
        guard let workflow = selected else { preview = nil; return }
        stagedName = workflow.name
        stagedCondition = workflow.condition
        stagedStop = workflow.stopProcessing
        stagedDrafts = workflow.actions.map(WorkflowActionDraft.init(action:))
        applyResult = nil
        schedulePreview()
    }

    private var stagedActions: [WorkflowAction] { stagedDrafts.compactMap(\.action) }

    /// What's wrong with the staged drafts, in the user's terms. A non-empty
    /// list blocks Save.
    private var draftProblems: [String] {
        var out: [String] = []
        for (i, draft) in stagedDrafts.enumerated() {
            if let problem = draft.problem { out.append("Action \(i + 1): \(problem)") }
        }
        return out
    }

    private func isDirty(_ workflow: Workflow) -> Bool {
        stagedName != workflow.name || stagedCondition != workflow.condition
            || stagedStop != workflow.stopProcessing
            || stagedActions != workflow.actions
    }

    private func saveStaged(_ workflow: Workflow) {
        guard draftProblems.isEmpty else { return }
        var w = workflow
        w.name = stagedName
        w.condition = stagedCondition
        w.stopProcessing = stagedStop
        w.actions = stagedActions
        state.updateWorkflow(w)
    }

    /// The preview re-evaluates 600ms after the last edit (the search bar's
    /// own debounce discipline; the queries are millisecond-cheap).
    private func schedulePreview() {
        previewTask?.cancel()
        guard let workflow = selected else { return }
        let staged = Workflow(id: workflow.id, name: stagedName,
                              condition: stagedCondition, actions: stagedActions)
        previewTask = Task {
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            let result = await state.workflowPreview(for: staged, displayLimit: 25)
            guard !Task.isCancelled else { return }
            preview = result
        }
    }

    private func setEnabled(_ workflow: Workflow, _ on: Bool) {
        guard on else {
            var w = workflow
            w.enabled = false
            state.updateWorkflow(w)
            return
        }
        guard !workflow.actions.isEmpty else { return }
        let missing = workflow.webhookHosts.filter { !state.authorizedWebhookHosts.contains($0) }
        guard missing.isEmpty else {
            consentRequest = WebhookConsentRequest(workflow: workflow, hosts: missing)
            return
        }
        enable(workflow)
    }

    private func enable(_ workflow: Workflow) {
        var w = workflow
        w.enabled = true
        w.pendingReview = false
        state.updateWorkflow(w)
    }

    private func runApply(_ workflow: Workflow) {
        applyResult = "Applying…"
        Task {
            let outcome = await state.applyWorkflowRetroactively(workflow)
            var note = "Applied to \(outcome.applied) message\(outcome.applied == 1 ? "" : "s")"
            if outcome.failures > 0 { note += " (\(outcome.failures) with failures)" }
            if outcome.webhooksCapped { note += " — webhook cap reached, further firings dropped" }
            if outcome.truncated { note += " — capped at \(AppState.workflowApplyCap); run again for the rest" }
            applyResult = note + "."
            schedulePreview()
        }
    }
}

// MARK: - Action drafts (editable form ↔ WorkflowAction)

/// One action row's editable state. `WorkflowAction`'s associated values are
/// awkward to bind into SwiftUI fields, so edits happen on this flat draft and
/// convert back on Save. Unknown actions (from a newer Vireo) pass through
/// untouched — visible, never editable, never dropped.
struct WorkflowActionDraft: Identifiable, Equatable {
    enum Kind: String, CaseIterable, Identifiable {
        case move = "Move to folder"
        case archive = "Archive"
        case trash = "Trash"
        case markSpam = "Mark as spam"
        case markRead = "Mark read"
        case flag = "Flag"
        case tag = "Edit tags"
        case notify = "Notify"
        case setReminder = "Set reminder"
        case webhook = "Webhook"
        var id: String { rawValue }
    }
    enum ReminderMode: String, CaseIterable, Identifiable {
        case after = "After a delay"
        case at = "At a time"
        var id: String { rawValue }
    }

    let id = UUID()
    var kind: Kind
    var folder = ""
    var tagAdd = ""
    var tagRemove = ""
    var priority: NotificationPipeline.Priority = .standard
    var notifyBody = ""
    var reminderMode: ReminderMode = .after
    var reminderValue = "2h"
    var url = ""
    var method = "POST"
    var body = ""
    /// Webhook headers aren't form-editable (JSON/Claude territory) but must
    /// survive an edit round-trip.
    var preservedHeaders: [String: String]?
    /// Set for actions this Vireo doesn't know — rendered read-only.
    var unknownType: String?

    init(kind: Kind) {
        self.kind = kind
    }

    init(action: WorkflowAction) {
        switch action {
        case .move(let f):        kind = .move; folder = f
        case .archive:            kind = .archive
        case .trash:              kind = .trash
        case .markSpam:           kind = .markSpam
        case .markRead:           kind = .markRead
        case .flag:               kind = .flag
        case .tag(let add, let remove):
            kind = .tag
            tagAdd = add.joined(separator: " ")
            tagRemove = remove.joined(separator: " ")
        case .notify(let p, let b):
            kind = .notify
            priority = p
            notifyBody = b ?? ""
        case .setReminder(let after, let at):
            kind = .setReminder
            if let at { reminderMode = .at; reminderValue = at }
            else { reminderMode = .after; reminderValue = after ?? "2h" }
        case .webhook(let u, let m, let b, let h):
            kind = .webhook
            url = u; method = m; body = b ?? ""; preservedHeaders = h
        case .unknown(let type):
            kind = .archive   // placeholder; never used while unknownType is set
            unknownType = type
        }
    }

    /// nil while the draft is invalid (see `problem`).
    var action: WorkflowAction? {
        if let unknownType { return .unknown(type: unknownType) }
        guard problem == nil else { return nil }
        switch kind {
        case .move:     return .move(folder: folder.trimmingCharacters(in: .whitespaces))
        case .archive:  return .archive
        case .trash:    return .trash
        case .markSpam: return .markSpam
        case .markRead: return .markRead
        case .flag:     return .flag
        case .tag:      return .tag(add: splitTags(tagAdd), remove: splitTags(tagRemove))
        case .notify:   return .notify(priority: priority,
                                       body: notifyBody.isEmpty ? nil : notifyBody)
        case .setReminder:
            return reminderMode == .after
                ? .setReminder(after: reminderValue, at: nil)
                : .setReminder(after: nil, at: reminderValue)
        case .webhook:
            return .webhook(url: url, method: method,
                            body: body.isEmpty ? nil : body, headers: preservedHeaders)
        }
    }

    /// Why this draft can't convert yet — user-facing, nil when valid.
    var problem: String? {
        if unknownType != nil { return nil }
        switch kind {
        case .move where folder.trimmingCharacters(in: .whitespaces).isEmpty:
            return "pick a folder to move to"
        case .tag where splitTags(tagAdd).isEmpty && splitTags(tagRemove).isEmpty:
            return "name at least one tag to add or remove"
        case .setReminder where WorkflowReminderTime.fireDate(
            after: reminderMode == .after ? reminderValue : nil,
            at: reminderMode == .at ? reminderValue : nil) == nil:
            return reminderMode == .after ? "delay looks like 30m, 2h, or 1d"
                                          : "time looks like 18:00"
        case .webhook:
            guard let u = URL(string: url), u.scheme?.lowercased() == "https", u.host != nil else {
                return "webhook needs a full https:// URL"
            }
            return nil
        default:
            return nil
        }
    }

    private func splitTags(_ s: String) -> [String] {
        s.split(whereSeparator: { $0 == " " || $0 == "," }).map(String.init)
    }
}

/// One editable action row: kind picker + that kind's parameter fields,
/// reorder arrows and remove on hover.
struct WorkflowActionDraftRow: View {
    @Binding var draft: WorkflowActionDraft
    let index: Int
    let count: Int
    let knownFolders: [String]
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void
    let onRemove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("\(index + 1).")
                    .font(.caption.monospacedDigit()).foregroundStyle(.tertiary)
                if let unknown = draft.unknownType {
                    Text("\(unknown) — needs a newer Vireo")
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    Picker("", selection: $draft.kind) {
                        ForEach(WorkflowActionDraft.Kind.allCases) { kind in
                            Text(kind.rawValue).tag(kind)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                Spacer()
                HoverIconButton(size: CGSize(width: 20, height: 20),
                                disabled: index == 0, action: onMoveUp) {
                    Image(systemName: "chevron.up").font(.caption2)
                }
                HoverIconButton(size: CGSize(width: 20, height: 20),
                                disabled: index == count - 1, action: onMoveDown) {
                    Image(systemName: "chevron.down").font(.caption2)
                }
                HoverIconButton(size: CGSize(width: 20, height: 20), action: onRemove) {
                    Image(systemName: "xmark").font(.caption2).foregroundStyle(.red)
                }
            }

            if draft.unknownType == nil {
                params
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder private var params: some View {
        switch draft.kind {
        case .move:
            HStack(spacing: 6) {
                LabeledField(label: "Folder", text: $draft.folder,
                             help: "Account-relative name, matched per account (e.g. School or Receipts/2026).")
                if !knownFolders.isEmpty {
                    Menu {
                        ForEach(knownFolders, id: \.self) { name in
                            Button(name) { draft.folder = name }
                        }
                    } label: {
                        Image(systemName: "folder")
                    }
                    .fixedSize()
                }
            }
        case .tag:
            LabeledField(label: "Add tags", text: $draft.tagAdd,
                         help: "Raw notmuch tags, space-separated — they feed Nests and queries.")
            LabeledField(label: "Remove tags", text: $draft.tagRemove)
        case .notify:
            LabeledPicker(label: "Priority", selection: $draft.priority) {
                ForEach(NotificationPipeline.Priority.allCases, id: \.self) {
                    Text($0.label).tag($0)
                }
            }
            LabeledField(label: "Message", text: $draft.notifyBody,
                         help: "Optional. Template variables: {{subject}} {{from}} {{fromAddress}} {{date}} {{snippet}}. Empty = “sender — subject”.")
        case .setReminder:
            LabeledPicker(label: "Remind", selection: $draft.reminderMode) {
                ForEach(WorkflowActionDraft.ReminderMode.allCases) {
                    Text($0.rawValue).tag($0)
                }
            }
            LabeledField(label: draft.reminderMode == .after ? "Delay" : "Time",
                         text: $draft.reminderValue,
                         help: draft.reminderMode == .after ? "30m, 2h, or 1d" : "24-hour clock, e.g. 18:00")
        case .webhook:
            LabeledField(label: "URL", text: $draft.url,
                         help: "HTTPS only. The host must be authorized when you enable the workflow.")
            LabeledPicker(label: "Method", selection: $draft.method) {
                ForEach(["POST", "PUT", "GET"], id: \.self) { Text($0).tag($0) }
            }
            LabeledField(label: "Body", text: $draft.body,
                         help: "Optional. Template variables: {{subject}} {{from}} {{fromAddress}} {{date}} {{messageID}} {{snippet}}.")
        case .archive, .trash, .markSpam, .markRead, .flag:
            EmptyView()
        }
    }
}
