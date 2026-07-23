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
    @AppStorage(ReaderView.showSummaryInReaderKey) private var showSummaryInReader = true
    @AppStorage(ReaderView.defaultModeKey) private var readerDefaultMode = ReaderView.Mode.reader.rawValue
    @AppStorage(ReaderView.keepModeAcrossMessagesKey) private var readerKeepMode = false
    @AppStorage(SyncInterval.storageKey) private var syncMinutes = SyncInterval.defaultMinutes

    private var summariesAvailable: Bool { state.llm.isConfigured && state.llm.summaries }

    /// The mode the user would be switching TO — names the non-default one, so the
    /// caption under the toggle describes their actual gesture.
    private var otherReaderMode: String {
        (ReaderView.Mode(rawValue: readerDefaultMode) ?? .reader) == .reader
            ? ReaderView.Mode.original.rawValue : ReaderView.Mode.reader.rawValue
    }

    // Default-app row state (see DefaultMailClient).
    @State private var isDefaultMailApp = false
    @State private var mailtoHandlerName: String?
    @State private var defaultAppNote: String?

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
                    Text("Inline").tag(false)
                    Text("New window").tag(true)
                }
                // The picker shows the EFFECTIVE mode: without assistant summaries
                // the list falls back to body snippets (see MessageListView.
                // bodyPreviewMode), so the row must say "First characters" — a
                // selected-but-greyed "Message summary" was a lie both ways. The
                // stored pref survives, so enabling summaries later restores it.
                Picker("Preview line", selection: Binding(
                    get: { summariesAvailable ? listPreview : "body" },
                    set: { listPreview = $0 }
                )) {
                    Text("Message summary").tag("summary")
                        .selectionDisabled(!summariesAvailable)
                    Text("First characters of the message").tag("body")
                }
                // Always shown: body text now backs BOTH modes — it's the whole
                // line in body mode, and the fallback for messages the assistant
                // hasn't summarized in summary mode — so its length is never a
                // setting that does nothing.
                HStack(spacing: 12) {
                    Text("Preview length")
                    Spacer(minLength: 12)
                    TextField("", value: $listPreviewChars, format: .number)
                        .frame(width: 80).multilineTextAlignment(.trailing).textFieldStyle(.roundedBorder)
                    Text("characters").foregroundStyle(.secondary)
                }
                if summariesAvailable && listPreview == "summary" {
                    Text("Messages without a summary show this much of the message text instead.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                // The one affordance that can't speak for itself: why the first
                // option is unavailable, and where to change that.
                if !summariesAvailable {
                    HStack {
                        Text("Message summaries need the assistant's summaries turned on.")
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("Open Assistant settings") { state.requestedSettingsTab = .assistant }
                            .controlSize(.small)
                    }
                }
                // Which mode a message opens in, and whether flipping the reader's
                // Reader/Original toggle carries to the next message you select.
                Picker("Messages open in", selection: $readerDefaultMode) {
                    ForEach(ReaderView.Mode.allCases, id: \.self) { mode in
                        Text(mode.rawValue).tag(mode.rawValue)
                    }
                }
                Toggle("Keep that choice when switching messages", isOn: $readerKeepMode)
                Text(readerKeepMode
                     ? "Switching one message to \(otherReaderMode) keeps every message after it in \(otherReaderMode)."
                     : "Switching one message to \(otherReaderMode) affects only that message.")
                    .font(.caption).foregroundStyle(.secondary)
                // Hides the READER's summary strip only — the list's summary
                // preview stays governed by "Preview line" above.
                Toggle("Summary in message view", isOn: $showSummaryInReader)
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

            Section("Default app") {
                HStack(spacing: 12) {
                    Text("Default email app")
                    Spacer(minLength: 12)
                    if isDefaultMailApp {
                        Label("Vireo", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.secondary)
                    } else {
                        if let mailtoHandlerName {
                            Text(mailtoHandlerName).foregroundStyle(.secondary)
                        }
                        Button("Use Vireo…") { makeDefaultMailApp() }
                    }
                }
                if let defaultAppNote {
                    Text(defaultAppNote).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped).padding()
        .onAppear { refreshDefaultApp() }
    }

    private func refreshDefaultApp() {
        isDefaultMailApp = DefaultMailClient.isDefault
        mailtoHandlerName = isDefaultMailApp ? nil : DefaultMailClient.currentHandler?.name
    }

    private func makeDefaultMailApp() {
        defaultAppNote = nil
        Task {
            do { try await DefaultMailClient.makeDefault() }
            catch {
                // The user declined macOS's confirmation, or LaunchServices refused.
                defaultAppNote = "Not changed — you can also set this in System Settings › Desktop & Dock."
            }
            refreshDefaultApp()
        }
    }
}
