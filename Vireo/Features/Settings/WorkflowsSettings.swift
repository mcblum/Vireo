import SwiftUI

/// Settings ▸ Workflows (WORKFLOWS.md §7) — master-detail like Signatures: the
/// workflow list on the left, the editor + Datadog-style preview pane on the
/// right. Authoring can start anywhere — Claude via MCP, the JSON in Settings ▸
/// Advanced, "Create Workflow" from the search bar or a Nest's context menu,
/// or New Workflow here. Edits are STAGED and land via the explicit Save bar
/// (never mid-keystroke — a live condition edit on an ENABLED workflow could
/// act on mail while half-typed); the preview always evaluates the STAGED
/// definition, so what you see is what Save would arm.
struct WorkflowsSettings: View {
    @EnvironmentObject var state: AppState

    @State private var selectedID: UUID?
    @State private var stagedName = ""
    @State private var stagedTrigger: WorkflowTrigger = .messageReceived
    @State private var stagedScheduleAt = "17:00"
    @State private var stagedChips: [SearchChip] = []
    @State private var stagedText = ""
    @State private var stagedGroupOps: [String: String] = [:]
    @State private var stagedStop = false
    @State private var stagedDrafts: [WorkflowActionDraft] = []
    @State private var preview: AppState.WorkflowPreview?
    @State private var previewTask: Task<Void, Never>?
    @State private var consentRequest: WebhookConsentRequest?
    @State private var deleting: Workflow?
    @State private var applying: Workflow?
    @State private var applyResult: String?
    /// User-draggable list width (the splitter), persisted.
    @AppStorage("workflowListWidth") private var listWidth = 240.0
    @State private var splitterBaseWidth: CGFloat?
    @State private var splitterCursorPushed = false

    struct WebhookConsentRequest: Identifiable {
        var id: UUID { workflow.id }
        let workflow: Workflow
        let hosts: [String]
    }

    private var selected: Workflow? { state.editorWorkflows.first { $0.id == selectedID } }

    var body: some View {
        Group {
            if state.editorWorkflows.isEmpty {
                emptyState
            } else {
                HStack(spacing: 0) {
                    list.frame(width: CGFloat(listWidth))
                    splitter
                    detail
                }
            }
        }
        .onAppear {
            consumeRequestedWorkflow()
            if selected == nil { selectedID = state.editorWorkflows.first?.id }
            stageSelection()
        }
        .onChange(of: state.requestedWorkflowID) { consumeRequestedWorkflow() }
        .onChange(of: selectedID) { stageSelection() }
        .onChange(of: stagedTrigger) { schedulePreview() }
        .onChange(of: stagedText) { schedulePreview() }
        .onChange(of: stagedChips) { schedulePreview() }
        .onChange(of: stagedGroupOps) { schedulePreview() }
        .onChange(of: stagedDrafts) { schedulePreview() }
        // The webhook-consent gate can open from the list (enable toggle) or
        // the detail (pending-review Enable) — it lives up here, ALONE on this
        // node: stacking alerts on one view is how the delete confirm silently
        // stopped presenting.
        .alert("Allow webhooks to \(consentRequest?.hosts.joined(separator: ", ") ?? "")?",
               isPresented: Binding(
                   get: { consentRequest != nil },
                   set: { if !$0 { consentRequest = nil } }
               )) {
            Button("Allow and Enable") {
                if let request = consentRequest {
                    state.authorizeWebhookHosts(request.hosts)
                    enable(request.workflow)
                }
                consentRequest = nil
            }
            Button("Cancel", role: .cancel) { consentRequest = nil }
        } message: {
            Text("When “\(consentRequest?.workflow.name ?? "")” fires, Vireo sends an HTTPS request there with the message details its template names. Nothing else ever leaves your machine. Revocable any time under Webhook access.")
        }
    }

    private func consumeRequestedWorkflow() {
        guard let id = state.requestedWorkflowID else { return }
        selectedID = id
        state.requestedWorkflowID = nil
    }

