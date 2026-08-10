import SwiftUI
import AppKit

/// Settings ▸ AI Assistant ▸ AI Providers — on the house list conventions
/// (owner correction 2026-08-10: no invented UI): `HoverRow` rows with a
/// hover-revealed remove, an Add button whose sub-menu picks the kind, and a
/// sheet editor (the Accounts/Servers idiom) with the model chosen from a
/// dropdown fetched off the endpoint. Task assignments live in their own
/// section (`AIAssignmentsSection`), not under the Add button.
///
/// API keys go straight to the Keychain (`AIProviderKeyStore`) on Save;
/// deleting a provider deletes its key and clears any task assignment
/// referencing it.
struct AIProvidersSection: View {
    @Binding var draft: LLMConfig
    var commit: () -> Void

    /// The provider open in the editor sheet; `newlyAdded` makes Cancel
    /// remove it again instead of leaving an empty husk in the list.
    @State private var editing: AIProvider?
    @State private var newlyAdded = false

    var body: some View {
        Section {
            ForEach(draft.providers) { provider in
                HoverRow(onTap: { newlyAdded = false; editing = provider }) {
                    HStack(spacing: 8) {
                        Text(provider.displayName).lineLimit(1)
                        if draft.defaultProviderID == provider.id {
                            capsule("Default", tint: Theme.accent)
                        }
                        if provider.kind == .appleIntelligence {
                            capsule("on-device", tint: .green)
                        } else if !provider.model.isEmpty {
                            Text(provider.model).font(.caption).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle)
                        }
                        if !provider.isReady {
                            capsule("needs setup", tint: .orange)
                        }
                    }
                } trailing: {
                    // ONE default, set from the row (owner correction: a
                    // per-sheet checkbox read as many defaults being possible).
                    if draft.defaultProviderID != provider.id, provider.isReady {
                        SetDefaultPill { setDefault(provider.id) }
                    }
                    Button { remove(provider.id) } label: {
                        Image(systemName: "minus.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .help("Remove this provider")
                }
                .listRowInsets(EdgeInsets(top: 2, leading: 6, bottom: 2, trailing: 6))
            }
            if draft.providers.isEmpty {
                Text("No providers yet.").font(.caption).foregroundStyle(.tertiary)
            }

            // The house add button (Add Account / Add Signature chrome) — it
            // opens the kind menu, but reads as a regular button.
            Menu {
                ForEach(AIProviderKind.allCases) { kind in
                    Button(kind.title) { add(kind) }
                }
            } label: {
                Label("Add Provider", systemImage: "plus")
            }
            .fixedSize()
            .disabled(!draft.enabled)
        } header: {
            HStack(spacing: 5) {
                Text("AI providers")
                Tip("The engines the AI assistant can use: on-device Apple Intelligence, an Ollama box, any OpenAI-compatible endpoint, or the Claude API. To judge, summarize, or draft, the AI reads each message's sender, subject, and an excerpt of its text — on-device that never leaves the Mac; a server provider receives exactly that and nothing else. API keys live in the macOS Keychain.",
                    icon: "cpu",
                    link: ("Privacy policy", URL(string: "https://dearvireo.com/privacy.html")!))
            }
        }
        .sheet(item: $editing) { provider in
            AIProviderEditor(provider: provider,
                             onSave: { saved in
                                 save(saved)
                                 editing = nil
                             },
                             onCancel: {
                                 if newlyAdded { remove(provider.id) }
                                 editing = nil
                             })
        }
    }

    private func setDefault(_ id: UUID) {
        draft.defaultProviderID = id
        commit()
    }

    private func capsule(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(Capsule().fill(tint.opacity(0.18)))
            .foregroundStyle(tint)
    }

    private func add(_ kind: AIProviderKind) {
        var p = AIProvider()
        p.kind = kind
        p.model = kind.defaultModel
        p.baseURL = kind.defaultBaseURL
        draft.providers.append(p)
        newlyAdded = true
        editing = p
    }

    private func save(_ provider: AIProvider) {
        if let idx = draft.providers.firstIndex(where: { $0.id == provider.id }) {
            draft.providers[idx] = provider
        }
        newlyAdded = false
        commit()
    }

    private func remove(_ id: UUID) {
        AIProviderKeyStore.delete(id)
        draft.providers.removeAll { $0.id == id }
        // A dangling assignment silently falls back — clear it explicitly
        // so the pickers show the truth.
        if draft.defaultProviderID == id { draft.defaultProviderID = nil }
        if draft.detectionProviderID == id { draft.detectionProviderID = nil }
        if draft.summaryProviderID == id { draft.summaryProviderID = nil }
        if draft.composeProviderID == id { draft.composeProviderID = nil }
        commit()
    }
}

/// The row's hover-revealed "make this the default" action, with the full
/// Rule #0 contract: capsule fill deepens on hover, pointing-hand cursor.
private struct SetDefaultPill: View {
    let action: () -> Void
    @State private var hovering = false
    @State private var pushedCursor = false

