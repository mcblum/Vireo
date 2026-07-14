import SwiftUI

/// Settings with two surfaces over the same config: a GUI (Accounts + Servers)
/// for everyone, and a raw JSON editor for power users (the VSCode model).
struct SettingsView: View {
    enum Tab: String, CaseIterable, Identifiable {
        case accounts = "Accounts", servers = "Servers", folders = "Folders"
        case groups = "Groups", signatures = "Signatures"
        case appearance = "Appearance", updates = "Updates"
        case spam = "Spam", assistant = "Assistant", workflows = "Workflows"
        case notifications = "Notifications", mcp = "MCP"
        case diagnostics = "Diagnostics", advanced = "Advanced"
        var id: String { rawValue }

        var icon: String {
            switch self {
            case .accounts:      "at"
            case .servers:       "server.rack"
            case .folders:       "folder"
            case .groups:        "rectangle.3.group"
            case .signatures:    "signature"
            case .appearance:    "circle.lefthalf.filled"
            case .updates:       "arrow.down.circle"
            case .spam:          "hand.raised"
            case .assistant:     "sparkles"
            case .workflows:     "arrow.trianglehead.branch"
            case .notifications: "bell"
            case .mcp:           "puzzlepiece.extension"
            case .diagnostics:   "ladybug"
            case .advanced:      "slider.horizontal.3"
            }
        }

        /// Sidebar grouping (System Settings style). Order + membership drive the list;
        /// every case must appear in exactly one section (checked by SettingsTabTests).
        static let sections: [(title: String, tabs: [Tab])] = [
            ("App",                     [.appearance, .updates]),
            ("Mail",                    [.accounts, .servers, .folders, .groups]),
            ("Composing",               [.signatures]),
            ("Filtering",               [.spam, .assistant, .workflows]),
            ("Notifications & Access",  [.notifications, .mcp]),
            ("Privacy & Advanced",      [.diagnostics, .advanced]),
        ]
    }
    @State private var tab: Tab = .accounts
    @EnvironmentObject var state: AppState

    var body: some View {
        // A source-list sidebar (like macOS System Settings) instead of a single wide
        // segmented bar — that bar held all 11 panes in one row and bled off the
        // window's edges the moment it was narrowed. NavigationSplitView gives the
        // native sidebar (vibrancy, accent selection, collapse) with a flexible detail;
        // the detail is selection-driven (not NavigationLink) so `content` switches on
        // `tab`, and each pane keeps its own inner layout (e.g. Signatures' list+editor).
        NavigationSplitView {
            List(selection: $tab) {
                ForEach(Tab.sections, id: \.title) { section in
                    Section(section.title) {
                        ForEach(section.tabs) { t in
                            Label(t.rawValue, systemImage: t.icon).tag(t)
                        }
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 190, ideal: 212, max: 240)
        } detail: {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationSplitViewStyle(.balanced)
        // Deep-link support: land on the pane a caller requested (e.g. the
        // Assistant panel's setup CTA), then clear the request.
        .onAppear(perform: consumeRequestedTab)
        .onChange(of: state.requestedSettingsTab) { consumeRequestedTab() }
    }

    private func consumeRequestedTab() {
        guard let requested = state.requestedSettingsTab else { return }
        tab = requested
        state.requestedSettingsTab = nil
    }

    @ViewBuilder private var content: some View {
        switch tab {
        case .accounts:  AccountsSettings()
        case .servers:   ServersSettings()
        case .folders:   FoldersSettings()
        case .groups:    GroupsSettings()
        case .signatures: SignaturesSettings()
        case .appearance: AppearanceSettings()
        case .updates:    UpdatesSettings()
        case .spam:      SpamSettings(openAssistant: { tab = .assistant })
        case .assistant: AssistantSettings(openSpam: { tab = .spam })
        case .workflows: WorkflowsSettings()
        case .notifications: NotificationSettings()
        case .mcp:       MCPSettings()
        case .diagnostics: DiagnosticsSettings()
        case .advanced:  AdvancedSettings()
        }
    }
}

// MARK: - Spam filtering

private struct SpamSettings: View {
    @EnvironmentObject var state: AppState
    var openAssistant: () -> Void

    /// Assistant status for the cross-link row, by mode.
    private var assistantStatus: (text: String, color: Color) {
        guard state.llm.isConfigured && state.llm.spamDetection else { return ("Off", .secondary) }
        switch state.llm.mode {
        case .fullAuto:     return ("Full auto — \(state.llm.model)", .green)
        case .confirmFirst: return ("Confirm first — \(state.llm.model)", .blue)
        case .previewOnly:  return ("Preview only — \(state.llm.model)", .orange)
        }
    }

    var body: some View {
        Form {
            Section("Spam filter") {
                // Control + its tip share ONE form row: grouped forms ignore
                // .listRowSeparator, so a sibling-row tip always draws a
                // hairline above itself. (Same pattern for every tip below.)
                VStack(alignment: .leading, spacing: 6) {
                    Toggle("Filter spam", isOn: Binding(
                        get: { state.spamFilteringEnabled },
                        set: { on in state.spamFilteringEnabled = on; if on { state.refreshMail() } }
                    ))
                    Tip("Learns from your own mail with a local Bayesian filter (bogofilter) — nothing leaves your Mac. New mail your server already filed as spam is honored automatically; marking messages Spam / Not Spam trains both Vireo and your mail server.", icon: "graduationcap")
                }
                Button("Retrain from my mail") { state.retrainSpamFilter() }
            }

            SenderRulesSection(store: state.senderRules)

            ScreeningOverridesSection(store: state.senderOverrides)

            // Cross-link to the Assistant: an optional LLM layer on top of the filter.
            Section("AI-backed detection") {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Image(systemName: "sparkles").foregroundStyle(assistantStatus.color)
                        Text(assistantStatus.text)
                        Spacer(minLength: 8)
                        Button(state.llm.enabled ? "Configure…" : "Set Up…") { openAssistant() }
                    }
                    Tip("A local AI assistant can catch phishing and scams the Bayesian filter misses, on top of the filter above.", icon: "sparkles")
                }
            }
        }
        .formStyle(.grouped)
        .padding()
    }
}

// MARK: - Sender rules (the per-address ham/spam gate)

/// Editable view of the sender rules — the user's per-address decisions, both
/// directions. A trusted (ham) sender is never spam and never reaches the LLM;
/// a spam-ruled sender files straight to Spam without costing a model call.
/// Your Contacts + everyone you've emailed are trusted implicitly (not listed
/// here); this lists the rulings made by hand or by marking mail Spam /
/// Not Spam, and lets you remove them.
private struct SenderRulesSection: View {
    @EnvironmentObject var state: AppState
    @ObservedObject var store: SenderRuleStore
    @State private var newAddress = ""
    @State private var newIsSpam = false
    @State private var searchText = ""

