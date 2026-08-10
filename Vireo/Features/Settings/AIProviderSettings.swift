import SwiftUI
import AppKit

/// Settings ▸ AI Assistant ▸ AI Providers: the named-engine roster and the
/// per-task assignments. The built-in assistant engine (the Engine section
/// above this one) stays the zero-setup path; providers added here are
/// ADDITIONAL engines — more Ollama boxes, OpenAI-compatible endpoints, the
/// Claude API, or on-device — that any AI task can be pointed at.
///
/// API keys go straight to the Keychain (`AIProviderKeyStore`), never into
/// config.json; deleting a provider deletes its key and clears any task
/// assignment referencing it.
struct AIProvidersSection: View {
    @Binding var draft: LLMConfig
    var commit: () -> Void

    var body: some View {
        Section("AI Providers") {
            ForEach($draft.providers) { $provider in
                AIProviderRow(provider: $provider,
                              isDefault: draft.defaultProviderID == provider.id,
                              config: draft,
                              commit: commit,
                              remove: { remove(provider.id) })
            }

            HStack(spacing: 6) {
                Menu("Add Provider…") {
                    ForEach(AIProviderKind.allCases) { kind in
                        Button(kind.title) { add(kind) }
                    }
                }
                .fixedSize()
                .disabled(!draft.enabled)
                Tip("On-device Apple Intelligence, another Ollama box, any OpenAI-compatible endpoint, or the Claude API. To judge, summarize, or draft, the AI reads each message's sender, subject, and an excerpt of its text — on-device that never leaves the Mac; a server provider receives exactly that and nothing else. API keys live in the macOS Keychain.",
                    icon: "cpu",
                    link: ("Privacy policy", URL(string: "https://dearvireo.com/privacy.html")!))
            }

            taskPicker("Default engine", selection: $draft.defaultProviderID,
                       noneLabel: "None — assistant dormant")
            taskPicker("Spam & screening", selection: $draft.detectionProviderID,
                       noneLabel: "Default engine")
            taskPicker("Summaries", selection: $draft.summaryProviderID,
                       noneLabel: "Default engine")
            HStack(spacing: 6) {
                taskPicker("Compose assist", selection: $draft.composeProviderID,
                           noneLabel: "Default engine")
                Tip("Writing is harder than screening — the small on-device model that classifies spam acceptably measurably fumbles rewrites. Point Compose assist at a stronger engine without moving anything else.", icon: "sparkles")
            }
        }
    }

    private func taskPicker(_ label: String, selection: Binding<UUID?>,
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

    private func add(_ kind: AIProviderKind) {
        var p = AIProvider()
        p.kind = kind
        p.model = kind.defaultModel
        draft.providers.append(p)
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

/// One provider's editor: name, endpoint, model, key, and a reachability test.
struct AIProviderRow: View {
    @Binding var provider: AIProvider
    var isDefault: Bool
    var config: LLMConfig
    var commit: () -> Void
    var remove: () -> Void

    @State private var apiKey: String = ""
    @State private var keyLoaded = false
    @State private var testResult: String?
    @State private var testing = false

    var body: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 8) {
                TextField("Name", text: $provider.name,
                          prompt: Text(provider.kind.title))
                    .onSubmit(commit)
                if provider.kind.needsBaseURL {
                    TextField("Endpoint URL", text: $provider.baseURL,
                              prompt: Text(provider.kind == .ollama
                                           ? "http://ollama.local:11434"
                                           : "https://api.openai.com"))
                        .onSubmit(commit)
                }
                if provider.kind == .anthropic {
                    TextField("Endpoint URL", text: $provider.baseURL,
                              prompt: Text(AnthropicChatClient.defaultBaseURL))
                        .onSubmit(commit)
                }
                if provider.kind != .appleIntelligence {
                    TextField("Model", text: $provider.model)
                        .onSubmit(commit)
                }
                if provider.kind.usesAPIKey {
                    SecureField("API key", text: $apiKey,
                                prompt: Text("stored in the macOS Keychain"))
                        .onChange(of: apiKey) {
                            guard keyLoaded else { return }
                            AIProviderKeyStore.write(apiKey, for: provider.id)
                        }
                }
                if provider.kind == .appleIntelligence {
                    let availability = AppleIntelligenceAvailability.probe()
                    Text(availability.explanation)
                        .font(.caption)
                        .foregroundStyle(availability == .available ? Color.secondary : Color.orange)
                    // Eligible but switched off: hand the user the exact door.
                    if availability == .notEnabled {
                        Button("Enable Apple Intelligence in System Settings…") {
                            let pane = URL(string: "x-apple.systempreferences:com.apple.Siri-Settings.extension")!
                            NSWorkspace.shared.open(pane)
                        }
                    }
                }
                HStack(spacing: 10) {
                    Button("Test") { runTest() }
                        .disabled(testing || !provider.isReady)
                    if testing { ProgressView().controlSize(.small) }
                    if let testResult {
                        Text(testResult).font(.caption).foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    Button("Remove", role: .destructive, action: remove)
                }
            }
            .padding(.vertical, 4)
            .onAppear {
                guard !keyLoaded else { return }
                apiKey = AIProviderKeyStore.read(provider.id) ?? ""
                keyLoaded = true
            }
        } label: {
            HStack(spacing: 8) {
                Text(provider.displayName)
                if isDefault {
                    Text("Default").font(.caption)
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(Capsule().fill(Theme.accent.opacity(0.18)))
                }
                Spacer(minLength: 0)
                Text(provider.kind == .appleIntelligence ? "on-device" : provider.model)
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func runTest() {
        testing = true
        testResult = nil
        let client = config.makeClient(for: provider)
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
