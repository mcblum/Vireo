import SwiftUI

/// Settings ▸ Appearance — two flat sections of label:control rows (Matt's
/// ruling 2026-07-15: no per-setting heading+title+explanation stacks; a row
/// earns prose only when the control genuinely can't speak for itself).
/// Visual prefs persist via @AppStorage (TextSize pattern — settings flips
/// never route through an AppState @Published); the sync interval also nudges
/// AppState to re-arm its timer.
struct AppearanceSettings: View {
    @EnvironmentObject var state: AppState
    /// Observed directly (not via AppState) so deleting a rule updates the
    /// list live — the store publishes, AppState doesn't re-publish it.
    @ObservedObject private var viewMemory: ReaderViewMemoryStore

    init(viewMemory: ReaderViewMemoryStore) {
        self.viewMemory = viewMemory
    }
    @AppStorage(AppearanceMode.storageKey) private var appearanceRaw = AppearanceMode.system.rawValue
    @AppStorage(TextSize.storageKey) private var textSizeRaw = TextSize.standard.rawValue
    @AppStorage(ReadingPaneLayout.storageKey) private var readingPaneRaw = ReadingPaneLayout.right.rawValue
    @AppStorage(AppState.composeNewInWindowKey) private var composeNewInWindow = false
    @AppStorage("pmListLimit") private var listLimit = 2000
    @AppStorage("pmListPreview") private var listPreview = "summary"
    @AppStorage("pmListPreviewChars") private var listPreviewChars = 120
    @AppStorage("pmShowAssistantBadges") private var showAssistantBadges = true
    @AppStorage("pmShowGroupedAccountIcons") private var showGroupedAccountIcons = true
    // Flocks visibility (assistant-only). `showFlocks` is the master — off hides
    // the sidebar FLOCKS section AND the summary glyph; `showFlockInSummary` is
    // the finer control for just the glyph. Both default on.
    @AppStorage(MailKind.showFlocksKey) private var showFlocks = true
    @AppStorage(MailKind.showFlockInSummaryKey) private var showFlockInSummary = true
    @AppStorage(ReaderView.showSummaryInReaderKey) private var showSummaryInReader = true
    @AppStorage(ReaderView.defaultModeKey) private var readerDefaultMode = ReaderOpenMode.fallback.rawValue
    @AppStorage(ReaderView.keepModeAcrossMessagesKey) private var readerKeepMode = false
    @AppStorage(SyncInterval.storageKey) private var syncMinutes = SyncInterval.defaultMinutes

    private var summariesAvailable: Bool { state.llm.isConfigured && state.llm.summaries }

    private var readerOpenMode: ReaderOpenMode { ReaderOpenMode(storedValue: readerDefaultMode) }

    // Saved sender views (list narrowing, Sender-rules convention).
    @State private var senderPrefSearch = ""
    @FocusState private var senderPrefSearchFocused: Bool
    private var filteredSenderPrefs: [(key: String, value: ReaderViewMemoryStore.ViewChoice)] {
        let all = viewMemory.senderPrefs.sorted { $0.key < $1.key }
        let q = senderPrefSearch.trimmingCharacters(in: .whitespaces).lowercased()
        return q.isEmpty ? all : all.filter { $0.key.contains(q) }
    }

    // Default-app row state (see DefaultMailClient).
    @State private var isDefaultMailApp = false
    @State private var mailtoHandlerName: String?
    @State private var defaultAppNote: String?