    var body: some View {
        Button(action: action) {
            Text("Set as Default")
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 7).padding(.vertical, 2)
                .background(Capsule().fill(Theme.accent.opacity(hovering ? 0.30 : 0.15)))
                .foregroundStyle(Theme.accent)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help("Make this the default engine for every AI task")
        .onHover { inside in
            withAnimation(.easeInOut(duration: 0.12)) { hovering = inside }
            if inside {
                if !pushedCursor { NSCursor.pointingHand.push(); pushedCursor = true }
            } else if pushedCursor {
                NSCursor.pop(); pushedCursor = false
            }
        }
        .onDisappear { if pushedCursor { NSCursor.pop(); pushedCursor = false } }
    }
}

/// The per-task engine assignments, separate from the roster (the owner's
/// ruling: assignments are not part of the Add flow).
struct AIAssignmentsSection: View {
    @Binding var draft: LLMConfig
    var commit: () -> Void

    var body: some View {
        Section {
            picker("Default engine", selection: $draft.defaultProviderID,
                   noneLabel: "None — assistant dormant")
            picker("Spam & screening", selection: $draft.detectionProviderID,
                   noneLabel: "Default engine")
            picker("Summaries", selection: $draft.summaryProviderID,
                   noneLabel: "Default engine")
            // The ⓘ rides the LABEL, not the control (owner correction).
            Picker(selection: Binding(get: { draft.composeProviderID },
                                      set: { draft.composeProviderID = $0; commit() })) {
                Text("Default engine").tag(UUID?.none)
                ForEach(draft.providers) { p in
                    Text(p.displayName).tag(UUID?.some(p.id))
                }
            } label: {
                HStack(spacing: 5) {
                    Text("Compose assist")
                    Tip("Writing is harder than screening — the small on-device model that classifies spam acceptably measurably fumbles rewrites. Point Compose assist at a stronger engine without moving anything else.", icon: "sparkles")
                }
            }
            .disabled(!draft.enabled)
        } header: {
            HStack(spacing: 5) {
                Text("Engine assignments")
                Tip("Which provider each AI task runs on. Everything follows the default engine unless you point a task somewhere else.", icon: "arrow.triangle.branch")
            }
        }
    }

    private func picker(_ label: String, selection: Binding<UUID?>,
                        noneLabel: String) -> some View {
        Picker(label, selection: selection) {
            Text(noneLabel).tag(UUID?.none)
            ForEach(draft.providers) { p in
                Text(p.displayName).tag(UUID?.some(p.id))
            }
        }
        .onChange(of: selection.wrappedValue) { commit() }
        .disabled(!draft.enabled)
    }
}

/// The provider editor sheet (the Accounts/Servers idiom): edits a copy,
/// Save writes back — including the API key, which goes to the Keychain and
/// never into config. The model field is a dropdown fetched from the
/// endpoint, with a free-text fallback while the list is unavailable.
private struct AIProviderEditor: View {
    let provider: AIProvider
    var onSave: (AIProvider) -> Void
    var onCancel: () -> Void

    @State private var working: AIProvider
    @State private var apiKey = ""
    @State private var keyLoaded = false
    @State private var models: [String] = []
    @State private var fetchingModels = false
    @State private var testing = false
    @State private var testResult: String?

