import SwiftUI

/// Settings ▸ Appearance — two flat sections of label:control rows (Matt's
/// ruling 2026-07-15: no per-setting heading+title+explanation stacks; a row
/// earns prose only when the control genuinely can't speak for itself).
/// Visual prefs persist via @AppStorage (TextSize pattern — settings flips
/// never route through an AppState @Published); the sync interval also nudges
/// AppState to re-arm its timer.
struct AppearanceSettings: View {
    @EnvironmentObject var state: AppState
    @AppStorage(AppearanceMode.storageKey) private var appearanceRaw = AppearanceMode.system.rawValue
    @AppStorage(TextSize.storageKey) private var textSizeRaw = TextSize.standard.rawValue
    @AppStorage(AppState.composeNewInWindowKey) private var composeNewInWindow = false
    @AppStorage("pmListLimit") private var listLimit = 2000
    @AppStorage("pmListPreview") private var listPreview = "summary"
    @AppStorage("pmListPreviewChars") private var listPreviewChars = 120
    @AppStorage("pmShowAssistantBadges") private var showAssistantBadges = true
    @AppStorage(SyncInterval.storageKey) private var syncMinutes = SyncInterval.defaultMinutes

    private var summariesAvailable: Bool { state.llm.isConfigured && state.llm.summaries }

    var body: some View {
        Form {
            Section("Appearance") {
                Picker("Theme", selection: $appearanceRaw) {
                    ForEach(AppearanceMode.allCases) { mode in
                        Text(mode.label).tag(mode.rawValue)
                    }
                }
                .onChange(of: appearanceRaw) { AppearanceMode.applyCurrent() }
                Picker("Text size", selection: $textSizeRaw) {
                    ForEach(TextSize.allCases) { size in
                        Text(size.label).tag(size.rawValue)
                    }
                }
            }

            Section("Messaging") {
                Picker("New messages open in", selection: $composeNewInWindow) {
                    Text("The composer").tag(false)
                    Text("A new window").tag(true)
                }
                Picker("Preview line", selection: $listPreview) {
                    Text("Message summary").tag("summary")
                        .selectionDisabled(!summariesAvailable)
                    Text("First characters of the message").tag("body")
                }
                // Subordinate to the picker's "body" choice.
                if listPreview == "body" {
                    HStack(spacing: 12) {
                        Text("Preview length")
                        Spacer(minLength: 12)
                        TextField("", value: $listPreviewChars, format: .number)
                            .frame(width: 80).multilineTextAlignment(.trailing).textFieldStyle(.roundedBorder)
                        Text("characters").foregroundStyle(.secondary)
                    }
                }
                // The one affordance that can't speak for itself: summaries need
                // the assistant configured before the picker's first choice works.
                if !summariesAvailable {
                    HStack {
                        Text("Summaries need the assistant's summaries turned on.")
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("Open Assistant settings") { state.requestedSettingsTab = .assistant }
                            .controlSize(.small)
                    }
                }
                Toggle("Assistant badges", isOn: $showAssistantBadges)
                HStack(spacing: 12) {
                    Text("Emails to load")
                    Spacer(minLength: 12)
                    TextField("", value: $listLimit, format: .number)
                        .frame(width: 80).multilineTextAlignment(.trailing).textFieldStyle(.roundedBorder)
                    Text("0 = all").foregroundStyle(.secondary)
                }
                HStack(spacing: 12) {
                    Text("Check for new mail every")
                    Spacer(minLength: 12)
                    TextField("", value: $syncMinutes, format: .number)
                        .frame(width: 56).multilineTextAlignment(.trailing).textFieldStyle(.roundedBorder)
                    Stepper("", value: $syncMinutes, in: SyncInterval.minMinutes...SyncInterval.maxMinutes)
                        .labelsHidden()
                    Text(syncMinutes == 1 ? "minute" : "minutes").foregroundStyle(.secondary)
                }
                .onChange(of: syncMinutes) {
                    // Keep a hand-typed value in range (the stepper can't exceed it, the
                    // field can), then re-arm the live timer. Clamping writes the corrected
                    // value back through @AppStorage, which re-enters this closure once more
                    // with an in-range value that reschedules.
                    let clamped = SyncInterval.clamp(syncMinutes)
                    if clamped != syncMinutes { syncMinutes = clamped; return }
                    state.rescheduleAutoSync()
                }
            }
        }
        .formStyle(.grouped).padding()
    }
}
