import SwiftUI

/// Settings with two surfaces over the same config: a GUI (Accounts + Servers)
/// for everyone, and a raw JSON editor for power users (the VSCode model).
struct SettingsView: View {
    enum Tab: String, CaseIterable, Identifiable {
        case accounts = "Accounts", servers = "Servers", signatures = "Signatures"
        case templates = "Templates"
        case appearance = "Appearance", updates = "Updates"
        case spam = "Spam", subscriptions = "Subscriptions"
        case assistant = "Assistant", workflows = "Workflows"
        case notifications = "Notifications", mcp = "MCP"
        case backups = "Backups"
        case diagnostics = "Diagnostics", advanced = "Advanced"
        var id: String { rawValue }

        var icon: String {
            switch self {
            case .accounts:      "at"
            case .servers:       "server.rack"
            case .signatures:    "signature"
            case .templates:     "doc.text"
            case .appearance:    "circle.lefthalf.filled"
            case .updates:       "arrow.down.circle"
            case .spam:          "hand.raised"
            case .subscriptions: "bell.slash"
            case .assistant:     "sparkles"
            case .workflows:     "arrow.trianglehead.branch"
            case .notifications: "bell"
            case .mcp:           "puzzlepiece.extension"
            case .backups:       "archivebox"
            case .diagnostics:   "ladybug"
            case .advanced:      "slider.horizontal.3"
            }
        }

        /// Sidebar grouping (System Settings style). Order + membership drive the list;
        /// every case must appear in exactly one section (checked by SettingsTabTests).
        static let sections: [(title: String, tabs: [Tab])] = [
            ("App",                     [.appearance, .updates]),
            ("Mail",                    [.accounts, .servers]),
            ("Composing",               [.signatures, .templates]),
            ("Filtering",               [.spam, .subscriptions, .assistant, .workflows]),
            ("Notifications & Access",  [.notifications, .mcp]),
            ("Backups",                 [.backups]),
            ("Privacy & Advanced",      [.diagnostics, .advanced]),
        ]
    }
    @State private var tab: Tab = .appearance   // first in the sidebar (owner, 2026-07-29)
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
        case .signatures: SignaturesSettings()
        case .templates:  TemplatesSettings()
        case .appearance: AppearanceSettings(viewMemory: state.readerViewMemory)
        case .updates:    UpdatesSettings()
        case .spam:      SpamSettings(openAssistant: { tab = .assistant })
        case .subscriptions: SubscriptionsSettings()
        case .assistant: AssistantSettings(openSpam: { tab = .spam })
        case .workflows: WorkflowsSettings()
        case .notifications: NotificationSettings()
        case .mcp:       MCPSettings()
        case .backups:   BackupsSettings()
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
                HStack {
                    TipLabel("Filter spam", "Learns from your own mail with a local Bayesian filter (bogofilter) — nothing leaves your Mac. Mail it suspects stays in your inbox with a “Spam?” marker; nothing is hidden or moved unless your server filed it or you mark it yourself. Marking messages Spam / Not Spam trains both Vireo and your mail server.", icon: "graduationcap")
                    Spacer()
                    Toggle("", isOn: Binding(
                        get: { state.spamFilteringEnabled },
                        set: { on in state.spamFilteringEnabled = on; if on { state.refreshMail() } }
                    )).labelsHidden()
                }
                Button("Retrain from my mail") { state.retrainSpamFilter() }
            }

            SenderRulesSection(store: state.senderRules)

            ScreeningOverridesSection(store: state.senderOverrides)

            // Cross-link to the Assistant: an optional LLM layer on top of the filter.
            Section {
                HStack(spacing: 6) {
                    Image(systemName: "sparkles").foregroundStyle(assistantStatus.color)
                    Text(assistantStatus.text)
                    Spacer(minLength: 8)
                    Button(state.llm.enabled ? "Configure…" : "Set Up…") { openAssistant() }
                }
            } header: {
                HStack(spacing: 5) {
                    Text("AI-backed detection")
                    Tip("A local AI assistant can catch phishing and scams the Bayesian filter misses, on top of the filter above.", icon: "sparkles")
                }
            }
        }
        .formStyle(.grouped)
        .padding()
    }
}