    /// The explicit rulings, narrowed by the search box (case-insensitive substring).
    private var filtered: [(address: String, rule: SenderRule)] {
        let q = searchText.trimmingCharacters(in: .whitespaces).lowercased()
        return q.isEmpty ? store.explicit : store.explicit.filter { $0.address.contains(q) }
    }

    var body: some View {
        Section("Sender rules") {
            Tip("Your per-sender decisions. Mail from a **trusted** sender is never marked spam and never sent to the AI assistant; mail from a **spam** sender files straight to Spam. Everyone in your Contacts and everyone you've emailed is trusted automatically; marking a message **Spam** / **Not Spam** adds its sender here permanently.", icon: "person.crop.circle.badge.checkmark")

            HStack {
                TextField("Add an email address", text: $newAddress, prompt: Text("name@example.com"))
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(add)
                Picker("", selection: $newIsSpam) {
                    Text("Trusted").tag(false)
                    Text("Spam").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                Button("Add", action: add)
                    .disabled(!newAddress.contains("@"))
            }

            if store.explicit.isEmpty {
                Text("No rules yet.").font(.caption).foregroundStyle(.tertiary)
            } else {
                // Search + count above a fixed-height scrolling box, so a long list
                // never balloons the settings form.
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").font(.caption).foregroundStyle(.secondary)
                    TextField("Search", text: $searchText, prompt: Text("Search sender rules"))
                        .textFieldStyle(.plain)
                    if !searchText.isEmpty {
                        Button { searchText = "" } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer(minLength: 8)
                    Text("\(store.explicit.count)").font(.caption).foregroundStyle(.tertiary).monospacedDigit()
                }

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(filtered, id: \.address) { item in
                            SenderRuleRow(address: item.address, rule: item.rule) {
                                state.removeSenderRule(item.address)
                            }
                            Divider()
                        }
                        if filtered.isEmpty {
                            Text("No matches").font(.caption).foregroundStyle(.tertiary)
                                .padding(.vertical, 6).padding(.horizontal, 8)
                        }
                    }
                }
                .frame(height: 160)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.06)))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.secondary.opacity(0.20)))
            }
        }
    }

    private func add() {
        let a = newAddress.trimmingCharacters(in: .whitespaces)
        guard a.contains("@") else { return }
        if newIsSpam { state.ruleSenderSpam(a) } else { state.trustSender(a) }
        newAddress = ""
        searchText = ""   // make the just-added address visible in the box
    }
}

