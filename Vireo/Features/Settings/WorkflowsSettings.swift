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
    @EnvironmentObject var folderStore: FolderStore
    @EnvironmentObject var assistant: AssistantEngine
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
    /// The staged definition the live `previewTask` was scheduled for — the
    /// same-request guard in `schedulePreview` (so the staged-field onChange
    /// cascade after a selection switch can't cancel its immediate query).
    @State private var previewRequest: Workflow?
    @State private var consentRequest: WorkflowConsentRequest?
    @State private var consentBudgetText = String(Workflow.defaultLLMBudget)
    @State private var deleting: Workflow?
    @State private var applying: Workflow?
    @State private var applyResult: String?
    /// Staged model-call budget (calls/day) shown in the Workflow card when
    /// the saved workflow already carries consent.
    @State private var stagedLLMBudget = Workflow.defaultLLMBudget
    /// User-draggable list width (the splitter), persisted.
    @AppStorage("workflowListWidth") private var listWidth = 240.0
    @State private var splitterBaseWidth: CGFloat?
    @State private var splitterCursorPushed = false

    /// One combined consent ask — webhook hosts and/or the model grant — so a
    /// workflow needing both gets ONE alert (sequential alerts on one node
    /// are the delete-confirm bug).
    struct WorkflowConsentRequest: Identifiable {
        var id: UUID { workflow.id }
        /// The workflow to enable — for the save-time flow this is the STAGED
        /// definition, persisted on either button (enabled on Allow, disabled
        /// on Cancel).
        let workflow: Workflow
        let hosts: [String]
        /// Whether the model grant (llmBudget) is being asked for.
        let llmAsk: Bool
        /// Save-time flow: Cancel still saves, but toggled OFF (no path lets
        /// an llm action run without this alert having been shown).
        var isSave = false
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
        // The consent gate (webhook hosts and/or the model grant) can open
        // from the list (enable toggle), the detail (pending-review Enable),
        // or Save adding a first llm action to an enabled workflow — it lives
        // up here, ALONE on this node: stacking alerts on one view is how the
        // delete confirm silently stopped presenting.
        .alert(consentTitle, isPresented: Binding(
                   get: { consentRequest != nil },
                   set: { if !$0 { cancelConsent() } }
               )) {
            if consentRequest?.llmAsk == true {
                TextField("Model calls per day", text: $consentBudgetText)
            }
            Button("Allow and Enable") { confirmConsent() }
            Button("Cancel", role: .cancel) { cancelConsent() }
        } message: {
            Text(consentMessage)
        }
    }

    private var consentTitle: String {
        guard let request = consentRequest else { return "" }
        if request.llmAsk && request.hosts.isEmpty {
            return "Allow “\(request.workflow.name)” to use your assistant model?"
        }
        if request.llmAsk {
            return "Allow “\(request.workflow.name)” to use your assistant model and webhooks?"
        }
        return "Allow webhooks to \(request.hosts.joined(separator: ", "))?"
    }

    /// One alert body listing every grant being made (§5). Plain about what
    /// leaves, where it goes, how much, and how to revoke.
    private var consentMessage: String {
        guard let request = consentRequest else { return "" }
        var parts: [String] = []
        if request.llmAsk {
            let host = URL(string: state.llm.baseURL)?.host ?? state.llm.baseURL
            let usesBody = WorkflowTemplate.uses(request.workflow, anyOf: ["body"])
            parts.append("When this workflow fires, Vireo sends the message details its prompt names\(usesBody ? " — including the full message text" : "") to your assistant server at \(host), up to \(consentBudgetText) model calls a day (change above).")
        }
        if !request.hosts.isEmpty {
            parts.append("Its webhook actions send an HTTPS request to \(request.hosts.joined(separator: ", ")) with the message details their templates name.")
        }
        parts.append("Nothing goes anywhere else. Revocable any time by disabling the workflow\(request.hosts.isEmpty ? "" : " or revoking the host under Webhook access").")
        return parts.joined(separator: " ")
    }

    private func confirmConsent() {
        guard let request = consentRequest else { return }
        consentRequest = nil
        state.authorizeWebhookHosts(request.hosts)
        var w = request.workflow
        if request.llmAsk {
            let raw = Int(consentBudgetText.filter(\.isNumber)) ?? Workflow.defaultLLMBudget
            w.llmBudget = min(max(raw, Workflow.llmBudgetRange.lowerBound),
                              Workflow.llmBudgetRange.upperBound)
        }
        w.enabled = true
        w.pendingReview = false
        state.updateWorkflow(w)
        if request.isSave { stageSelection() }
    }

    private func cancelConsent() {
        guard let request = consentRequest else { return }
        consentRequest = nil
        guard request.isSave else { return }
        // The save-time flow still saves the edit — toggled OFF, so the new
        // llm action can never run without the alert having been accepted.
        var w = request.workflow
        w.enabled = false
        state.updateWorkflow(w)
        stageSelection()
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
                } else if let budget = workflow.llmBudget, workflow.hasLLMActions,
                          state.workflowState.llmCallsToday(workflow.id) >= budget {
                    Text("Model budget reached today")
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
                Text("Runs every action on the messages shown in the preview — logged, undoable as one group (⌘Z). Webhook firings are capped at \(AppState.workflowApplyWebhookCap) per apply.\(applyLLMNote(workflow))")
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

            // Model budget (§5): shown whenever the staged actions ask the
            // model. The stored budget IS the consent — while unapproved,
            // the caption explains that enabling grants it.
            if stagedDrafts.contains(where: { $0.kind == .llm }) {
                if workflow.llmBudget != nil {
                    HStack(spacing: 10) {
                        Text("Model budget").foregroundStyle(.secondary)
                        FieldHelpDot(text: "Model calls this workflow may make per day (\(Workflow.llmBudgetRange.lowerBound)–\(Workflow.llmBudgetRange.upperBound)). When it's spent, “Ask model” actions skip with a receipt until tomorrow — never a banner storm. The count survives disable/enable.")
                        Spacer()
                        Stepper(value: $stagedLLMBudget, in: Workflow.llmBudgetRange, step: 5) {
                            Text("\(stagedLLMBudget) calls/day").monospacedDigit()
                        }
                        .fixedSize()
                    }
                    Text("\(state.workflowState.llmCallsToday(workflow.id)) of \(workflow.llmBudget ?? 0) model calls today")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("Model use is approved when you enable the workflow — you'll set the daily call budget there.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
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
                    .fixedSize(horizontal: false, vertical: true)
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
                // Query-voice for the scheduled trigger (Amendment 2): a
                // daily run FINDS matching mail; nothing "arrives".
                Text(stagedTrigger == .scheduled ? "Find" : "Conditions").foregroundStyle(.secondary)
                FieldHelpDot(text: "Friendly search syntax — the same language as the search bar. Type a field like from: for suggestions, or use the slider button to browse filters.")
                Spacer()
                if !stagedChips.isEmpty {
                    TextPillButton(title: "Edit as Text", tint: .secondary) { meltStagedChips() }
                }
            }
            SearchConditionEditor(chips: $stagedChips, text: $stagedText,
                                  groupOps: $stagedGroupOps)
            if stagedTrigger == .scheduled {
                Text("Each day at \(stagedScheduleAt), finds every message matching this and runs the actions on the result. Notifications batch into one banner; no matches means no actions run.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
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
                                       trigger: stagedTrigger,
                                       models: assistant.availableModels,
                                       showLLMOutputField: stagedDrafts.filter { $0.kind == .llm }.count > 1,
                                       assistantConfigured: state.llm.isConfigured,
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
            ForEach(draftWarnings, id: \.self) { warning in
                Text(warning).font(.caption).foregroundStyle(.orange)
            }
        }
        .onChange(of: stagedDrafts.contains { $0.kind == .llm }) { _, hasLLM in
            // Warm the model picker the first time an "Ask model" row appears.
            if hasLLM, assistant.availableModels.isEmpty, state.llm.isConfigured {
                Task { _ = await assistant.syncLLMModels() }
            }
        }
    }

    /// Non-blocking nudges under the actions card (design §8): reads above
    /// the producer, unconfigured assistant.
    private var draftWarnings: [String] {
        var out = WorkflowLLM.orderingWarnings(actions: stagedActions)
        if stagedDrafts.contains(where: { $0.kind == .llm }), !state.llm.isConfigured {
            out.append("“Ask model” actions are skipped until Settings ▸ Assistant is set up.")
        }
        return out
    }

    @ViewBuilder
    private func previewSection(_ workflow: Workflow) -> some View {
        card("Preview — what would happen") {
            if let preview {
                if stagedTrigger == .scheduled {
                    Text("What today's \(stagedScheduleAt) run would find and act on.")
                        .font(.caption).foregroundStyle(.secondary)
                }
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
                            Text(item.thread.dateRelativeDisplay)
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
                if stagedDrafts.contains(where: { $0.kind == .llm }) {
                    Text("Model outputs aren't simulated in preview — templates that use them show their fallback.")
                        .font(.caption).foregroundStyle(.tertiary)
                }
            } else {
                WorkflowPreviewLoadingRow()
            }
        }
    }

    @ViewBuilder
    private func activitySection(_ workflow: Workflow) -> some View {
        let recent = state.workflowActivity.recent(for: workflow.id, limit: 10)
        if !recent.isEmpty {
            card("Recent activity") {
                // The cross-workflow trace viewer lives in the main window's
                // assistant panel (Workflow activity tab) — this jumps there.
                HStack {
                    Spacer()
                    TextPillButton(title: "View all activity", tint: .secondary) {
                        state.requestedAssistantPane = .tab(.workflows)
                        state.showAssistantDrawer = true
                        // Settings is its own window; the panel is in the main one.
                        NSApp.windows.first { $0.frameAutosaveName == "VireoMain" }?
                            .makeKeyAndOrderFront(nil)
                        NSApp.activate(ignoringOtherApps: true)
                    }
                }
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
        guard let workflow = selected else {
            previewTask?.cancel()
            previewRequest = nil
            preview = nil
            return
        }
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
        stagedLLMBudget = workflow.llmBudget ?? Workflow.defaultLLMBudget
        applyResult = nil
        // No debounce here: staging is a discrete act (a selection click,
        // Discard, a save landing) — the 600ms coalesce is for keystrokes.
        // schedulePreview clears the stale pane synchronously when the
        // definition actually changed, so the old workflow's sample messages
        // never linger under the new one's editor.
        schedulePreview(debounce: false)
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
        // Cross-action llm rules (the model-routing guard, duplicate output
        // names) — only checkable over the whole array.
        if out.isEmpty, let routing = WorkflowLLM.routingProblem(actions: stagedActions) {
            out.append(routing)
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
            || (workflow.llmBudget != nil && stagedLLMBudget != workflow.llmBudget)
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
        if !w.hasLLMActions {
            // Removing the last llm action revokes the grant — re-adding one
            // later must re-consent.
            w.llmBudget = nil
        } else if w.llmBudget != nil {
            w.llmBudget = min(max(stagedLLMBudget, Workflow.llmBudgetRange.lowerBound),
                              Workflow.llmBudgetRange.upperBound)
        }
        // Saving a FIRST llm action into an ENABLED workflow routes through
        // the consent alert before persisting; Cancel saves it toggled off.
        if w.enabled, w.hasLLMActions, w.llmBudget == nil {
            consentBudgetText = String(Workflow.defaultLLMBudget)
            consentRequest = WorkflowConsentRequest(workflow: w, hosts: [], llmAsk: true, isSave: true)
            return
        }
        state.updateWorkflow(w)
    }

    /// The preview re-evaluates 600ms after the last edit (the search bar's
    /// own debounce discipline; the queries are millisecond-cheap). A staging
    /// pass (selection switch, Discard, save landing) passes `debounce: false`
    /// — the stale pane clears synchronously and the query runs now. The
    /// same-request guard absorbs the staged-field onChange cascade that fires
    /// right after staging, so it can't cancel that immediate query back into
    /// a 600ms wait; `force` bypasses the guard for a same-definition refresh
    /// (after a retroactive apply changes what matches).
    private func schedulePreview(debounce: Bool = true, force: Bool = false) {
        guard let workflow = selected else { return }
        let staged = Workflow(id: workflow.id, name: stagedName, trigger: stagedTrigger,
                              condition: stagedConditionCompiled, actions: stagedActions)
        guard force || staged != previewRequest else { return }
        previewRequest = staged
        previewTask?.cancel()
        if !debounce {
            // Selection changed (or the definition reverted/landed): the
            // shown entries belong to another definition — clear them now;
            // the card's loading row covers the genuinely-async gap.
            preview = nil
        }
        previewTask = Task {
            if debounce {
                try? await Task.sleep(for: .milliseconds(600))
                guard !Task.isCancelled else { return }
            }
            let result = await state.workflowPreview(for: staged, displayLimit: 25)
            // Cancellation covers scheduling races; the identity check covers
            // completion order — a slow older query must never paint a newer
            // selection's pane.
            guard !Task.isCancelled, staged.id == selectedID else { return }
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
        // One rulebook with MCP's enable_workflow (WorkflowEnableRule): hard
        // blockers stay silent (the toggle is disabled for them anyway);
        // consent blockers open the alert. Budget presence IS consent:
        // enabling a workflow with llm actions and no stored budget must
        // pass the alert first.
        let blockers = WorkflowEnableRule.blockers(for: workflow,
                                                   authorizedHosts: state.authorizedWebhookHosts)
        guard !blockers.emptyActions, !blockers.needsNewerVireo else { return }
        guard !blockers.needsConsent else {
            consentBudgetText = String(Workflow.defaultLLMBudget)
            consentRequest = WorkflowConsentRequest(workflow: workflow,
                                                    hosts: blockers.missingHosts,
                                                    llmAsk: blockers.needsLLMBudget)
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

    /// The apply confirmation's model-call line (§5): states the real ceiling
    /// — the per-run cap or what's left of today's budget, whichever is less.
    private func applyLLMNote(_ workflow: Workflow) -> String {
        guard workflow.hasLLMActions else { return "" }
        guard let budget = workflow.llmBudget else {
            return " “Ask model” actions skip — model use isn't approved."
        }
        let remaining = max(budget - state.workflowState.llmCallsToday(workflow.id), 0)
        let allowed = min(AppState.workflowApplyLLMCap, remaining)
        return " Includes up to \(allowed) model call\(allowed == 1 ? "" : "s"); further matches skip the model step."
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
            // Same staged definition, different store contents now — force
            // past the same-request guard so the counts refresh.
            schedulePreview(force: true)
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
        case addToFolder = "Add to folder"
        case removeFromFolder = "Remove from folder"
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
    /// The original JSON of an action type this build doesn't know, kept so a
    /// round-trip through the editor is lossless (see `WorkflowAction.unknown`).
    var unknownRaw: JSONValue?

    init(kind: Kind) {
        self.kind = kind
        if kind == .llm { llmPrompt = Self.llmPromptPrefill }
    }

    init(action: WorkflowAction) {
        switch action {
        case .move(let f):        kind = .move; folder = f
        case .addToFolder(let l):    kind = .addToFolder; folder = l
        case .removeFromFolder(let l): kind = .removeFromFolder; folder = l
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
        case .unknown(let type, let raw):
            kind = .archive   // placeholder; never used while unknownType is set
            unknownType = type
            unknownRaw = raw
        }
    }

    /// nil while the draft is invalid (see `problem`).
    var action: WorkflowAction? {
        // Hand the original object back untouched, so editing a config that
        // contains a NEWER action type can't strip its parameters.
        if let unknownType { return .unknown(type: unknownType, raw: unknownRaw) }
        guard problem == nil else { return nil }
        switch kind {
        case .move:     return .move(folder: folder.trimmingCharacters(in: .whitespaces))
        case .addToFolder: return .addToFolder(label: folder.trimmingCharacters(in: .whitespaces))
        case .removeFromFolder: return .removeFromFolder(label: folder.trimmingCharacters(in: .whitespaces))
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
        case .addToFolder where folder.trimmingCharacters(in: .whitespaces).isEmpty:
            return "pick a folder to add to"
        case .removeFromFolder where folder.trimmingCharacters(in: .whitespaces).isEmpty:
            return "pick a folder to remove from"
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

/// The Preview card's loading state. The row itself renders immediately (so
/// the card keeps its height and the stale entries are visibly gone), but the
/// spinner holds off ~150ms — the queries are usually millisecond-cheap, and a
/// loader that only flashes for a frame reads as flicker (DESIGN.md: loading
/// states are for genuinely-async gaps).
private struct WorkflowPreviewLoadingRow: View {
    @State private var showSpinner = false

    private static let spinnerGraceMilliseconds = 150

    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("Evaluating against your mail…")
                .font(.caption).foregroundStyle(.secondary)
        }
        .opacity(showSpinner ? 1 : 0)
        .task {
            try? await Task.sleep(for: .milliseconds(Self.spinnerGraceMilliseconds))
            showSpinner = true
        }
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
        // fitsWidth: the editor is a full-width card (not the search bar's
        // one-line field), so a field group wider than the card wraps its
        // pills instead of bleeding off the right edge.
        FlowLayout(spacing: 6, fitsWidth: true) {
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

    /// The group's interior WRAPS (label, pills, and or/and connectors as
    /// whole items) when it outgrows the card, growing the bordered box down.
    private func fieldGroup(_ group: ChipGroup) -> some View {
        FlowLayout(spacing: 4, fitsWidth: true) {
            Text(group.field + ":")
                .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                .padding(.vertical, 3)   // match the pills' height so rows align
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
    // "Ask model" context from the hosting editor: the staged trigger (the
    // scope picker only shows on `scheduled`), the assistant's model list,
    // whether a SECOND llm action exists (the output-name field only shows
    // then — keep the common case one-field simple), whether the assistant
    // is configured at all, and whether any tag param references a template.
    var trigger: WorkflowTrigger = .messageReceived
    var models: [String] = []
    var showLLMOutputField = false
    var assistantConfigured = true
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

    /// The folder/label field + hybrid picker, shared by `move`, `addToFolder`
    /// and `removeFromFolder` — one question ("which folder"), one control.
    @ViewBuilder private func folderPickerField(label: String, glyph: String,
                                                help: String) -> some View {
        HStack(spacing: 6) {
            LabeledField(label: label, text: $draft.folder, help: help)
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
                Image(systemName: glyph)
            }
            .fixedSize()
        }
    }

    @ViewBuilder private var params: some View {
        switch draft.kind {
        case .move:
            folderPickerField(
                label: "Folder", glyph: "folder",
                help: "Matched per receiving account and created there if missing. Pick from a specific account below to also limit this workflow to that inbox.")
        // Labels reuse the move picker verbatim — same question ("which
        // folder"), same per-account resolution, same auto-create policy.
        case .addToFolder:
            folderPickerField(
                label: "Folder", glyph: "tag",
                help: "Applied on top of wherever the mail already is — it is not moved. Use a slash for a subfolder, like “Work/Clients”. Created in the receiving account if missing.")
        case .removeFromFolder:
            folderPickerField(
                label: "Folder", glyph: "tag.slash",
                help: "Removes just this label; the message keeps its other labels. Refused when it would delete the message's only copy.")
        case .tag:
            LabeledField(label: "Add tags", text: $draft.tagAdd,
                         help: "Raw notmuch tags, space-separated — they feed Nests and queries. Variables work here too ({{llm.category}} from an earlier “Ask model” action) — templated names need that field to carry allowed values unless you allow free-form below.")
            LabeledField(label: "Remove tags", text: $draft.tagRemove)
            if draft.tagAdd.contains("{{") || draft.tagRemove.contains("{{") {
                Toggle("Allow free-form tag names from the model", isOn: $draft.tagFreeform)
                    .help("Off (default): a templated tag name must come from a field with allowed values, so the model can't invent tags. On: any model answer becomes a tag, sanitized to the tag charset — a stray tag is recoverable, so this is allowed where free-form folders are not.")
            }
        case .notify:
            LabeledCapsulePicker(label: "Priority", selection: $draft.priority,
                                 options: NotificationPipeline.Priority.allCases) { Text($0.label) }
            Toggle("Play a sound", isOn: $draft.notifySound)
                .disabled(draft.priority == .quiet)   // quiet never sounds
            LabeledField(label: "Message", text: $draft.notifyBody,
                         help: "Optional. Variables: {{subject}} {{from}} {{fromAddress}} {{to}} {{date}} {{snippet}} {{summary}} — {{sender}}/{{recipient}} work too, and {{summary|snippet}} falls back when no summary exists. {{llm}} / {{llm.field}} read an earlier “Ask model” action's answer (empty until it runs). {{count}} and {{matches}} only have values in batched/scheduled runs (empty otherwise; chains apply) — e.g. “{{count}} newsletters today:\\n{{matches}}”. Using {{summary}} waits for the assistant (up to 45s), so the banner lands a little later. Empty = “sender — subject”.")
        case .setReminder:
            LabeledCapsulePicker(label: "Remind", selection: $draft.reminderMode,
                                 options: WorkflowActionDraft.ReminderMode.allCases) { Text($0.rawValue) }
            LabeledField(label: draft.reminderMode == .after ? "Delay" : "Time",
                         text: $draft.reminderValue,
                         help: draft.reminderMode == .after ? "30m, 2h, or 1d" : "24-hour clock, e.g. 18:00")
        case .webhook:
            LabeledField(label: "URL", text: $draft.url,
                         help: "HTTPS only. The host must be authorized when you enable the workflow.")
            LabeledCapsulePicker(label: "Method", selection: $draft.method,
                                 options: ["POST", "PUT", "GET"]) { Text($0) }
            LabeledField(label: "Body", text: $draft.body,
                         help: "Optional. Variables: {{subject}} {{from}} {{fromAddress}} {{to}} {{date}} {{messageID}} {{snippet}} {{summary}} {{body}} (full plain text, capped ~8,000 chars) — {{sender}}/{{recipient}} work too, and {{summary|snippet}} falls back when no summary exists ({{summary}} waits for the assistant, up to 45s). {{llm}} / {{llm.field}} read an earlier “Ask model” action's answer; {{count}} and {{matches}} only have values in batched/scheduled runs (empty otherwise). When the content type is JSON (the default), values are JSON-escaped automatically — quotes and newlines in mail can't corrupt the payload. Single braces stay literal.")
        case .llm:
            llmParams
        case .archive, .trash, .markSpam, .markRead, .flag:
            EmptyView()
        }
    }

    /// The "Ask model" row's parameter stack: prompt, declared fields
    /// (name + instruction + optional allowed values), gate, model, scope
    /// (scheduled only), output name (only when a second llm action exists).
    @ViewBuilder private var llmParams: some View {
        if !assistantConfigured {
            Text("This action is skipped until Settings ▸ Assistant is set up.")
                .font(.caption).foregroundStyle(.orange)
        }
        LabeledField(label: "Prompt", text: $draft.llmPrompt,
                     help: "What the model is asked, rendered per message. Variables: {{subject}} {{from}} {{fromAddress}} {{to}} {{date}} {{snippet}} {{summary}} {{body}} — chains like {{summary|snippet}} fall back. Using {{body}} sends the full message text (≈8,000 chars) to your assistant server; nothing the prompt doesn't name ever leaves.",
                     multiline: true)
        ForEach($draft.llmFields) { $field in
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    TextField("field name", text: $field.name)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 120)
                    TextField("what the model should extract or decide", text: $field.instruction)
                        .textFieldStyle(.roundedBorder)
                    HoverIconButton(size: CGSize(width: 20, height: 20),
                                    action: { draft.llmFields.removeAll { $0.id == field.id } }) {
                        Image(systemName: "xmark").font(.caption2).foregroundStyle(.red)
                    }
                }
                HStack(spacing: 6) {
                    TextField("allowed values, comma-separated (optional — required to route a move)",
                              text: $field.choices)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption)
                    // 0.0.39: seed the choice list from an account's REAL folders —
                    // the hard rule says a model-routed move must pick from a
                    // oneOf, and hand-typing folder paths invites typos the
                    // engine then rejects to "".
                    if !accountFolders.isEmpty {
                        Menu {
                            ForEach(accountFolders, id: \.address) { entry in
                                Button("\(entry.address) (\(entry.folders.count) folders)") {
                                    field.choices = entry.folders.joined(separator: ", ")
                                }
                            }
                        } label: {
                            Label("Seed from folders", systemImage: "folder.badge.plus")
                                .font(.caption)
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        .help("Fill the allowed values with an account's scanned folders, so the model can only answer with a folder that exists.")
                    }
                }
                .padding(.leading, 126)
            }
        }
        HStack {
            Button {
                draft.llmFields.append(WorkflowActionDraft.LLMFieldDraft())
            } label: { Label("Add Field", systemImage: "plus").font(.caption) }
            .buttonStyle(.borderless)
            Spacer()
            if draft.llmFields.isEmpty {
                Text("No fields = one free-text answer; later actions read it with {{\(draft.llmOutput.isEmpty ? "llm" : draft.llmOutput)}}.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("Later actions read {{\(draft.llmOutput.isEmpty ? "llm" : draft.llmOutput).\(draft.llmFields.first?.field.name.isEmpty == false ? draft.llmFields[0].field.name : "field")}} etc.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        if !draft.llmFields.isEmpty {
            LabeledPicker(label: "Gate", selection: $draft.llmGate,
                          help: "Name ONE field the model answers true/false. When it answers false — or the call fails, times out, or the budget is spent — the workflow's REMAINING actions are skipped for that message. Fail closed: an unreachable model never degrades into “route everything”.") {
                Text("Off").tag("")
                ForEach(draft.llmFields.map(\.field.name).filter { !$0.isEmpty }, id: \.self) {
                    Text("\($0)").tag($0)
                }
            }
        }
        LabeledPicker(label: "Model",
                      selection: $draft.llmModel,
                      help: "Runs on the assistant server from Settings ▸ Assistant — never a different server. Pick a different installed model, or keep the assistant's default.") {
            Text("Assistant model (default)").tag("")
            if !draft.llmModel.isEmpty, !models.contains(draft.llmModel) {
                Text(draft.llmModel).tag(draft.llmModel)
            }
            ForEach(models, id: \.self) { Text($0).tag($0) }
        }
        if trigger == .scheduled {
            LabeledPicker(label: "Scope", selection: $draft.llmScope,
                          help: "Per message: one model call for each match. Per run: ONE call over the whole run's matches — the digest shape; the answer binds into the batched notification body ({{\(draft.llmOutput.isEmpty ? "llm" : draft.llmOutput)}}).") {
                Text("Each message").tag(WorkflowLLMScope.message)
                Text("Once per run (digest)").tag(WorkflowLLMScope.run)
            }
        }
        if showLLMOutputField || draft.llmOutput != "llm" {
            LabeledField(label: "Output name", text: $draft.llmOutput,
                         help: "The namespace later actions read this answer under ({{name}} / {{name.field}}). Only needs changing when a workflow has two “Ask model” actions.")
        }
    }
}