    var body: some View {
        Form {
            Section("Appearance") {
                HStack {
                    Text("Theme")
                    Spacer()
                    CapsulePicker(selection: $appearanceRaw, options: AppearanceMode.allCases.map(\.rawValue)) { raw in
                        Text(AppearanceMode(rawValue: raw)?.label ?? raw)
                    }
                    .onChange(of: appearanceRaw) { AppearanceMode.applyCurrent() }
                }
                HStack {
                    Text("Text size")
                    Spacer()
                    CapsulePicker(selection: $textSizeRaw, options: TextSize.allCases.map(\.rawValue)) { raw in
                        Text(TextSize(rawValue: raw)?.label ?? raw)
                    }
                }
                HStack {
                    Text("Reading pane")
                    Spacer()
                    CapsulePicker(selection: $readingPaneRaw, options: ReadingPaneLayout.allCases.map(\.rawValue)) { raw in
                        Text(ReadingPaneLayout(rawValue: raw)?.label ?? raw)
                    }
                }
            }

            Section("Messaging") {
                HStack {
                    Text("New messages open in")
                    Spacer()
                    CapsulePicker(selection: $composeNewInWindow, options: [false, true]) { inWindow in
                        Text(inWindow ? "New window" : "Inline")
                    }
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
                // Which mode a message opens in (Automatic: by how the HTML is
                // built — ReaderOpenMode), and whether flipping the reader's
                // Reader/Original toggle carries to the next message you select.
                // A flip is always remembered for its sender (Saved sender views).
                HStack {
                    Text("Messages open in")
                    Spacer()
                    CapsulePicker(selection: $readerDefaultMode, options: ReaderOpenMode.allCases.map(\.rawValue)) { raw in
                        Text(raw)
                    }
                }
                Text(readerOpenMode.explanation)
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Keep that choice when switching messages", isOn: $readerKeepMode)
                Text(readerKeepMode
                     ? "Switching a message's view keeps every message after it in that view, and is remembered for its sender."
                     : "Switching a message's view is remembered for its sender; other messages keep their own default.")
                    .font(.caption).foregroundStyle(.secondary)
                // Hides the READER's summary strip only — the list's summary
                // preview stays governed by "Preview line" above.
                Toggle("Summary in message view", isOn: $showSummaryInReader)
                Toggle("Assistant badges", isOn: $showAssistantBadges)
                // Flocks are assistant-only, so these appear only when it's on.
                // Master + sub: the summary-glyph toggle is inert (and disabled)
                // when Flocks are hidden entirely.
                if state.llm.isConfigured {
                    Toggle("Show Flocks", isOn: $showFlocks)
                    Toggle("Show Flock category in message summary", isOn: $showFlockInSummary)
                        .disabled(!showFlocks)
                }
                // Grouped sidebar rows can drop their icons for a tighter
                // list — the group header carries the identity. Loose
                // top-level accounts always keep theirs.
                Toggle("Show icons for accounts in groups", isOn: $showGroupedAccountIcons)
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

            // The standing per-sender view rules saved from the reader's pin
            // menu. Section appears only once at least one exists — an empty
            // management list is noise (owner: "where do those show up?",
            // 2026-07-29 — this is where). Same search + count + fixed-height
            // boxed list as Sender rules, so a long list never balloons the form.
            if !viewMemory.senderPrefs.isEmpty {
                Section("Saved sender views") {
                    Text("Messages from these senders open in the saved view. Save one from the pin beside the reader's Reader/Original toggle.")
                        .font(.caption).foregroundStyle(.secondary)
                    // Boxed like a real search field: in a grouped Form a bare
                    // TextField renders its TITLE as a left-hand label ("Search"
                    // sat beside the input, which read as two unrelated things)
                    // and the input area was invisible until clicked. Empty
                    // title + a visible box + whole-row click-to-focus.
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass").font(.caption).foregroundStyle(.secondary)
                        TextField("", text: $senderPrefSearch, prompt: Text("Search saved views"))
                            .textFieldStyle(.plain)
                            .focused($senderPrefSearchFocused)
                        if !senderPrefSearch.isEmpty {
                            Button { senderPrefSearch = "" } label: {
                                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                        Spacer(minLength: 8)
                        Text("\(viewMemory.senderPrefs.count)")
                            .font(.caption).foregroundStyle(.tertiary).monospacedDigit()
                    }
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: Theme.controlRadius)
                        .fill(Color.secondary.opacity(0.08)))
                    .contentShape(Rectangle())
                    .onTapGesture { senderPrefSearchFocused = true }
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(filteredSenderPrefs, id: \.key) { sender, choice in
                                HStack(spacing: 12) {
                                    Text(sender)
                                    Text(choice.summary).font(.caption).foregroundStyle(.secondary)
                                    Spacer(minLength: 12)
                                    HoverIconButton(size: CGSize(width: 26, height: 24),
                                                    action: { viewMemory.setSenderPref(nil, for: sender) }) {
                                        Image(systemName: "trash").font(.system(size: 12))
                                    }
                                    .help("Stop saving a view for \(sender)")
                                }
                                .padding(.vertical, 4).padding(.horizontal, 8)
                                Divider()
                            }
                            if filteredSenderPrefs.isEmpty {
                                Text("No matches").font(.caption).foregroundStyle(.tertiary)
                                    .padding(.vertical, 6).padding(.horizontal, 8)
                            }
                        }
                    }
                    .frame(height: 160)
                    .background(RoundedRectangle(cornerRadius: Theme.controlRadius).fill(Color.secondary.opacity(0.06)))
                    .overlay(RoundedRectangle(cornerRadius: Theme.controlRadius).strokeBorder(Color.secondary.opacity(0.20)))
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