/// Multi-line prompt-guidance editor for Settings ▸ Assistant. A real
/// TextEditor — Return inserts a newline; TextField's vertical axis SUBMITS
/// on Return (field report: "hitting enter doesn't do anything"). Starts
/// about eight lines tall, full width, placeholder overlay when empty.
private struct GuidanceEditor: View {
    @Binding var text: String
    let placeholder: String
    var disabled = false

    var body: some View {
        ZStack(alignment: .topLeading) {
            TextEditor(text: $text)
                .font(.body)
                .scrollContentBackground(.hidden)
                .padding(8)
                .frame(maxWidth: .infinity, minHeight: 150, maxHeight: 350)   // ~8 to ~20 lines; scrolls beyond
                .background(RoundedRectangle(cornerRadius: Theme.controlRadius).fill(Color(nsColor: .textBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: Theme.controlRadius).stroke(Color(nsColor: .separatorColor)))
            if text.isEmpty {
                // Same geometry as the editor's caret/text: the 8pt outer margin
                // above, plus NSTextView's ~5pt line-fragment padding sideways.
                Text(placeholder)
                    .font(.body)
                    .foregroundStyle(.tertiary)
                    .padding(8)
                    .padding(.horizontal, 5)
                    .allowsHitTesting(false)
            }
        }
        .disabled(disabled)
        .opacity(disabled ? 0.5 : 1)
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
        Section {
            HStack {
                TextField("Add an email address", text: $newAddress, prompt: Text("name@example.com"))
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(add)
                CapsulePicker(selection: $newIsSpam, options: [false, true]) {
                    Text($0 ? "Spam" : "Trusted")
                }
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
                .background(RoundedRectangle(cornerRadius: Theme.controlRadius).fill(Color.secondary.opacity(0.06)))
                .overlay(RoundedRectangle(cornerRadius: Theme.controlRadius).strokeBorder(Color.secondary.opacity(0.20)))
            }
        } header: {
            HStack(spacing: 5) {
                Text("Sender rules")
                Tip("Your per-sender decisions. Mail from a **trusted** sender is never marked spam and never sent to the AI assistant; mail from a **spam** sender files straight to Spam. Everyone in your Contacts and everyone you've emailed is trusted automatically; marking a message **Spam** / **Not Spam** adds its sender here permanently.", icon: "person.crop.circle.badge.checkmark")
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
        Section {
            HStack {
                TextField("Add an email address", text: $newAddress, prompt: Text("name@example.com"))
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(add)
                CapsulePicker(selection: $newVerdict, options: [.automated, .person]) { verdict in
                    Text(verdict == .automated ? "Automated" : "A Person")
                }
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
                            CapsulePicker(selection: Binding(
                                get: { entry.verdict },
                                set: { state.setSenderOverride($0, for: entry.address) }),
                                options: [.automated, .person]) { verdict in
                                Text(verdict == .automated ? "Automated" : "A Person")
                            }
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
                .background(RoundedRectangle(cornerRadius: Theme.controlRadius).fill(Color.secondary.opacity(0.06)))
                .overlay(RoundedRectangle(cornerRadius: Theme.controlRadius).strokeBorder(Color.secondary.opacity(0.20)))
            }
        } header: {
            HStack(spacing: 5) {
                Text("Screening overrides")
                Tip("Screening sorts mail into people and machinery from its headers (the tags behind **is:human**). When it gets a sender wrong, right-click a message → **Treat Sender as Automated / as a Person** — or add the address here. Your verdict always wins.", icon: "person.2")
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

// MARK: - Flock rules (the per-sender kind pins from "Always File … Here")

/// The per-sender Flock rules written by **Change Flock ▸ Always File … Here**.
/// This is the ONLY place they're visible or removable — a mis-pinned sender would
/// otherwise auto-file forever with no way back. Same search + fixed-height scroll
/// box as Sender rules / Saved sender views; hidden when empty (an empty management
/// list is noise). Rows are multiline so a long address never truncates.
private struct FlockRulesSection: View {
    @ObservedObject var store: SenderKindStore
    @State private var search = ""
    @FocusState private var searchFocused: Bool

    private var filtered: [(address: String, kind: MailKind)] {
        let all = store.explicit.sorted { $0.address < $1.address }
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        return q.isEmpty ? all : all.filter { $0.address.contains(q) }
    }

    var body: some View {
        if !store.explicit.isEmpty {
            Section {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").font(.caption).foregroundStyle(.secondary)
                    TextField("", text: $search, prompt: Text("Search Flock rules"))
                        .textFieldStyle(.plain)
                        .focused($searchFocused)
                    if !search.isEmpty {
                        Button { search = "" } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer(minLength: 8)
                    Text("\(store.explicit.count)").font(.caption).foregroundStyle(.tertiary).monospacedDigit()
                }
                .padding(.horizontal, 8).padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: Theme.controlRadius).fill(Color.secondary.opacity(0.08)))
                .contentShape(Rectangle())
                .onTapGesture { searchFocused = true }

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(filtered, id: \.address) { address, kind in
                            HStack(spacing: 12) {
                                // Multiline: a long address wraps instead of truncating.
                                Text(address).fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: 12)
                                Label(kind.title, systemImage: kind.icon)
                                    .font(.caption).foregroundStyle(.secondary).fixedSize()
                                HoverIconButton(size: CGSize(width: 26, height: 24),
                                                action: { store.remove(address) }) {
                                    Image(systemName: "trash").font(.system(size: 12))
                                }
                                .help("Remove this rule — \(address) goes back to the assistant")
                            }
                            .padding(.vertical, 4).padding(.horizontal, 8)
                            Divider()
                        }
                        if filtered.isEmpty {
                            Text("No matches").font(.caption).foregroundStyle(.tertiary)
                                .padding(.vertical, 6).padding(.horizontal, 8)
                        }
                    }
                }
                .frame(height: 160)
                .background(RoundedRectangle(cornerRadius: Theme.controlRadius).fill(Color.secondary.opacity(0.06)))
                .overlay(RoundedRectangle(cornerRadius: Theme.controlRadius).strokeBorder(Color.secondary.opacity(0.20)))
            } header: {
                HStack(spacing: 5) {
                    Text("Flock rules")
                    Tip("Senders you pinned with “Always File … Here” from **Change Flock** — their mail always files into the chosen Flock, skipping the assistant. Remove one to hand that sender back to automatic classification.", icon: "square.grid.2x2")
                }
            }
        }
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
    // "Test my model": score the configured backend on the labeled Flock corpus.
    @State private var flockTesting = false
    @State private var flockProgress = 0
    @State private var flockTotal = 0
    @State private var flockRecord: FlockSelfTestRecord?
    /// Persisted last result (JSON) so reopening Settings shows it, not a blank slate.
    @AppStorage("flockSelfTestResultJSON") private var flockSelfTestJSON = ""
    private let flockBar = 0.80

    var body: some View {
        Form {
            Section {
                HStack {
                    TipLabel("Enable local AI assistant", "Optional. Reads message intent with a local model — on-device via Apple Intelligence, or a server you run (Ollama). Off by default; mail content never goes to any third party. Every decision is recorded in the Assistant view.", icon: "sparkles")
                    Spacer()
                    Toggle("", isOn: $draft.enabled).labelsHidden()
                        .onChange(of: draft.enabled) { commit() }
                }
                if draft.enabled, draft.backend == .api,
                   draft.baseURL.trimmingCharacters(in: .whitespaces).isEmpty {
                    Text("The assistant stays dormant until you enter a server URL below.")
                        .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
            }
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    CapsulePicker(selection: $draft.backend, options: engineOptions) { backend in
                        Text(backend == .appleIntelligence ? "Apple Intelligence" : "API endpoint")
                    }
                    .onChange(of: draft.backend) { commit(); status = nil }
                    // Availability problems only — the happy path speaks through the ⓘ on the header.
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
                }
                HStack {
                    TipLabel("Message text per scan", "How much of each message's text one scan may include. The default (\(LLMConfig.defaultScanCharLimit.formatted())) is sized for Apple Intelligence's on-device window; a server model with a larger context can go higher. Longer messages keep their beginning and ending (the middle is trimmed) — and if the model still reports its window overflowed, Vireo automatically retries with less.", icon: "scissors")
                    Spacer()
                    TextField("", value: $draft.scanCharLimit, format: .number)
                        .frame(width: 80)
                        .multilineTextAlignment(.trailing)
                        .onSubmit { commitScanLimit() }
                    Text("characters").foregroundStyle(.secondary)
                }
                .disabled(!draft.enabled)
            } header: {
                HStack(spacing: 5) {
                    Text("Engine")
                    // Per-engine privacy fact lives on the section header's ⓘ.
                    Tip(draft.backend == .appleIntelligence
                        ? "To judge and summarize mail, the assistant reads each message's sender, subject, and an excerpt of its text — all processed on this Mac by Apple Intelligence. Mail content never leaves your machine."
                        : "To judge and summarize mail, the assistant sends each message's sender, subject, and an excerpt of its text (plus snippets of earlier messages in a thread) to the server you configure below — and nowhere else. Use a server you trust.",
                        icon: draft.backend == .appleIntelligence ? "lock.shield" : "network",
                        link: ("Privacy policy", URL(string: "https://dearvireo.com/privacy.html")!))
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

            // Score the configured model on the labeled Flock corpus, live —
            // the same ground truth the FlockClassificationEval test uses, so a
            // user can see whether their backend is up to the 9-way sort.
            Section {
                HStack(spacing: 10) {
                    Button("Test my model") { commit(); Task { await runFlockTest() } }
                        .disabled(!canRunFlockTest)
                    if flockTesting {
                        ProgressView().controlSize(.small)
                        Text("Testing \(flockProgress)/\(flockTotal)…")
                            .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    }
                }
                if let flockRecord {
                    FlockScorecard(record: flockRecord, threshold: flockBar)
                }
            } header: {
                HStack(spacing: 5) {
                    Text("Flock classification")
                    Tip("Runs a set of hand-labeled sample emails through the engine above and scores how well it sorts them into Flocks — so you can see whether your model is up to the task. Nothing is saved or sent anywhere new; takes a couple of minutes. The last result is kept here for reference.", icon: "checkmark.seal")
                }
            }

            // The per-sender Flock pins from "Always File … Here" (hidden when none).
            FlockRulesSection(store: state.senderKinds)

            // Cross-link to spam: the assistant's job today is backing spam
            // detection, which only runs when spam filtering is on.
            Section("Spam & phishing detection") {
                Toggle("Use the assistant to detect spam & phishing", isOn: $draft.spamDetection)
                    .onChange(of: draft.spamDetection) { commit() }
                    .disabled(!draft.enabled)
                HStack {
                    TipLabel("Spam filtering", "The assistant reviews new inbox mail the Bayesian filter didn't flag and can promote it to Spam. It only runs while **Spam filtering** is on (also on the Spam tab). Reversible — correct it with “Not Spam”.", icon: "shield")
                    Spacer()
                    Toggle("", isOn: Binding(
                        get: { state.spamFilteringEnabled },
                        set: { on in state.spamFilteringEnabled = on; if on { state.refreshMail() } }
                    )).labelsHidden()
                }
                VStack(alignment: .leading, spacing: 6) {
                    TipLabel("Judging guidance", "Added verbatim to the assistant\u{2019}s prompt on every spam judgment, alongside what it learns from your Spam / Not Spam corrections. It can steer decisions, never the app\u{2019}s output format.", icon: "text.badge.checkmark")
                    GuidanceEditor(text: $draft.spamGuidance,
                                   placeholder: "e.g. mail from *.birdsaregreat.com is my own infrastructure \u{2014} never spam",
                                   disabled: !draft.enabled || !draft.spamDetection)
                        .onChange(of: draft.spamGuidance) { commit() }
                }
                Button("Open Spam settings") { openSpam() }
            }

            Section("Summaries") {
                HStack {
                    TipLabel("Generate one-line message summaries", "Adds an Apple-style one-line summary to each message, shown in the list and at the top of the reader. For scanned mail it rides along in the spam check (no extra cost); for trusted senders it's a separate quick call.", icon: "text.quote")
                    Spacer()
                    Toggle("", isOn: $draft.summaries).labelsHidden()
                        .onChange(of: draft.summaries) { commit() }
                }
                .disabled(!draft.enabled)
                if draft.summaries {
                    VStack(alignment: .leading, spacing: 6) {
                        TipLabel("Summary style", "Added verbatim to the prompt behind every summary \u{2014} use it for phrasing, length, what to always include. Vireo\u{2019}s core rules (one line, no spam-analysis language, facts only) still apply on top. Takes effect on newly generated summaries; use Re-summarize in the reader to refresh an old one.", icon: "paintbrush.pointed")
                        GuidanceEditor(text: $draft.summaryStyle,
                                       placeholder: "e.g. max 10 words; always include dollar amounts and due dates",
                                       disabled: !draft.enabled)
                            .onChange(of: draft.summaryStyle) { commit() }
                    }
                }
                if draft.summaries, draft.backend == .api {
                    VStack(alignment: .leading, spacing: 6) {
                        TipLabel("Summary model", "Optional — summarize with a cheaper/faster model while spam detection keeps using the model above. “Same as detection model” keeps summaries free (one combined call); a different model adds a second call per scanned message.", icon: "cpu")
                        if assistant.availableModels.isEmpty {
                            TextField("", text: $draft.summaryModel,
                                      prompt: Text("(same as detection model)"))
                                .onSubmit { commit() }
                                .disabled(!draft.enabled)
                        } else {
                            Picker("", selection: $draft.summaryModel) {
                                Text("Same as detection model").tag("")
                                ForEach(summaryModelOptions, id: \.self) { Text($0).tag($0) }
                            }
                            .labelsHidden()
                            .onChange(of: draft.summaryModel) { commit() }
                            .disabled(!draft.enabled)
                        }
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
                        Text("New mail is summarized automatically; this fills summaries onto your most recent existing mail too (the automatic pass skips already-reviewed messages).")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            // How the assistant acts on its verdicts.
            Section("Mode") {
                HStack {
                    Text("When it flags mail")
                    Spacer()
                    CapsulePicker(selection: $draft.mode, options: AssistantMode.allCases) { mode in
                        Text(mode.title)
                    }
                    .onChange(of: draft.mode) { commit() }
                }
                .disabled(!draft.enabled)
                Text(draft.mode.caption)
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        Button("Preview on recent mail") {
                            commit(); state.showAssistantDrawer = true
                            // The preview's results land in the decisions feed — make
                            // sure that's the scope showing (the panel now defaults to
                            // the selected message's detail).
                            state.requestedAssistantPane = .recentActivity
                            Task { await assistant.previewLLM(count: 20) }
                        }
                        .disabled(assistant.llmBusy || !draft.enabled || draft.baseURL.isEmpty)
                        if assistant.llmPreviewing {
                            ProgressView().controlSize(.small)
                            Text("Reviewing…").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Text("Preview runs the model over your 20 most recent inbox messages and records what it would do in the Assistant panel (open it from the sidebar) — without changing anything, whatever the mode.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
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
        .onAppear {
            if !loaded { draft = state.llm; loaded = true }
            aiAvailability = .probe()
            coerceEngineIfIneligible()
            loadFlockRecord()
        }
        // Live availability: the user is typically flipping Apple Intelligence
        // on in System Settings RIGHT NOW (or waiting out its model download) —
        // reflect the change without making them leave and re-enter the pane.
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                let now = AppleIntelligenceAvailability.probe()
                if now != aiAvailability { aiAvailability = now; coerceEngineIfIneligible() }
            }
        }
        .onDisappear { commit() }
    }

    /// Push the edited draft into AppState (persists + rebuilds the spam pipeline).
    private func commit() { if draft != state.llm { state.llm = draft } }

    /// Scan-limit field: pin the typed value into bounds, then commit. The same
    /// clamp guards config decode, so out-of-range can't arrive from either door.
    private func commitScanLimit() {
        draft.scanCharLimit = draft.scanCharLimit.clamped(to: LLMConfig.scanCharLimitRange)
        commit()
    }

    /// Apple Intelligence is a real option only on capable hardware + OS; otherwise
    /// the engine pill offers just the API backend.
    private var aiEligible: Bool {
        aiAvailability != .deviceNotEligible && aiAvailability != .osTooOld
    }
    private var engineOptions: [AssistantBackend] {
        aiEligible ? [.appleIntelligence, .api] : [.api]
    }
    /// On hardware that can't run AI, never leave the backend pointed at it (the pill
    /// wouldn't even offer it) — coerce to the API backend.
    private func coerceEngineIfIneligible() {
        if !aiEligible, draft.backend == .appleIntelligence { draft.backend = .api; commit() }
    }

    /// Whether "Test my model" can run: assistant configured and idle, and — for
    /// Apple Intelligence — actually available on this Mac (otherwise makeClient()
    /// silently falls back to an unconfigured API client and every case fails).
    private var canRunFlockTest: Bool {
        guard draft.isConfigured, !flockTesting else { return false }
        if draft.backend == .appleIntelligence { return aiAvailability == .available }
        return !draft.baseURL.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// Human label for the backend a scorecard was produced by.
    private var testedBackendLabel: String {
        switch draft.backend {
        case .appleIntelligence: return "Apple Intelligence · on-device"
        case .api:               return draft.model.isEmpty ? "API endpoint" : draft.model
        }
    }

    /// Score the bundled Flock corpus against the configured model, live. Reads no
    /// real mail (the corpus is synthetic) and writes to a throwaway activity log so
    /// the self-test never touches the real verdict store — just ~50 sequential
    /// classify calls against whatever engine is selected above.
    @MainActor
    private func runFlockTest() async {
        let cases = FlockEvalCorpus.bundled()
        guard !cases.isEmpty else { return }
        // Keep the previous scorecard on screen while the re-run counts up.
        flockTotal = cases.count
        flockProgress = 0
        flockTesting = true
        defer { flockTesting = false }
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("flock-selftest-\(UUID().uuidString).json")
        let classifier = LLMClassifier(client: draft.makeClient(), log: LLMActivityLog(url: tmp))
        let result = await FlockEvalRunner.run(cases, using: classifier) { done, _ in
            flockProgress = done
        }
        try? FileManager.default.removeItem(at: tmp)
        saveFlockRecord(FlockSelfTestRecord(result: result, backend: testedBackendLabel, date: Date()))
    }

    /// Load the persisted last self-test (if any) into view state on pane appear.
    private func loadFlockRecord() {
        guard let data = flockSelfTestJSON.data(using: .utf8), !data.isEmpty,
              let rec = try? JSONDecoder().decode(FlockSelfTestRecord.self, from: data) else { return }
        flockRecord = rec
    }

    /// Show a new result and persist it (survives reopening Settings / relaunch).
    private func saveFlockRecord(_ rec: FlockSelfTestRecord) {
        flockRecord = rec
        if let data = try? JSONEncoder().encode(rec), let json = String(data: data, encoding: .utf8) {
            flockSelfTestJSON = json
        }
    }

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

/// The "Test my model" result — the same shape as the CLI eval report: a headline
/// total + verdict, then recall per Flock with weak kinds (< 60%) flagged. Answers
/// "is my model up to the task?" at a glance.
private struct FlockScorecard: View {
    let record: FlockSelfTestRecord
    let threshold: Double

    var body: some View {
        let pass = record.meetsBar(threshold)
        let pct = Int((record.accuracy * 100).rounded())
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: pass ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(pass ? Color.green : Color.orange)
                Text("\(record.correct)/\(record.total)").font(.headline).monospacedDigit()
                Text("· \(pct)%").font(.headline).monospacedDigit().foregroundStyle(.secondary)
                Text(pass ? "up to the task" : "below the \(Int(threshold * 100))% bar")
                    .font(.subheadline).foregroundStyle(pass ? Color.green : Color.orange)
            }
            Text("\(record.backend) · tested \(record.date.formatted(date: .abbreviated, time: .shortened))")
                .font(.caption).foregroundStyle(.secondary)
            Divider().padding(.vertical, 2)
            ForEach(MailKind.flocks, id: \.self) { kind in
                if let s = record.score(for: kind), s.total > 0 {
                    let weak = Double(s.correct) / Double(s.total) < 0.6
                    HStack(spacing: 8) {
                        Image(systemName: kind.icon).frame(width: 18).foregroundStyle(.secondary)
                        Text(kind.title)
                        Spacer()
                        Text("\(s.correct)/\(s.total)").monospacedDigit()
                            .foregroundStyle(weak ? Color.orange : Color.primary)
                    }
                    .font(.callout)
                }
            }
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Accounts (GUI)

private struct AccountsSettings: View {
    @EnvironmentObject var state: AppState
    @State private var editing: Account?
    @State private var toDelete: Account?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Empty state renders CENTERED and box-free (the Signatures style —
            // the settings-wide standard); the grouped form only exists once
            // there are rows to put in it.
            if state.accounts.isEmpty {
                ContentUnavailableView {
                    Label("No accounts yet", systemImage: "at")
                } description: {
                    Text("Add an account to start syncing your mail.")
                } actions: {
                    Button("Add Account") { addAccount() }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
            Form {
                Section {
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
            .formStyle(.grouped)
            .padding()
            }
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

/// Small trash button used in HoverRow trailing slots (Accounts / Servers /
/// the account form's identities). Disable (with a reason) to block deletion;
/// the action should open a confirmation, never delete directly.
struct DeleteButton: View {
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
            // Empty state renders CENTERED and box-free (the Signatures style —
            // the settings-wide standard); the grouped form only exists once
            // there are rows to put in it.
            if state.servers.isEmpty {
                ContentUnavailableView {
                    Label("No servers yet", systemImage: "server.rack")
                } description: {
                    Text("Define a server once, then reuse it across accounts.")
                } actions: {
                    Button("Add Server") { addServer() }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
            Form {
                Section {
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
                                    Text("IMAP \(server.imapHost):\(server.imapPort)  ·  SMTP \(server.smtpHost):\(server.smtpPort)")
                                        .font(.caption).foregroundStyle(.secondary)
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
            .formStyle(.grouped)
            .padding()
            }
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
                TLSModePicker(label: "IMAP security",
                              help: "TLS connects encrypted from the first byte (port 993, most providers). STARTTLS connects in plain text and upgrades to TLS before signing in (port 143) — either way Vireo never sends credentials unencrypted.",
                              mode: draft.imapTLSMode) { draft = draft.changingIMAPTLSMode(to: $0) }
                LabeledField(label: "SMTP host", text: $draft.smtpHost)
                LabeledField(label: "SMTP port", text: $draft.smtpPort.asText)
                TLSModePicker(label: "SMTP security",
                              help: "TLS connects encrypted from the first byte (port 465). STARTTLS connects in plain text and upgrades to TLS before signing in (port 587) — what iCloud and Proton Mail Bridge use. Either way Vireo never sends credentials unencrypted.",
                              mode: draft.smtpTLSMode) { draft = draft.changingSMTPTLSMode(to: $0) }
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

// MARK: - Advanced (raw JSON)

// MARK: - Subscriptions

/// Settings for the assistant panel's Subscriptions tab. Deliberately its OWN
/// pane, not a section under Assistant: nothing here needs the AI assistant —
/// harvesting List-Unsubscribe headers, body links, and the one-click POST all
/// run with the assistant off, and parking them under an "Enable AI" toggle
/// reads as if that toggle gates them.
private struct SubscriptionsSettings: View {
    // Read by UnsubscribeEngine.unsubscribe via UnsubscribeDNS.current.
    @AppStorage(UnsubscribeDNS.storageKey) private var unsubscribeDNSRaw = UnsubscribeDNS.system.rawValue
    // Read by the blocked-page sheet via UnsubscribeWebhook.url.
    @AppStorage(UnsubscribeWebhook.storageKey) private var blockedWebhookRaw = ""
    // Read by AbuseReportEngine via SpamCopSubmission.Setting.address. Empty
    // hides the SpamCop option on the report sheet entirely.
    @AppStorage(SpamCopSubmission.Setting.storageKey) private var spamCopRaw = ""

    var body: some View {
        Form {
            Section {
                Picker("DNS for unsubscribe requests", selection: $unsubscribeDNSRaw) {
                    ForEach(UnsubscribeDNS.allCases) { Text($0.label).tag($0.rawValue) }
                }
            } header: {
                HStack(spacing: 5) {
                    Text("Unsubscribe requests")
                    Tip("Unsubscribe links usually point at marketing domains, which network-wide ad blockers (Pi-hole, AdGuard Home) often block — the unsubscribe then fails with “could not connect”. If you'd like unsubscribe requests to bypass your network's ad blocking, choose a different DNS server here. Only unsubscribe requests use it; everything else keeps using your normal DNS.", icon: "network.badge.shield.half.filled")
                }
            }
            Section {
                TextField("Blocked-page webhook", text: $blockedWebhookRaw, prompt: Text("https://…"))
                    .autocorrectionDisabled()
                if !blockedWebhookRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   UnsubscribeWebhook.url == nil {
                    Text("Enter a full http(s) URL.").font(.caption).foregroundStyle(.orange)
                }
                // The exact request the webhook receives, so an endpoint can be
                // built against it without reading Vireo's source. Keys mirror
                // UnsubscribeEngine.blockedWebhookPayload (JSON keys are sorted).
                Text(UnsubscribeWebhook.payloadExample)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: Theme.controlRadius).fill(Color.secondary.opacity(0.06)))
                    .overlay(RoundedRectangle(cornerRadius: Theme.controlRadius).stroke(.quaternary))
            } header: {
                HStack(spacing: 5) {
                    Text("When a page is blocked")
                    Tip("When your DNS filter blocks an unsubscribe page, Vireo can call this webhook with the blocked domain — point it at n8n, Home Assistant, or a Pi-hole script that whitelists the domain. Vireo then waits for the page to become reachable and opens it in your browser. Only called when you click “Unblock via Webhook” on the blocked-page dialog, never automatically.", icon: "bolt.horizontal")
                }
            }
            Section {
                TextField("SpamCop submit address", text: $spamCopRaw,
                          prompt: Text("submit.xxxxx@spam.spamcop.net"))
                    .autocorrectionDisabled()
                if !spamCopRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   !SpamCopSubmission.looksLikeSubmitAddress(spamCopRaw) {
                    Text("That doesn't look like a SpamCop submit address.")
                        .font(.caption).foregroundStyle(.orange)
                }
            } header: {
                HStack(spacing: 5) {
                    Text("Reporting spam")
                    Tip("When a sender's unsubscribe doesn't work, Report Spam… on a message sends an abuse report to the mail host that actually sent it — Vireo works out who that is from the message's own headers, and shows you the report before anything is sent. If you have a SpamCop account, put your personal submit address here and the report sheet will offer to copy them too. Leave it empty and the option never appears.",
                        icon: "exclamationmark.shield")
                }
            }
        }
        .formStyle(.grouped)
        .padding()
    }
}

private struct AdvancedSettings: View {
    @EnvironmentObject var state: AppState
    // IMAP IDLE doorbell (IdleEngine). @AppStorage per the appearance-pref
    // pattern — settings flips never route through an AppState @Published;
    // the onChange nudges the engine to open/close its connections live.
    @AppStorage(IdleEngine.enabledKey) private var idleEnabled = true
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
                HStack {
                    TipLabel("Instant new mail (IMAP IDLE)", "With IDLE on, servers that support it push new INBOX mail the moment it arrives — the scheduled check keeps running either way.", icon: "bolt")
                    Spacer()
                    Toggle("", isOn: $idleEnabled).labelsHidden()
                        .onChange(of: idleEnabled) { state.idleSettingChanged() }
                }
                Divider()
                TipLabel("Configuration", "Edit the configuration directly. Define a server once, then reuse it across accounts by name. Passwords live in Keychain, not here.", icon: "curlybraces")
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