    init(provider: AIProvider,
         onSave: @escaping (AIProvider) -> Void, onCancel: @escaping () -> Void) {
        self.provider = provider
        self.onSave = onSave
        self.onCancel = onCancel
        _working = State(initialValue: provider)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(provider.kind.title)
                .font(.headline)
                .padding(.bottom, 12)

            Form {
                TextField("Name", text: $working.name,
                          prompt: Text(working.kind.title))
                if working.kind.needsBaseURL {
                    TextField("Endpoint URL", text: $working.baseURL,
                              prompt: Text(working.kind == .ollama
                                           ? "http://ollama.local:11434"
                                           : "https://api.openai.com"))
                        .onSubmit { Task { await fetchModels() } }
                }
                if working.kind == .anthropic {
                    TextField("Endpoint URL", text: $working.baseURL,
                              prompt: Text(AnthropicChatClient.defaultBaseURL))
                }
                if working.kind.usesAPIKey {
                    SecureField("API key", text: $apiKey,
                                prompt: Text("stored in the macOS Keychain"))
                        .onSubmit { Task { await fetchModels() } }
                }
                if working.kind != .appleIntelligence {
                    HStack(spacing: 6) {
                        if models.isEmpty {
                            TextField("Model", text: $working.model)
                        } else {
                            Picker("Model", selection: $working.model) {
                                if !working.model.isEmpty, !models.contains(working.model) {
                                    Text(working.model).tag(working.model)
                                }
                                ForEach(models, id: \.self) { Text($0).tag($0) }
                            }
                        }
                        Button { Task { await fetchModels() } } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .buttonStyle(.borderless)
                        .disabled(fetchingModels || !working.isReady)
                        .help("Fetch the model list from the endpoint")
                        if fetchingModels { ProgressView().controlSize(.small) }
                    }
                }
                if working.kind == .appleIntelligence {
                    let availability = AppleIntelligenceAvailability.probe()
                    Text(availability.explanation)
                        .font(.caption)
                        .foregroundStyle(availability == .available ? Color.secondary : Color.orange)
                    if availability == .notEnabled {
                        Button("Enable Apple Intelligence in System Settings…") {
                            let pane = URL(string: "x-apple.systempreferences:com.apple.Siri-Settings.extension")!
                            NSWorkspace.shared.open(pane)
                        }
                    }
                }
            }
            .formStyle(.columns)

            HStack(spacing: 10) {
                Button("Test") { runTest() }
                    .disabled(testing || !working.isReady)
                if testing { ProgressView().controlSize(.small) }
                if let testResult {
                    Text(testResult).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 12)
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    if working.kind.usesAPIKey {
                        AIProviderKeyStore.write(apiKey, for: working.id)
                    }
                    onSave(working)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!working.isReady)
            }
            .padding(.top, 14)
        }
        .padding(20)
        .frame(width: 440)
        .onAppear {
            guard !keyLoaded else { return }
            apiKey = AIProviderKeyStore.read(provider.id) ?? ""
            keyLoaded = true
            Task { await fetchModels() }
        }
    }

    /// Editor-local client for the values as currently typed — the key isn't
    /// in the Keychain until Save, so the config factory can't build this one.
    private func liveClient() -> (any LLMChatting)? {
        switch working.kind {
        case .appleIntelligence:
            return nil
        case .ollama:
            return LLMClient(baseURL: working.baseURL, model: working.model)
        case .openAICompatible:
            return OpenAIChatClient(baseURL: working.baseURL, model: working.model,
                                    apiKey: apiKey.isEmpty ? nil : apiKey)
        case .anthropic:
            return AnthropicChatClient(baseURL: working.baseURL, model: working.model,
                                       apiKey: apiKey.isEmpty ? nil : apiKey)
        }
    }

    @MainActor
    private func fetchModels() async {
        guard working.isReady, working.kind != .appleIntelligence else { return }
        fetchingModels = true
        defer { fetchingModels = false }
        let fetched: [String]?
        switch liveClient() {
        case let client as LLMClient: fetched = try? await client.availableModels()
        case let client as OpenAIChatClient: fetched = try? await client.availableModels()
        case let client as AnthropicChatClient: fetched = try? await client.availableModels()
        default: fetched = nil
        }
        if let fetched, !fetched.isEmpty {
            models = fetched
            if working.model.isEmpty { working.model = fetched[0] }
        }
    }

    private func runTest() {
        testing = true
        testResult = nil
        let client: any LLMChatting
        if working.kind == .appleIntelligence {
            client = provider.isReady ? (LLMConfig().makeClient(for: working)) : AppleIntelligenceUnavailable()
        } else {
            guard let live = liveClient() else { testing = false; return }
            client = live
        }
        Task { @MainActor in
            defer { testing = false }
            do {
                let count = try await client.test()
                testResult = count > 0 ? "Reachable — \(count) model\(count == 1 ? "" : "s")"
                                       : "Reachable"
            } catch {
                testResult = error.localizedDescription
            }
        }
    }
}

/// Placeholder client so an Apple Intelligence test on ineligible hardware
/// reports the availability explanation instead of silently doing nothing.
private struct AppleIntelligenceUnavailable: LLMChatting {
    func chat(system: String, user: String, jsonFormat: Bool,
              schema: [String: Any]?, timeout: TimeInterval) async throws -> String {
        throw NSError(domain: "Vireo", code: 1, userInfo: [
            NSLocalizedDescriptionKey: AppleIntelligenceAvailability.probe().explanation])
    }
    func test() async throws -> Int {
        guard AppleIntelligenceAvailability.probe() == .available else {
            throw NSError(domain: "Vireo", code: 1, userInfo: [
                NSLocalizedDescriptionKey: AppleIntelligenceAvailability.probe().explanation])
        }
        return 1
    }
}