/// One ruling row: address, ham/spam badge, the why (reason + date), remove.
private struct SenderRuleRow: View {
    let address: String
    let rule: SenderRule
    let onRemove: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(address).lineLimit(1).truncationMode(.middle)
            Text(rule.isSpam ? "Spam" : "Trusted")
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 6).padding(.vertical, 1)
                .background(Capsule().fill(rule.isSpam ? Color.orange.opacity(0.18) : Color.green.opacity(0.15)))
                .foregroundStyle(rule.isSpam ? .orange : .green)
            if let reason = rule.reason, !reason.isEmpty {
                Text(reason).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.tail)
                    .help(reason)
            }
            Spacer(minLength: 8)
            Text(rule.date, format: .dateTime.day().month().year())
                .font(.caption).foregroundStyle(.tertiary)
            Button(action: onRemove) {
                Image(systemName: "minus.circle.fill").foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help("Remove this rule")
        }
        .padding(.vertical, 4).padding(.horizontal, 8)
    }
}

// MARK: - Screening overrides (the is:human correction loop)

/// The per-sender screening verdicts recorded via right-click → "Treat Sender
/// as Automated / as a Person". Overrides beat the header heuristics — this is
/// how self-hosted services (Rallly, a NAS) that read as people get corrected,
/// and how a person whose mail carries bulk headers gets rescued.
private struct ScreeningOverridesSection: View {
    @EnvironmentObject var state: AppState
    @ObservedObject var store: SenderOverrideStore
    @State private var newAddress = ""
    @State private var newVerdict: SenderOverrideStore.Verdict = .automated

    private var sorted: [(address: String, verdict: SenderOverrideStore.Verdict)] {
        store.overrides.sorted { $0.key < $1.key }.map { (address: $0.key, verdict: $0.value) }
    }

    var body: some View {
        Section("Screening overrides") {
            Tip("Screening sorts mail into people and machinery from its headers (the tags behind **is:human**). When it gets a sender wrong, right-click a message → **Treat Sender as Automated / as a Person** — or add the address here. Your verdict always wins.", icon: "person.2")

            HStack {
                TextField("Add an email address", text: $newAddress, prompt: Text("name@example.com"))
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(add)
                Picker("", selection: $newVerdict) {
                    Text("Automated").tag(SenderOverrideStore.Verdict.automated)
                    Text("A Person").tag(SenderOverrideStore.Verdict.person)
                }
                .labelsHidden().fixedSize()
                Button("Add", action: add)
                    .disabled(!newAddress.contains("@"))
            }

            if sorted.isEmpty {
                Text("No overrides yet.").font(.caption).foregroundStyle(.tertiary)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(sorted, id: \.address) { entry in
                        HStack {
                            Text(entry.address).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 8)
                            Picker("", selection: Binding(
                                get: { entry.verdict },
                                set: { state.setSenderOverride($0, for: entry.address) })) {
                                Text("Automated").tag(SenderOverrideStore.Verdict.automated)
                                Text("A Person").tag(SenderOverrideStore.Verdict.person)
                            }
                            .labelsHidden().fixedSize()
                            Button {
                                state.setSenderOverride(nil, for: entry.address)
                            } label: {
                                Image(systemName: "minus.circle.fill").foregroundStyle(.secondary)
                            }
                            .buttonStyle(.borderless)
                            .help("Remove override (back to heuristics)")
                        }
                        .padding(.vertical, 4).padding(.horizontal, 8)
                        Divider()
                    }
                }
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.06)))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.secondary.opacity(0.20)))
            }
        }
    }

    private func add() {
        let a = newAddress.trimmingCharacters(in: .whitespaces)
        guard a.contains("@") else { return }
        state.setSenderOverride(newVerdict, for: a)
        newAddress = ""
    }
}

// MARK: - Assistant (optional local-LLM, backs spam/phishing detection)

private struct AssistantSettings: View {
    @EnvironmentObject var assistant: AssistantEngine
    @EnvironmentObject var state: AppState
    var openSpam: () -> Void
    @State private var draft = LLMConfig.default
    @State private var loaded = false
    @State private var testing = false
    @State private var status: String?
    /// Probed once per pane appearance — availability can change (the user
    /// flips Apple Intelligence on in System Settings and comes back).
    @State private var aiAvailability = AppleIntelligenceAvailability.probe()

