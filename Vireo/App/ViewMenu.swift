import SwiftUI

/// The View menu's mirrors of the view settings (Settings ▸ Appearance) —
/// every item reads/writes the SAME `@AppStorage` key as its Settings row, so
/// the menu and Settings can never disagree.
///
/// Conventions: few-option settings are submenus (Picker renders checkmarked
/// items); booleans use macOS's Show/Hide verb-flip naming (the View ▸ Show
/// Sidebar precedent) per the owner's ruling, not checkmarks. Items that only
/// mean anything with the assistant configured (badges, Flocks, the
/// summary-backed ones) appear only then — an inert menu item is noise.
/// Observes AppState so those appear/disappear live.
struct ViewMenuItems: View {
    @ObservedObject var state: AppState
    /// Enables the message-inspection items (View Raw Source) — observed so
    /// enable/disable tracks the selection live.
    @ObservedObject var selection: SelectionModel
    @Environment(\.openWindow) private var openWindow
    @AppStorage(ReadingPaneLayout.storageKey) private var readingPaneRaw = ReadingPaneLayout.right.rawValue
    @AppStorage(TextSize.storageKey) private var textSizeRaw = TextSize.standard.rawValue
    @AppStorage(AppearanceMode.storageKey) private var appearanceRaw = AppearanceMode.system.rawValue
    @AppStorage("pmListPreview") private var listPreview = "summary"
    @AppStorage(ReaderView.defaultModeKey) private var readerDefaultMode = ReaderView.Mode.reader.rawValue
    @AppStorage(ReaderView.showSummaryInReaderKey) private var showSummaryInReader = true
    @AppStorage("pmShowAssistantBadges") private var showAssistantBadges = true
    @AppStorage(MailKind.showFlocksKey) private var showFlocks = true

    private var summariesAvailable: Bool { state.llm.isConfigured && state.llm.summaries }

    var body: some View {
        Picker("Reading Pane", selection: $readingPaneRaw) {
            ForEach(ReadingPaneLayout.allCases) { layout in
                Text(layout.label).tag(layout.rawValue)
            }
        }
        Picker("Text Size", selection: $textSizeRaw) {
            ForEach(TextSize.allCases) { size in
                Text(size.label).tag(size.rawValue)
            }
        }
        // Theme applies imperatively (NSApp.appearance) — same side effect as
        // the Settings row's onChange.
        Picker("Theme", selection: Binding(
            get: { appearanceRaw },
            set: { appearanceRaw = $0; AppearanceMode.applyCurrent() })) {
            ForEach(AppearanceMode.allCases) { mode in
                Text(mode.label).tag(mode.rawValue)
            }
        }
        Divider()
        // Which mode a message opens in (the reader's Reader/Original toggle
        // sets it per message; this is the default).
        Picker("Open Messages In", selection: $readerDefaultMode) {
            ForEach(ReaderView.Mode.allCases, id: \.rawValue) { mode in
                Text(mode.rawValue).tag(mode.rawValue)
            }
        }
        if summariesAvailable {
            // Row preview line: the AI summary or the message's opening text.
            // Without summaries there's only one behavior — no menu to offer
            // (Settings keeps the row, with the explanation).
            Picker("List Preview", selection: $listPreview) {
                Text("Message Summary").tag("summary")
                Text("Message Text").tag("body")
            }
        }
        if summariesAvailable || state.llm.isConfigured {
            Divider()
        }
        if summariesAvailable {
            Button(showSummaryInReader ? "Hide Summary in Message View"
                                       : "Show Summary in Message View") {
                showSummaryInReader.toggle()
            }
        }
        if state.llm.isConfigured {
            Button(showAssistantBadges ? "Hide Assistant Badges" : "Show Assistant Badges") {
                showAssistantBadges.toggle()
            }
            Button(showFlocks ? "Hide Flocks" : "Show Flocks") {
                showFlocks.toggle()
            }
        }
        Divider()
        // View ▸ View Raw Source — headers/body/MIME exactly as stored, for
        // the selected message (Apple Mail's View ▸ Message ▸ Raw Source
        // idiom, same ⌥⌘U). The subject rides the window title, so the
        // reader's message resolves first (menu-bar parity 2026-08-21).
        Button("View Raw Source") {
            Task {
                if let m = await state.selectedReaderMessage() {
                    openWindow(id: "raw-source",
                               value: RawSourceRequest(messageID: m.id, subject: m.subject))
                }
            }
        }
        .keyboardShortcut("u", modifiers: [.command, .option])
        .disabled(selection.selectedMessageID == nil)
        Divider()
    }
}
