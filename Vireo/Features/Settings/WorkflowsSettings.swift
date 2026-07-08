import SwiftUI

/// Settings ▸ Workflows — review-first (WORKFLOWS.md §7): authoring happens
/// via Claude (MCP) or the JSON editor; this pane is where a human READS a
/// workflow, watches what it WOULD do (the Datadog-style preview pane), and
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
        .onChange(of: selectedID) { stageSelection() }
        .onChange(of: stagedCondition) { schedulePreview() }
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

    // MARK: - List

    private var listSection: some View {
        Section("Workflows") {
            Text("Automations on search semantics: **when mail matching a query arrives, act on it**. Ask Claude to write one (via the MCP server), or edit the JSON in Settings ▸ Advanced — this pane is where you review, test, and enable.")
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
                    let starter = Workflow(name: "New workflow",
                                           condition: "from:someone@example.com",
                                           actions: [.archive])
                    state.addWorkflow(starter)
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
            .disabled(workflow.needsNewerVireo)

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

    // MARK: - Detail + preview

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

            ForEach(Array(workflow.actions.enumerated()), id: \.offset) { i, action in
                HStack(spacing: 8) {
                    Text("\(i + 1).")
                        .font(.caption.monospacedDigit()).foregroundStyle(.tertiary)
                    Text(action.summary)
                        .font(.callout)
                    Spacer()
                }
            }
            Text("Actions are edited by Claude or in the JSON (Settings ▸ Advanced).")
                .font(.caption).foregroundStyle(.secondary)

            if isDirty(workflow) {
                HStack {
                    Spacer()
                    TextPillButton(title: "Save Changes", tint: Theme.accent) { saveStaged(workflow) }
                }
            }
        }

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
                    Text("Enable the workflow to apply it to existing matches.")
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

    private func stageSelection() {
        guard let workflow = selected else { preview = nil; return }
        stagedName = workflow.name
        stagedCondition = workflow.condition
        stagedStop = workflow.stopProcessing
        applyResult = nil
        schedulePreview()
    }

    private func isDirty(_ workflow: Workflow) -> Bool {
        stagedName != workflow.name || stagedCondition != workflow.condition
            || stagedStop != workflow.stopProcessing
    }

    private func saveStaged(_ workflow: Workflow) {
        var w = workflow
        w.name = stagedName
        w.condition = stagedCondition
        w.stopProcessing = stagedStop
        state.updateWorkflow(w)
    }

    /// The preview re-evaluates 600ms after the last keystroke (the search
    /// bar's own debounce discipline; the queries are millisecond-cheap).
    private func schedulePreview() {
        previewTask?.cancel()
        guard let workflow = selected else { return }
        let staged = Workflow(id: workflow.id, name: stagedName,
                              condition: stagedCondition, actions: workflow.actions)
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