    var body: some View {
        Form {
            Section {
                // Control + its tip share ONE form row: grouped forms ignore
                // .listRowSeparator, so a sibling-row tip always draws a
                // hairline above itself. (Same pattern for every tip below.)
                VStack(alignment: .leading, spacing: 6) {
                    Toggle("Enable local AI assistant", isOn: $draft.enabled)
                        .onChange(of: draft.enabled) { commit() }
                    Tip("Optional. Reads message intent with a local model — on-device via Apple Intelligence, or a server you run (Ollama). Off by default; mail content never goes to any third party. Every decision is recorded in the Assistant view.", icon: "sparkles")
                }
                if draft.enabled, draft.backend == .api,
                   draft.baseURL.trimmingCharacters(in: .whitespaces).isEmpty {
                    Text("The assistant stays dormant until you enter a server URL below.")
                        .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
            }
            Section("Engine") {
                // The picker, its availability caveats, and the per-engine
                // privacy tip are one logical cluster — one form row.
                VStack(alignment: .leading, spacing: 6) {
                    Picker("Engine", selection: $draft.backend) {
                        Text("Apple Intelligence (on-device)").tag(AssistantBackend.appleIntelligence)
                            // Ineligible hardware can never use it — the option is off the table.
                            .selectionDisabled(aiAvailability == .deviceNotEligible
                                               || aiAvailability == .osTooOld)
                        Text("API endpoint (Ollama-compatible)").tag(AssistantBackend.api)
                    }
                    .pickerStyle(.radioGroup)
                    .onChange(of: draft.backend) { commit(); status = nil }
                    // Availability problems only — the happy path speaks through the tip below.
                    if aiAvailability != .available {
                        Text(aiAvailability.explanation)
                            .font(.caption)
                            .foregroundStyle(Color.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    // Eligible but switched off: hand the user the exact door.
                    if aiAvailability == .notEnabled {
                        Button("Enable Apple Intelligence in System Settings…") {
                            let pane = URL(string: "x-apple.systempreferences:com.apple.Siri-Settings.extension")!
                            NSWorkspace.shared.open(pane)
                        }
                    }
                    // What actually gets shared, per engine — the privacy fact users
                    // deserve to see exactly where they make the choice.
                    if draft.backend == .appleIntelligence {
                        Tip("To judge and summarize mail, the assistant reads each message's sender, subject, and the beginning of its text — all processed on this Mac by Apple Intelligence. Mail content never leaves your machine.",
                            icon: "lock.shield",
                            link: ("Privacy policy", URL(string: "https://dearvireo.com/privacy.html")!))
                    } else {
                        Tip("To judge and summarize mail, the assistant sends each message's sender, subject, and the beginning of its text (plus snippets of earlier messages in a thread) to the server you configure below — and nowhere else. Use a server you trust.",
                            icon: "network",
                            link: ("Privacy policy", URL(string: "https://dearvireo.com/privacy.html")!))
                    }
                }
            }
            if draft.backend == .api {
                Section("Server") {
                    TextField("Base URL", text: $draft.baseURL, prompt: Text("https://ollama.example.com"))
                        .onSubmit { commit() }
                    if assistant.availableModels.isEmpty {
                        TextField("Model", text: $draft.model, prompt: Text("qwen2.5:7b-instruct"))
                            .onSubmit { commit() }
                    } else {
                        Picker("Model", selection: $draft.model) {
                            ForEach(modelOptions, id: \.self) { Text($0).tag($0) }
                        }
                        .onChange(of: draft.model) { commit() }
                    }
                    HStack(spacing: 10) {
                        Button("Test Connection") {
                            commit(); Task { testing = true; status = await assistant.testLLM(); testing = false }
                        }
                        .disabled(testing || draft.baseURL.isEmpty)
                        Button("Sync Models") {
                            commit(); Task { testing = true; status = await assistant.syncLLMModels(); testing = false }
                        }
                        .disabled(testing || draft.baseURL.isEmpty)
                        if testing { ProgressView().controlSize(.small) }
                    }
                    if let status {
                        Text(status).font(.caption)
                            .foregroundStyle(status.hasPrefix("Connected") || status.hasPrefix("Found") ? .green : .red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } else if let status {
                Section {
                    Text(status).font(.caption)
                        .foregroundStyle(status.hasPrefix("Apple Intelligence is available") ? .green : .red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            // Cross-link to spam: the assistant's job today is backing spam
            // detection, which only runs when spam filtering is on.
            Section("Spam & phishing detection") {
                Toggle("Use the assistant to detect spam & phishing", isOn: $draft.spamDetection)
                    .onChange(of: draft.spamDetection) { commit() }
                    .disabled(!draft.enabled)
                VStack(alignment: .leading, spacing: 6) {
                    Toggle("Spam filtering", isOn: Binding(
                        get: { state.spamFilteringEnabled },
                        set: { on in state.spamFilteringEnabled = on; if on { state.refreshMail() } }
                    ))
                    Tip("The assistant reviews new inbox mail the Bayesian filter didn't flag and can promote it to Spam. It only runs while **Spam filtering** is on (also on the Spam tab). Reversible — correct it with “Not Spam”.", icon: "shield")
                }
                Button("Open Spam settings") { openSpam() }
            }

            Section("Summaries") {
                VStack(alignment: .leading, spacing: 6) {
                    Toggle("Generate one-line message summaries", isOn: $draft.summaries)
                        .onChange(of: draft.summaries) { commit() }
                        .disabled(!draft.enabled)
                    Tip("Adds an Apple-style one-line summary to each message, shown in the list and at the top of the reader. For scanned mail it rides along in the spam check (no extra cost); for trusted senders it's a separate quick call.", icon: "text.quote")
                }
                if draft.summaries, draft.backend == .api {
                    VStack(alignment: .leading, spacing: 6) {
                        if assistant.availableModels.isEmpty {
                            TextField("Summary model", text: $draft.summaryModel,
                                      prompt: Text("(same as detection model)"))
                                .onSubmit { commit() }
                                .disabled(!draft.enabled)
                        } else {
                            Picker("Summary model", selection: $draft.summaryModel) {
                                Text("Same as detection model").tag("")
                                ForEach(summaryModelOptions, id: \.self) { Text($0).tag($0) }
                            }
                            .onChange(of: draft.summaryModel) { commit() }
                            .disabled(!draft.enabled)
                        }
                        Tip("Optional — summarize with a cheaper/faster model while spam detection keeps using the model above. “Same as detection model” keeps summaries free (one combined call); a different model adds a second call per scanned message.", icon: "cpu")
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 10) {
                            Button("Summarize 20 most recent") {
                                commit(); Task { await assistant.summarizeRecent(count: 20) }
                            }
                            .disabled(assistant.llmBusy || !draft.enabled || draft.baseURL.isEmpty)
                            if assistant.llmSummarizing {
                                ProgressView().controlSize(.small)
                                Text("Summarizing…").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Tip("New mail is summarized automatically; this fills summaries onto your most recent existing mail too (the automatic pass skips already-reviewed messages).", icon: "clock.arrow.circlepath")
                    }
                }
            }

            // How the assistant acts on its verdicts.
            Section("Mode") {
                Picker("When it flags mail", selection: $draft.mode) {
                    ForEach(AssistantMode.allCases) { Text($0.title).tag($0) }
                }
                .onChange(of: draft.mode) { commit() }
                .disabled(!draft.enabled)
                Text(draft.mode.caption)
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        Button("Preview on recent mail") {
                            commit(); state.showAssistantDrawer = true
                            Task { await assistant.previewLLM(count: 20) }
                        }
                        .disabled(assistant.llmBusy || !draft.enabled || draft.baseURL.isEmpty)
                        if assistant.llmPreviewing {
                            ProgressView().controlSize(.small)
                            Text("Reviewing…").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Tip("Preview runs the model over your 20 most recent inbox messages and records what it would do in the Assistant panel (open it from the sidebar) — without changing anything, whatever the mode.", icon: "eye")
                }
                if !state.llm.corrections.isEmpty {
                    HStack {
                        Text("\(state.llm.corrections.count) learned correction\(state.llm.corrections.count == 1 ? "" : "s") from your 👎 feedback")
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("Clear") { assistant.clearAssistantCorrections() }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .padding()
        .onAppear { if !loaded { draft = state.llm; loaded = true }; aiAvailability = .probe() }
        // Live availability: the user is typically flipping Apple Intelligence
        // on in System Settings RIGHT NOW (or waiting out its model download) —
        // reflect the change without making them leave and re-enter the pane.
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                let now = AppleIntelligenceAvailability.probe()
                if now != aiAvailability { aiAvailability = now }
            }
        }
        .onDisappear { commit() }
    }

    /// Push the edited draft into AppState (persists + rebuilds the spam pipeline).
    private func commit() { if draft != state.llm { state.llm = draft } }

    /// Synced models, always including the current selection so the picker can
    /// display a model that isn't in the fetched list (e.g. before a sync).
    private var modelOptions: [String] {
        guard !draft.model.isEmpty, !assistant.availableModels.contains(draft.model) else { return assistant.availableModels }
        return [draft.model] + assistant.availableModels
    }

    /// Summary-model choices — the synced models, plus the current summary model if it
    /// isn't in that list (so a hand-set value still shows). "Same" is a separate "" tag.
    private var summaryModelOptions: [String] {
        guard !draft.summaryModel.isEmpty, !assistant.availableModels.contains(draft.summaryModel) else { return assistant.availableModels }
        return [draft.summaryModel] + assistant.availableModels
    }
}

// MARK: - Folders (per-account special-folder overrides)

private struct FoldersSettings: View {
    @EnvironmentObject var folderStore: FolderStore
    @EnvironmentObject var state: AppState
    /// Roles a user might want to override; Sent/Trash matter most today.
    private let roles: [CommonFolder] = [.sent, .trash, .drafts, .archive, .junk]

    var body: some View {
        Form {
            if state.accounts.isEmpty {
                Section {
                    ContentUnavailableView {
                        Label("No accounts yet", systemImage: "folder")
                    } description: {
                        Text("Add an account to configure its folders.")
                    }
                }
            } else {
                Section {
                    Tip("Pick which folder Vireo uses for each role. **Automatic** chooses a sensible default (e.g. a folder named “Sent”).", icon: "folder")
                }
                ForEach(state.accounts) { account in
                    Section(account.displayName) {
                        let folders = folderStore.accountFolders[account.id] ?? []
                        ForEach(roles, id: \.self) { role in
                            Picker(selection: Binding(
                                get: { account.folder(for: role) ?? "" },
                                set: { state.setFolderRole(account: account.id, role: role,
                                                           folder: $0.isEmpty ? nil : $0) }
                            )) {
                                Text("Automatic").tag("")
                                ForEach(folders) { f in Text(f.display).tag(f.relativePath) }
                            } label: {
                                Label(role.rawValue, systemImage: role.icon)
                            }
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .padding()
        .onAppear { for account in state.accounts { state.loadFolders(for: account) } }
    }
}

// MARK: - Accounts (GUI)

private struct AccountsSettings: View {
    @EnvironmentObject var state: AppState
    @State private var editing: Account?
    @State private var toDelete: Account?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                Section {
                    if state.accounts.isEmpty {
                        ContentUnavailableView {
                            Label("No accounts yet", systemImage: "at")
                        } description: {
                            Text("Add an account to start syncing your mail.")
                        } actions: {
                            Button("Add Account") { addAccount() }
                        }
                    } else {
                        ForEach(state.accounts) { account in
                            HoverRow(onTap: { editing = account }) {
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack {
                                        Text(account.displayName).fontWeight(.medium)
                                        Spacer(minLength: 8)
                                        if state.sendingAccount?.id == account.id {
                                            Text("Default")
                                                .font(.caption2)
                                                .padding(.horizontal, 7).padding(.vertical, 2)
                                                .background(Capsule().fill(Theme.accent.opacity(0.18)))
                                                .foregroundStyle(Theme.accent)
                                        }
                                    }
                                    Text("\(account.address)  ·  \(account.server)")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            } trailing: {
                                HStack(spacing: 10) {
                                    if state.sendingAccount?.id != account.id {
                                        Button("Set Default") { state.setDefaultAccount(account.id) }
                                            .buttonStyle(.link).font(.caption)
                                    }
                                    DeleteButton { toDelete = account }
                                }
                            }
                            .settingsRow()
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .padding()
            SettingsActionBar(title: "Add Account", disabled: false) { addAccount() }
        }
        .sheet(item: $editing) { account in
            AccountForm(original: account, isNew: !state.accounts.contains { $0.id == account.id })
                .environmentObject(state)
        }
        .alert("Delete “\(toDelete?.displayName ?? "")”?", isPresented: Binding(
            get: { toDelete != nil }, set: { if !$0 { toDelete = nil } }
        )) {
            Button("Delete", role: .destructive) { if let a = toDelete { state.deleteAccount(a.id) }; toDelete = nil }
            Button("Cancel", role: .cancel) { toDelete = nil }
        } message: {
            Text("Removes the account, its saved password, and its downloaded mail. This can't be undone.")
        }
    }

    private func addAccount() {
        editing = Account(displayName: "", address: "", username: "",
                          server: state.servers.first?.name ?? "",
                          maildir: "", keychainService: "Vireo")
    }
}

/// The uniform bottom action bar for list-style settings tabs (Accounts /
/// Servers / Groups): divider + a right-aligned Add button. One component so
/// the three pages can't drift apart again.
private struct SettingsActionBar: View {
    let title: String
    var disabled = false
    let action: () -> Void
    var body: some View {
        Divider()
        HStack {
            Spacer()
            Button(action: action) { Label(title, systemImage: "plus") }
                .disabled(disabled)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
    }
}

private extension View {
    /// A HoverRow inside a grouped-form section: drop the form's row insets so
    /// the hover background spans the card edge-to-edge (the row IS the chrome).
    func settingsRow() -> some View {
        listRowInsets(EdgeInsets(top: 2, leading: 6, bottom: 2, trailing: 6))
    }
}

/// Small trash button used in HoverRow trailing slots. Disable (with a reason)
/// to block deletion; the action should open a confirmation, never delete directly.
private struct DeleteButton: View {
    var disabled = false
    var help = "Delete"
    let action: () -> Void
    var body: some View {
        Button(action: action) { Image(systemName: "trash") }
            .buttonStyle(.plain)
            .foregroundStyle(disabled ? .tertiary : .secondary)
            .disabled(disabled)
            .help(help)
    }
}

// MARK: - Servers (GUI)

private struct ServersSettings: View {
    @EnvironmentObject var state: AppState
    @State private var editing: MailServer?
    @State private var toDelete: MailServer?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                Section {
                    if state.servers.isEmpty {
                        ContentUnavailableView {
                            Label("No servers yet", systemImage: "server.rack")
                        } description: {
                            Text("Define a server once, then reuse it across accounts.")
                        } actions: {
                            Button("Add Server") { addServer() }
                        }
                    } else {
                        ForEach(state.servers) { server in
                            HoverRow(onTap: { editing = server }) {
                                VStack(alignment: .leading, spacing: 6) {
                                    HStack {
                                        Text(server.name).fontWeight(.medium)
                                        Spacer(minLength: 8)
                                        if inUse(server) {
                                            Text("In use by an account")
                                                .font(.caption2)
                                                .padding(.horizontal, 7).padding(.vertical, 2)
                                                .background(Capsule().fill(Color.orange.opacity(0.18)))
                                                .foregroundStyle(.orange)
                                        }
                                    }
                                    Tip("IMAP \(server.imapHost):\(server.imapPort)  ·  SMTP \(server.smtpHost):\(server.smtpPort)",
                                        icon: "server.rack")
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            } trailing: {
                                DeleteButton(disabled: inUse(server),
                                             help: inUse(server) ? "In use by an account — can't delete" : "Delete") {
                                    toDelete = server
                                }
                            }
                            .settingsRow()
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .padding()
            SettingsActionBar(title: "Add Server", disabled: false) { addServer() }
        }
        .sheet(item: $editing) { server in
            // "New vs edit" is derived from the item itself (is it already in the
            // store?) — never a parallel @State that can desync through .sheet.
            ServerForm(original: server, isNew: !state.servers.contains { $0.name == server.name })
                .environmentObject(state)
        }
        .alert("Delete server “\(toDelete?.name ?? "")”?", isPresented: Binding(
            get: { toDelete != nil }, set: { if !$0 { toDelete = nil } }
        )) {
            Button("Delete", role: .destructive) {
                if let s = toDelete { state.removeServer(named: s.name) }
                toDelete = nil
            }
            Button("Cancel", role: .cancel) { toDelete = nil }
        } message: { Text("This removes the server definition.") }
    }

    private func inUse(_ server: MailServer) -> Bool {
        state.accounts.contains { $0.server == server.name }
    }

    private func addServer() {
        editing = MailServer(name: "", imapHost: "", imapPort: 993, smtpHost: "", smtpPort: 465)
    }
}

private struct ServerForm: View {
    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) private var dismiss
    let original: MailServer
    let isNew: Bool
    @State private var draft: MailServer
    @State private var checking: StatusInfo?
    @State private var unreachableConfirm = false

    init(original: MailServer, isNew: Bool) {
        self.original = original; self.isNew = isNew
        _draft = State(initialValue: original)
    }

    private var busy: Bool { checking?.kind == .running }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(isNew ? "Add Server" : "Edit Server").font(.title3.weight(.semibold)).padding()
            Divider()
            VStack(spacing: 12) {
                LabeledField(label: "Name", text: $draft.name)
                LabeledField(label: "IMAP host", text: $draft.imapHost)
                LabeledField(label: "IMAP port", text: $draft.imapPort.asText)
                LabeledField(label: "SMTP host", text: $draft.smtpHost)
                LabeledField(label: "SMTP port", text: $draft.smtpPort.asText)
            }
            .padding(20)
            Divider()
            HStack {
                StatusIndicator(status: checking)
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") { save() }
                    .buttonStyle(.borderedProminent).disabled(draft.name.isEmpty || busy)
            }
            .padding()
        }
        .frame(width: 460)
        .alert("Server may not be reachable", isPresented: $unreachableConfirm) {
            Button("Save Anyway") { save(force: true) }
            Button("Edit", role: .cancel) {}
        } message: {
            Text((checking?.message ?? "Couldn't reach the server.") + " Save it anyway?")
        }
    }

    /// Dispatch the save to the store, which runs the connectivity check and
    /// commits on success. On failure we surface the reason and offer to force.
    private func save(force: Bool = false) {
        checking = .running("Checking connectivity…")
        Task {
            switch await state.saveServer(draft, replacingName: isNew ? nil : original.name, force: force) {
            case .saved:
                checking = .success(force ? "Saved" : "Reachable")
                dismiss()
            case .unverified(let reason, let localNetwork):
                checking = .failure(reason)
                if localNetwork { LocalNetwork.openPrivacySettings() }
                unreachableConfirm = true
            }
        }
    }
}

// MARK: - Groups (GUI)

private struct GroupsSettings: View {
    @EnvironmentObject var state: AppState
    @State private var editing: MailGroup?
    @State private var toDelete: MailGroup?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                Section {
                    if state.groups.isEmpty {
                        ContentUnavailableView {
                            Label("No groups yet", systemImage: "rectangle.3.group")
                        } description: {
                            Text(state.accounts.isEmpty
                                 ? "Add accounts first, then group them to view several at once."
                                 : "Group accounts to view several mailboxes at once.")
                        } actions: {
                            Button("Add Group") { editing = MailGroup(name: "", accounts: []) }
                                .disabled(state.accounts.isEmpty)
                        }
                    } else {
                        ForEach(state.groups) { group in
                            HoverRow(onTap: { editing = group }) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(group.name).fontWeight(.medium)
                                    Text(memberNames(group)).font(.caption).foregroundStyle(.secondary)
                                }
                            } trailing: {
                                DeleteButton { toDelete = group }
                            }
                            .settingsRow()
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .padding()
            SettingsActionBar(title: "Add Group", disabled: state.accounts.isEmpty) {
                editing = MailGroup(name: "", accounts: [])
            }
        }
        .sheet(item: $editing) { group in
            GroupForm(original: group, isNew: !state.groups.contains { $0.id == group.id })
                .environmentObject(state)
        }
        .alert("Delete group “\(toDelete?.name ?? "")”?", isPresented: Binding(
            get: { toDelete != nil }, set: { if !$0 { toDelete = nil } }
        )) {
            Button("Delete", role: .destructive) { if let g = toDelete { state.deleteGroup(g.name) }; toDelete = nil }
            Button("Cancel", role: .cancel) { toDelete = nil }
        } message: { Text("Member accounts move back to the top level; the mail isn't affected.") }
    }

    private func memberNames(_ group: MailGroup) -> String {
        let names = group.accounts.compactMap { addr in
            state.accounts.first(where: { $0.id == addr })?.displayName
        }
        return names.isEmpty ? "No accounts" : names.joined(separator: ", ")
    }
}

private struct GroupForm: View {
    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) private var dismiss
    let original: MailGroup
    let isNew: Bool
    @State private var name: String
    @State private var members: Set<String>

    init(original: MailGroup, isNew: Bool) {
        self.original = original; self.isNew = isNew
        _name = State(initialValue: original.name)
        _members = State(initialValue: Set(original.accounts))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(isNew ? "Add Group" : "Edit Group").font(.title3.weight(.semibold)).padding()
            Divider()
            VStack(spacing: 12) {
                LabeledField(label: "Group name", text: $name)
                Divider()
                Text("Accounts in this group").font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                // Form convention (DESIGN.md): label LEFT, control RIGHT. A bare
                // Toggle(label:) right-justifies its label against the switch,
                // which read as a ragged right-aligned pile.
                ForEach(state.accounts) { account in
                    HStack(spacing: 12) {
                        Text(account.displayName)
                        Spacer(minLength: 12)
                        Toggle("", isOn: Binding(
                            get: { members.contains(account.id) },
                            set: { on in if on { members.insert(account.id) } else { members.remove(account.id) } }
                        ))
                        .labelsHidden()
                        .toggleStyle(.switch)
                    }
                }
            }
            .padding(20)
            Divider()
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") { save() }
                    .buttonStyle(.borderedProminent).disabled(name.isEmpty)
            }
            .padding()
        }
        .frame(width: 440)
    }

    private func save() {
        let group = MailGroup(name: name, accounts: Array(members))
        state.upsertGroup(group, replacingID: isNew ? nil : original.id)
        dismiss()
    }
}

// MARK: - Advanced (raw JSON)

private struct AdvancedSettings: View {
    @EnvironmentObject var state: AppState
    @State private var text = ""
    @State private var error: String?
    @State private var saved = false

    var body: some View {
        // The WHOLE pane is pinned to the measured pane size (GeometryReader's
        // ideal is just its proposal, so nothing inside can inflate the layout).
        // TextEditor's ideal size tracks its CONTENT — a 334-line config with a
        // 262-char regex line made the un-pinned pane lay out thousands of
        // points tall/wide, overflowing the window and collapsing the sidebar.
        // With the VStack's height fixed, the editor gets exactly the leftover
        // space and scrolls its content internally.
        GeometryReader { proxy in
            VStack(alignment: .leading, spacing: 8) {
                Tip("Edit the configuration directly. Define a server once, then reuse it across accounts by name. Passwords live in Keychain, not here.", icon: "curlybraces")
                TextEditor(text: $text)
                    .font(.system(.body, design: .monospaced))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay(RoundedRectangle(cornerRadius: Theme.controlRadius).stroke(.quaternary))
                if let error { Text(error).font(.caption).foregroundStyle(.red) }
                if saved { Text("Saved ✓").font(.caption).foregroundStyle(.secondary) }
                HStack {
                    Button("Revert") { text = state.configJSON; error = nil; saved = false }
                    Spacer()
                    Button("Save") { save() }.keyboardShortcut("s", modifiers: .command)
                }
            }
            .padding()
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
        }
        .clipped()   // belt-and-braces: layout is pinned above; never paint past the pane
        .onAppear { text = state.configJSON }
    }

    private func save() {
        do {
            try state.applyJSON(text)
            text = state.configJSON   // re-canonicalize
            error = nil; saved = true
        } catch {
            self.error = "Invalid JSON: \(error.localizedDescription)"; saved = false
        }
    }
}
