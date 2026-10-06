import SwiftUI
import Sparkle

/// Help menu — replaces the broken default "Vireo Help" item with working entries.
struct HelpMenuCommands: View {
    let state: AppState
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button("What's New in Vireo") { openWindow(id: "whatsnew") }
        Button("Setup Wizard…") { state.showOnboarding = true }
        Divider()
        Button("Report an Issue…") { openWindow(id: "report-issue") }
    }
}

/// "About Vireo" → opens the custom About window (see AboutView).
private struct AboutMenuCommand: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button("About Vireo") { openWindow(id: "about") }
    }
}

/// ⌘, → opens the Settings window. (Lives in a view so it can read `openWindow`,
/// which isn't available directly in the `.commands` builder.)
private struct SettingsMenuCommand: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button("Settings…") { openWindow(id: "settings") }
            .keyboardShortcut(",", modifiers: .command)
    }
}

/// The app-menu trio — Settings, the custom About panel, and "Check for
/// Updates…" just under About — bundled into one `Commands` conformance so
/// the App's `.commands` result builder (10-element cap) stays under budget.
struct AppMenuCommands: Commands {
    let updater: SPUUpdater
    var body: some Commands {
        CommandGroup(replacing: .appSettings) { SettingsMenuCommand() }
        // Custom About panel (app icon, version, developer credit) in place of the default.
        CommandGroup(replacing: .appInfo) { AboutMenuCommand() }
        // "Check for Updates…" in the app menu, just under "About Vireo".
        CommandGroup(after: .appInfo) {
            CheckForUpdatesCommand(updater: updater)
        }
    }
}
