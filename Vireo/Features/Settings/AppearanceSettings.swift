import SwiftUI

/// Settings ▸ Appearance — how Vireo looks and behaves at the app level: light/dark
/// override, reading type size, how much of the mailbox the list shows, and how often
/// it syncs mail. The visual prefs persist via @AppStorage (TextSize pattern — settings
/// flips never route through an AppState @Published); the sync interval also nudges
/// AppState to re-arm its timer.
struct AppearanceSettings: View {
    @EnvironmentObject var state: AppState
    @AppStorage(AppearanceMode.storageKey) private var appearanceRaw = AppearanceMode.system.rawValue
    @AppStorage(TextSize.storageKey) private var textSizeRaw = TextSize.standard.rawValue
    @AppStorage("pmListLimit") private var listLimit = 2000
    @AppStorage("pmListPreview") private var listPreview = "summary"
    @AppStorage("pmListPreviewChars") private var listPreviewChars = 120
    @AppStorage("pmShowAssistantBadges") private var showAssistantBadges = true
    @EnvironmentObject private var appState: AppState

    private var summariesAvailable: Bool { appState.llm.isConfigured && appState.llm.summaries }
    @AppStorage(SyncInterval.storageKey) private var syncMinutes = SyncInterval.defaultMinutes

    var body: some View {
        Form {
            Section("Appearance") {
                // Control + its tip share ONE form row: macOS grouped forms
                // ignore .listRowSeparator, so a sibling-row tip always draws
                // a hairline above itself. (Same pattern for every tip below.)
                VStack(alignment: .leading, spacing: 6) {
                    Picker("Appearance", selection: $appearanceRaw) {
                        ForEach(AppearanceMode.allCases) { mode in
                            Text(mode.label).tag(mode.rawValue)
                        }
                    }
                    .onChange(of: appearanceRaw) { AppearanceMode.applyCurrent() }
                    Tip("System follows your Mac's appearance. Light and Dark pin Vireo regardless of the system setting — the Reader restyles with it; Original view keeps the sender's own colors.", icon: "circle.lefthalf.filled")
                }
            }

            Section("Text size") {
                VStack(alignment: .leading, spacing: 6) {
                    Picker("Text size", selection: $textSizeRaw) {
                        ForEach(TextSize.allCases) { size in
                            Text(size.label).tag(size.rawValue)
                        }
                    }
                    Tip("Type size for the message list and Reader view. Applies immediately, including to the open message. Compose and the sidebar are unaffected.", icon: "textformat.size")
                }
            }

            Section("Message list") {
                VStack(alignment: .leading, spacing: 6) {
                    Picker("Preview line", selection: $listPreview) {
                        Text("First characters of the message").tag("body")
                        Text("Message summary").tag("summary")
                            .selectionDisabled(!summariesAvailable)
                    }
                    // The length field is subordinate to the picker's "body"
                    // choice — it rides in the same row as picker + tip.
                    if listPreview == "body" {
                        HStack(spacing: 12) {
                            Text("Preview length")
                            Spacer(minLength: 12)
                            TextField("", value: $listPreviewChars, format: .number)
                                .frame(width: 80).multilineTextAlignment(.trailing).textFieldStyle(.roundedBorder)
                            Text("characters").foregroundStyle(.secondary)
                        }
                    }
                    if summariesAvailable {
                        Tip("Each row's second line: the opening text of the message, or the assistant's one-line summary.", icon: "text.quote")
                    } else {
                        Tip("Each row's second line shows the opening text of the message. **Message summary** needs the assistant's summaries turned on first — enable them in Settings ▸ Assistant.", icon: "text.quote")
                    }
                }
                if !summariesAvailable {
                    Button("Open Assistant settings") { appState.requestedSettingsTab = .assistant }
                }
                VStack(alignment: .leading, spacing: 6) {
                    Toggle("Assistant badges", isOn: $showAssistantBadges)
                    Tip("The small colored pills on list rows showing the assistant's verdict — OK, Flag?, Spam, Trusted, and the sparkles mark on summarized mail. Hiding them keeps the summary line; the Assistant panel still shows every decision.", icon: "checkmark.seal")
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 12) {
                        Text("Emails to load")
                        Spacer(minLength: 12)
                        TextField("", value: $listLimit, format: .number)
                            .frame(width: 80).multilineTextAlignment(.trailing).textFieldStyle(.roundedBorder)
                    }
                    Tip("How many of the newest emails the list loads by default. Enter 0 to load all of them. The whole mailbox is always searchable either way, and “Load all” in the list footer loads everything for one view. Higher values load more slowly on very large mailboxes.", icon: "list.number")
                }
            }

            Section("Checking for mail") {
                VStack(alignment: .leading, spacing: 6) {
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
                    Tip("How often Vireo syncs mail in the background, in minutes (minimum 1). Vireo also checks the moment you open it and whenever you press the refresh button in the message list.", icon: "arrow.triangle.2.circlepath")
                }
            }
        }
        .formStyle(.grouped).padding()
    }
}