    /// The list/detail divider, draggable within sane bounds (Rule #0: it
    /// changes the cursor so it reads as draggable).
    private var splitter: some View {
        Rectangle().fill(Color.clear)
            .frame(width: 7)
            .overlay(Divider())
            .contentShape(Rectangle())
            .onHover { inside in
                if inside, !splitterCursorPushed {
                    NSCursor.resizeLeftRight.push(); splitterCursorPushed = true
                } else if !inside, splitterCursorPushed {
                    NSCursor.pop(); splitterCursorPushed = false
                }
            }
            .gesture(DragGesture(minimumDistance: 1)
                .onChanged { v in
                    let base = splitterBaseWidth ?? CGFloat(listWidth)
                    splitterBaseWidth = base
                    listWidth = Double(min(max(base + v.translation.width, 180), 380))
                }
                .onEnded { _ in splitterBaseWidth = nil })
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("No workflows yet", systemImage: "arrow.trianglehead.branch")
        } description: {
            Text("When mail matching a search arrives, act on it — move, tag, notify, webhook. Start from the search bar's save menu, a Nest's right-click menu, ask Claude via the MCP server, or create one here.")
        } actions: {
            Button("New Workflow") { addWorkflow() }
        }
    }

    // MARK: - Left: the workflow list

    private var list: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(state.editorWorkflows) { workflow in
                        row(workflow)
                    }
                }
                .padding(8)
            }
            Divider()
            HStack {
                Spacer()
                Button { addWorkflow() } label: { Label("New Workflow", systemImage: "plus") }
            }
            .padding(.horizontal, 12).padding(.vertical, 10)
        }
        .alert("Delete “\(deleting?.name ?? "")”?", isPresented: Binding(
            get: { deleting != nil },
            set: { if !$0 { deleting = nil } }
        )) {
            Button("Delete Workflow", role: .destructive) {
                if let workflow = deleting { delete(workflow) }
                deleting = nil
            }
            Button("Cancel", role: .cancel) { deleting = nil }
        } message: {
            Text("The workflow stops running and its definition is removed. Mail it already acted on is untouched. This can't be undone.")
        }
    }

    private func row(_ workflow: Workflow) -> some View {
        HoverRow(selected: workflow.id == selectedID,
                 onTap: { selectedID = workflow.id }) {
            Toggle("", isOn: Binding(
                get: { workflow.enabled },
                set: { setEnabled(workflow, $0) }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.mini)
            .disabled(workflow.needsNewerVireo || workflow.actions.isEmpty)

            VStack(alignment: .leading, spacing: 1) {
                // Callout, not body: names are the row's whole payload and the
                // column is narrow — smaller type shows meaningfully more.
                Text(workflow.name)
                    .font(.callout)
                    .fontWeight(workflow.id == selectedID ? .semibold : .regular)
                    .lineLimit(1).truncationMode(.tail)
                if workflow.pendingReview {
                    Text("Needs review")
                        .font(.caption2.weight(.semibold)).foregroundStyle(.orange)
                } else if workflow.needsNewerVireo {
                    Text("Needs a newer Vireo")
                        .font(.caption2).foregroundStyle(.secondary)
                } else if workflow.source == .mcp {
                    Text("Claude")
                        .font(.caption2).foregroundStyle(Theme.accent)
                }
            }
        } trailing: {
            HoverIconButton(size: CGSize(width: 20, height: 20),
                            action: { deleting = workflow }) {
                Image(systemName: "trash").font(.caption)
            }
            .help("Delete workflow")
        }
        .contextMenu {
            Button("Delete…", role: .destructive) { deleting = workflow }
        }
    }

    // MARK: - Right: editor + preview

    @ViewBuilder private var detail: some View {
        if let workflow = selected {
            VStack(spacing: 0) {
                // Hand-built section cards, NOT a grouped Form: form rows
                // restack/clip overlays, which put the condition editor's
                // autocomplete dropdown BEHIND the rows below it. A plain
                // VStack honors zIndex, so the dropdown floats as it should.
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        workflowSection(workflow)
                        triggerSection
                            .zIndex(10)   // autocomplete dropdown floats over the cards below
                        actionsSection
                        previewSection(workflow)
                        activitySection(workflow)
                        webhookHostsSection
                    }
                    .padding(16)
                }
                saveBar(workflow)
            }
            .alert("Apply “\(applying?.name ?? "")” to \(preview?.totalMatches ?? 0) existing message\((preview?.totalMatches ?? 0) == 1 ? "" : "s")?",
                   isPresented: Binding(
                       get: { applying != nil },
                       set: { if !$0 { applying = nil } }
                   )) {
                Button("Apply") {
                    if let workflow = applying { runApply(workflow) }
                    applying = nil
                }
                Button("Cancel", role: .cancel) { applying = nil }
            } message: {
                Text("Runs every action on the messages shown in the preview — logged, undoable as one group (⌘Z). Webhook firings are capped at \(AppState.workflowApplyWebhookCap) per apply.")
            }
        } else {
            Text("Select a workflow")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// Grouped-form-look section chrome for the hand-built detail (title
    /// caption over a rounded card), shared by every section below.
    private func card<Content: View>(_ title: String,
                                     @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 10, content: content)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: Theme.radius)
                    .fill(Color(nsColor: .controlBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(.quaternary))
        }
    }

    @ViewBuilder
    private func workflowSection(_ workflow: Workflow) -> some View {
        card("Workflow") {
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
            Toggle("Stop later workflows on match", isOn: $stagedStop)
        }
    }

    /// Trigger = when the workflow wakes: mail is received, your own sent copy
    /// lands (auto-file by recipient; with a reminder action, follow-up
    /// tracking), a daily schedule re-checks the condition (retention sweeps,
    /// digests), or a reminder/snooze you already set wakes on a message that
    /// matches (escalation — a banner or webhook on top of the reminder that
    /// already fired). Conditions narrow WHICH mail fires it. A parked trigger
    /// from a newer Vireo shows as its own choice so an open/save cycle never
    /// rewrites it.
    private var triggerSection: some View {
        card("Trigger") {
            LabeledPicker(label: "When", selection: $stagedTrigger) {
                Text("Email is received").tag(WorkflowTrigger.messageReceived)
                Text("Email is sent").tag(WorkflowTrigger.messageSent)
                Text("Every day at a time").tag(WorkflowTrigger.scheduled)
                Text("A reminder fires").tag(WorkflowTrigger.reminderFired)
                if case .unknown(let raw) = stagedTrigger {
                    Text("\(raw) (needs a newer Vireo)").tag(stagedTrigger)
                }
            }
            if stagedTrigger == .scheduled {
                if hasUnknownScheduleShape {
                    // A newer Vireo's schedule shape (weekly, cron): parked,
                    // shown, never rewritten by an open/save cycle here.
                    Text("This workflow's schedule shape needs a newer Vireo — saving keeps it unchanged.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    LabeledField(label: "At", text: $stagedScheduleAt,
                                 help: "24-hour clock, e.g. 17:00. Every day at this time the conditions are re-checked against your whole mailbox and the actions run on every match — notifications arrive as one batched banner. A time missed while Vireo was closed still runs at the next launch if it's less than 12 hours stale.")
                }
            }
            if stagedTrigger == .reminderFired {
                Text("Fires only when a reminder or snooze you set wakes on a message matching this condition — never on a schedule or on arrival. The preview below shows everything the condition matches in the store today, as a sanity check; it isn't a forecast of which reminder will wake next.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            conditionEditor
        }
    }

    /// The selected workflow carries a schedule shape this Vireo can't edit.
    private var hasUnknownScheduleShape: Bool {
        selected?.schedule?.isUnknown == true
    }

    /// Full-width condition editor — the search bar's editing core re-hosted
    /// (SearchConditionEditor): same chips, same autocomplete dropdown with
    /// live counts, same browse-filters button and before:/after: calendar.
    /// Typing `field:value` + Enter/space promotes to a chip here too, so a
    /// raw-text condition can grow structure. "Edit as Text" melts chips into
    /// raw query text — one-way, the search bar's own rule (no reverse parse).
    private var conditionEditor: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Text("Conditions").foregroundStyle(.secondary)
                FieldHelpDot(text: "Friendly search syntax — the same language as the search bar. Type a field like from: for suggestions, or use the slider button to browse filters.")
                Spacer()
                if !stagedChips.isEmpty {
                    TextPillButton(title: "Edit as Text", tint: .secondary) { meltStagedChips() }
                }
            }
            SearchConditionEditor(chips: $stagedChips, text: $stagedText,
                                  groupOps: $stagedGroupOps)
        }
        .padding(.vertical, 2)
    }

    /// The compiled, executable form of the staged definition — what Save
    /// stores in `condition` and what the preview evaluates.
    private var stagedConditionCompiled: String {
        stagedChips.isEmpty
            ? stagedText
            : state.compiledWorkflowCondition(chips: stagedChips, text: stagedText,
                                              groupOps: stagedGroupOps)
    }

    private func meltStagedChips() {
        stagedText = stagedConditionCompiled
        stagedChips = []
        stagedGroupOps = [:]
    }

    /// The hybrid move-picker's account branch: picking a folder inside a
    /// specific account also SCOPES the workflow to that inbox by adding a
    /// `to:<address>` term to the condition (as a chip when the condition is
    /// structured, as text otherwise). Idempotent per address.
    private func scopeCondition(toAccount address: String) {
        if stagedChips.contains(where: { $0.field == "to" && $0.value.caseInsensitiveCompare(address) == .orderedSame && !$0.negated }) { return }
        if stagedChips.isEmpty {
            guard stagedText.range(of: "to:\(address)", options: .caseInsensitive) == nil else { return }
            stagedText = (stagedText + " to:\(address)").trimmingCharacters(in: .whitespaces)
        } else {
            stagedChips.append(SearchChip(field: "to", value: address))
        }
    }

    private var actionsSection: some View {
        card("Actions — run in order") {
            if stagedDrafts.isEmpty {
                Text("No actions yet. A workflow can't be enabled until it does something.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach($stagedDrafts) { $draft in
                WorkflowActionDraftRow(draft: $draft,
                                       index: stagedDrafts.firstIndex(where: { $0.id == draft.id }) ?? 0,
                                       count: stagedDrafts.count,
                                       knownFolders: knownFolderNames,
                                       accountFolders: accountFolders,
                                       onScopeToAccount: { scopeCondition(toAccount: $0) },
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
        }
    }

    @ViewBuilder
    private func previewSection(_ workflow: Workflow) -> some View {
        card("Preview — what would happen") {
            if let preview {
                HStack {
                    Text("\(preview.totalMatches) matching message\(preview.totalMatches == 1 ? "" : "s") in the store")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if workflow.enabled && preview.totalMatches > 0 && !isDirty(workflow) {
                        TextPillButton(title: "Apply to these \(min(preview.totalMatches, AppState.workflowApplyCap)) message\(preview.totalMatches == 1 ? "" : "s")…",
                                       tint: Theme.accent) { applying = workflow }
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

    @ViewBuilder
    private func activitySection(_ workflow: Workflow) -> some View {
        let recent = state.workflowActivity.recent(for: workflow.id, limit: 10)
        if !recent.isEmpty {
            card("Recent activity") {
                ForEach(recent) { entry in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(entry.subject.isEmpty ? entry.messageID : entry.subject)
                                .font(.callout).lineLimit(1)
                            if entry.isBatchRun {
                                Text(entry.origin)
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 6).padding(.vertical, 1)
                                    .background(Capsule().fill(Color.secondary.opacity(0.15)))
                                    .foregroundStyle(.secondary)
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

    private var webhookHostsSection: some View {
        card("Webhook access") {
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

    /// The standard bottom bar: Discard / Save, always visible, enabled only
    /// while the staged definition differs from the saved one. Save is blocked
    /// (with the reasons shown) while any action draft is invalid.
    @ViewBuilder
    private func saveBar(_ workflow: Workflow) -> some View {
        let dirty = isDirty(workflow)
        let problems = draftProblems
        Divider()
        HStack(spacing: 10) {
            if dirty {
                Text(problems.first
                     ?? "Unsaved changes — the running workflow still uses the last saved version.")
                    .font(.caption)
                    .foregroundStyle(problems.isEmpty ? Color.secondary : .orange)
                    .lineLimit(1).truncationMode(.tail)
            }
            Spacer()
            Button("Discard Changes") { stageSelection() }
                .disabled(!dirty)
            Button("Save Changes") { saveStaged(workflow) }
                .buttonStyle(.borderedProminent)
                .disabled(!dirty || !problems.isEmpty)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
    }

    // MARK: - Plumbing

    private static let when: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .short
        f.timeStyle = .short
        return f
    }()

    /// Distinct folder names across every account, for the move action's
    /// "any account" branch (relative semantics, auto-created where missing).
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

    /// Per-account folder lists for the move picker's specific branch —
    /// picking one also scopes the condition to that inbox.
    private var accountFolders: [(address: String, folders: [String])] {
        state.accounts.map { account in
            (address: account.address,
             folders: state.folders(forAccountID: account.id).map(\.relativePath).sorted())
        }
    }

    private func addWorkflow() {
        let starter = state.createWorkflow(named: "New workflow",
                                           condition: "from:someone@example.com")
        selectedID = starter.id
    }

    private func delete(_ workflow: Workflow) {
        state.removeWorkflow(workflow.id)
        if selectedID == workflow.id { selectedID = state.editorWorkflows.first?.id }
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
        stagedTrigger = workflow.trigger
        if case .daily(let at) = workflow.effectiveSchedule { stagedScheduleAt = at }
        else { stagedScheduleAt = "17:00" }
        stagedChips = workflow.chips
        stagedGroupOps = workflow.groupOps
        // Raw workflows (MCP/JSON, or melted) carry no structured definition —
        // the condition string IS the editable text.
        stagedText = workflow.chips.isEmpty && workflow.text.isEmpty
            ? workflow.condition : workflow.text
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
        if stagedTrigger == .scheduled, !hasUnknownScheduleShape,
           WorkflowSchedule.parseTime(stagedScheduleAt) == nil {
            out.append("Schedule: time looks like 17:00 (24-hour clock)")
        }
        for (i, draft) in stagedDrafts.enumerated() {
            if let problem = draft.problem { out.append("Action \(i + 1): \(problem)") }
        }
        return out
    }

    /// What Save would store in `schedule` — nil off the scheduled trigger; a
    /// parked unknown shape passes through untouched (never rewritten).
    private func stagedSchedule(for workflow: Workflow) -> WorkflowSchedule? {
        switch stagedTrigger {
        case .scheduled:
            return hasUnknownScheduleShape ? workflow.schedule : .daily(at: stagedScheduleAt)
        case .unknown:
            return workflow.schedule   // parked trigger — keep whatever rode with it
        default:
            return nil
        }
    }

    private func isDirty(_ workflow: Workflow) -> Bool {
        // A scheduled workflow saved without a schedule key means the fallback
        // time — compare against that, so opening it isn't instantly "dirty".
        let savedSchedule = workflow.trigger == .scheduled ? workflow.effectiveSchedule
                                                           : workflow.schedule
        return stagedName != workflow.name
            || stagedTrigger != workflow.trigger
            || stagedSchedule(for: workflow) != savedSchedule
            || stagedConditionCompiled != workflow.condition
            || stagedChips != workflow.chips
            || stagedStop != workflow.stopProcessing
            || stagedActions != workflow.actions
            || !draftProblems.isEmpty   // invalid drafts are by definition unsaved work
    }

    private func saveStaged(_ workflow: Workflow) {
        guard draftProblems.isEmpty else { return }
        var w = workflow
        w.name = stagedName
        w.trigger = stagedTrigger
        w.schedule = stagedSchedule(for: workflow)
        w.condition = stagedConditionCompiled
        w.chips = stagedChips
        w.text = stagedChips.isEmpty ? "" : stagedText
        w.groupOps = stagedGroupOps
        w.stopProcessing = stagedStop
        w.actions = stagedActions
        state.updateWorkflow(w)
    }

    /// The preview re-evaluates 600ms after the last edit (the search bar's
    /// own debounce discipline; the queries are millisecond-cheap).
    private func schedulePreview() {
        previewTask?.cancel()
        guard let workflow = selected else { return }
        let staged = Workflow(id: workflow.id, name: stagedName, trigger: stagedTrigger,
                              condition: stagedConditionCompiled, actions: stagedActions)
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
        case llm = "Ask model"
        var id: String { rawValue }
    }
    enum ReminderMode: String, CaseIterable, Identifiable {
        case after = "After a delay"
        case at = "At a time"
        var id: String { rawValue }
    }
    /// One editable llm-field line (name + instruction + optional allowed
    /// values, comma-separated) — the ordered mirror of `WorkflowLLMField`.
    struct LLMFieldDraft: Identifiable, Equatable {
        let id = UUID()
        var name = ""
        var instruction = ""
        var choices = ""

        init(name: String = "", instruction: String = "", choices: String = "") {
            self.name = name
            self.instruction = instruction
            self.choices = choices
        }

        var choiceList: [String] {
            choices.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
        }

        var field: WorkflowLLMField {
            WorkflowLLMField(name: name.trimmingCharacters(in: .whitespaces),
                             instruction: instruction.trimmingCharacters(in: .whitespaces),
                             oneOf: choiceList.isEmpty ? nil : choiceList)
        }
    }

    /// The editor's prefill for a new llm action's prompt.
    static let llmPromptPrefill = "From: {{from}}\nSubject: {{subject}}\n\n{{body}}"

    let id = UUID()
    var kind: Kind
    var folder = ""
    var tagAdd = ""
    var tagRemove = ""
    /// Opt-out on the model-routing guard: allow tag names rendered from a
    /// free-form (non-choice) llm output; values are sanitized before applying.
    var tagFreeform = false
    var priority: NotificationPipeline.Priority = .standard
    var notifyBody = ""
    var notifySound = true
    var reminderMode: ReminderMode = .after
    var reminderValue = "2h"
    var url = ""
    var method = "POST"
    var body = ""
    // llm ("Ask model") params — the flat mirror of WorkflowAction.llm.
    var llmPrompt = ""
    var llmFields: [LLMFieldDraft] = []
    var llmGate = ""            // "" = off
    var llmOutput = "llm"
    var llmModel = ""           // "" = the assistant's model
    var llmScope: WorkflowLLMScope = .message
    /// Webhook headers aren't form-editable (JSON/Claude territory) but must
    /// survive an edit round-trip.
    var preservedHeaders: [String: String]?
    /// Set for actions this Vireo doesn't know — rendered read-only.
    var unknownType: String?

    init(kind: Kind) {
        self.kind = kind
        if kind == .llm { llmPrompt = Self.llmPromptPrefill }
    }

    init(action: WorkflowAction) {
        switch action {
        case .move(let f):        kind = .move; folder = f
        case .archive:            kind = .archive
        case .trash:              kind = .trash
        case .markSpam:           kind = .markSpam
        case .markRead:           kind = .markRead
        case .flag:               kind = .flag
        case .tag(let add, let remove, let freeform):
            kind = .tag
            tagAdd = add.joined(separator: " ")
            tagRemove = remove.joined(separator: " ")
            tagFreeform = freeform
        case .notify(let p, let b, let s):
            kind = .notify
            priority = p
            notifyBody = b ?? ""
            notifySound = s
        case .setReminder(let after, let at):
            kind = .setReminder
            if let at { reminderMode = .at; reminderValue = at }
            else { reminderMode = .after; reminderValue = after ?? "2h" }
        case .webhook(let u, let m, let b, let h):
            kind = .webhook
            url = u; method = m; body = b ?? ""; preservedHeaders = h
        case .llm(let prompt, let fields, let output, let gate, let model, let scope):
            kind = .llm
            llmPrompt = prompt
            llmFields = fields.map {
                LLMFieldDraft(name: $0.name, instruction: $0.instruction,
                              choices: ($0.oneOf ?? []).joined(separator: ", "))
            }
            llmGate = gate ?? ""
            llmOutput = output
            llmModel = model
            llmScope = scope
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
        case .tag:      return .tag(add: splitTags(tagAdd), remove: splitTags(tagRemove),
                                    freeform: tagFreeform)
        case .notify:   return .notify(priority: priority,
                                       body: notifyBody.isEmpty ? nil : notifyBody,
                                       sound: notifySound)
        case .setReminder:
            return reminderMode == .after
                ? .setReminder(after: reminderValue, at: nil)
                : .setReminder(after: nil, at: reminderValue)
        case .webhook:
            return .webhook(url: url, method: method,
                            body: body.isEmpty ? nil : body, headers: preservedHeaders)
        case .llm:
            return .llm(prompt: llmPrompt,
                        fields: llmFields.map(\.field),
                        output: llmOutput.trimmingCharacters(in: .whitespaces),
                        gate: llmGate.isEmpty ? nil : llmGate,
                        model: llmModel.trimmingCharacters(in: .whitespaces),
                        scope: llmScope)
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
        case .llm:
            return WorkflowLLM.validationProblem(prompt: llmPrompt,
                                                 fields: llmFields.map(\.field),
                                                 output: llmOutput.trimmingCharacters(in: .whitespaces),
                                                 gate: llmGate.isEmpty ? nil : llmGate,
                                                 scope: llmScope)
        default:
            return nil
        }
    }

    private func splitTags(_ s: String) -> [String] {
        s.split(whereSeparator: { $0 == " " || $0 == "," }).map(String.init)
    }
}

/// The search bar's chip band, re-hosted on LOCAL bindings for the workflow
/// condition editor — same grouping (include chips per field in one bordered
/// group with a clickable and/or connector, excludes as standalone red pills),
/// same `SearchChipView` pills, so a workflow's condition reads exactly like
/// the search that spawned it. Click toggles include↔exclude, ✕ removes.
struct WorkflowChipsStrip: View {
    @Binding var chips: [SearchChip]
    @Binding var groupOps: [String: String]
    /// The chip armed for two-step backspace deletion (rendered ringed).
    var armedID: UUID? = nil

    var body: some View {
        FlowLayout(spacing: 6) {
            ForEach(includeGroups, id: \.field) { group in
                if group.chips.count == 1 {
                    chipView(group.chips[0], showField: true)
                } else {
                    fieldGroup(group)
                }
            }
            ForEach(excludes) { chip in
                chipView(chip, showField: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private struct ChipGroup { let field: String; let chips: [SearchChip] }

    private var includeGroups: [ChipGroup] {
        var order: [String] = []
        var byField: [String: [SearchChip]] = [:]
        for chip in chips where !chip.negated {
            if byField[chip.field] == nil { order.append(chip.field) }
            byField[chip.field, default: []].append(chip)
        }
        return order.map { ChipGroup(field: $0, chips: byField[$0]!) }
    }

    private var excludes: [SearchChip] {
        chips.filter(\.negated)
    }

    private func operatorLabel(for field: String) -> String {
        groupOps[field] ?? SearchSuggestionEngine.defaultGroupOperator(for: field)
    }

    private func fieldGroup(_ group: ChipGroup) -> some View {
        HStack(spacing: 4) {
            Text(group.field + ":")
                .font(.caption.weight(.medium)).foregroundStyle(.secondary)
            ForEach(Array(group.chips.enumerated()), id: \.element.id) { index, chip in
                if index > 0 {
                    TextPillButton(title: operatorLabel(for: group.field),
                                   tint: Theme.accent, filled: true) {
                        groupOps[group.field] = operatorLabel(for: group.field) == "or" ? "and" : "or"
                    }
                    .help("Click to switch between OR and AND")
                }
                chipView(chip, showField: false)
            }
        }
        .padding(.horizontal, 6).padding(.vertical, 3)
        .background(RoundedRectangle(cornerRadius: Theme.controlRadius).fill(Color.secondary.opacity(0.07)))
        .overlay(RoundedRectangle(cornerRadius: Theme.controlRadius).stroke(.quaternary))
    }

    private func chipView(_ chip: SearchChip, showField: Bool) -> some View {
        SearchChipView(chip: chip, showField: showField, armed: chip.id == armedID,
                       toggle: {
                           if let i = chips.firstIndex(where: { $0.id == chip.id }) {
                               chips[i] = chip.toggled()
                           }
                       },
                       remove: { chips.removeAll { $0.id == chip.id } })
    }
}

/// One editable action row: kind picker + that kind's parameter fields,
/// reorder arrows and remove on hover.
struct WorkflowActionDraftRow: View {
    @Binding var draft: WorkflowActionDraft
    let index: Int
    let count: Int
    let knownFolders: [String]
    var accountFolders: [(address: String, folders: [String])] = []
    var onScopeToAccount: (String) -> Void = { _ in }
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
                             help: "Matched per receiving account and created there if missing (top-level names). Pick from a specific account below to also limit this workflow to that inbox.")
                Menu {
                    if !knownFolders.isEmpty {
                        Section("In whichever account receives the mail (created if missing)") {
                            ForEach(knownFolders, id: \.self) { name in
                                Button(name) { draft.folder = name }
                            }
                        }
                    }
                    if !accountFolders.isEmpty {
                        Section("In one specific account — also limits the workflow to it") {
                            ForEach(accountFolders, id: \.address) { account in
                                Menu(account.address) {
                                    ForEach(account.folders, id: \.self) { name in
                                        Button(name) {
                                            draft.folder = name
                                            onScopeToAccount(account.address)
                                        }
                                    }
                                }
                            }
                        }
                    }
                } label: {
                    Image(systemName: "folder")
                }
                .fixedSize()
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
            Toggle("Play a sound", isOn: $draft.notifySound)
                .disabled(draft.priority == .quiet)   // quiet never sounds
            LabeledField(label: "Message", text: $draft.notifyBody,
                         help: "Optional. Variables: {{subject}} {{from}} {{fromAddress}} {{to}} {{date}} {{snippet}} {{summary}} — {{sender}}/{{recipient}} work too, and {{summary|snippet}} falls back when no summary exists. Using {{summary}} waits for the assistant (up to 45s), so the banner lands a little later. E.g. “From Kess: {{subject}}”. Empty = “sender — subject”.")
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
                         help: "Optional. Variables: {{subject}} {{from}} {{fromAddress}} {{to}} {{date}} {{messageID}} {{snippet}} {{summary}} {{body}} (full plain text, capped ~8,000 chars) — {{sender}}/{{recipient}} work too, and {{summary|snippet}} falls back when no summary exists ({{summary}} waits for the assistant, up to 45s). When the content type is JSON (the default), values are JSON-escaped automatically — quotes and newlines in mail can't corrupt the payload. Single braces stay literal.")
        case .llm:
            llmParams
        case .archive, .trash, .markSpam, .markRead, .flag:
            EmptyView()
        }
    }

    /// The "Ask model" row's parameter stack (full UI lands with the consent
    /// step of this feature).
    @ViewBuilder private var llmParams: some View {
        EmptyView()
    }
}
