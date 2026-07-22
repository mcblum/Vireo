import SwiftUI
import Sparkle

/// Settings ▸ Updates — the running version, any newer version Sparkle has found and
/// staged, a manual "Check for Updates", and the automatic-check toggle. The update
/// controls used to live in Diagnostics, where nobody thought to look; this is where
/// people expect them. The toggle binds to Sparkle's own persisted setting.
struct UpdatesSettings: View {
    @EnvironmentObject var appUpdater: AppUpdater
    var body: some View {
        // Nested content view so UpdaterMenuModel (which needs the SPUUpdater at init) can
        // be a @StateObject — the same shape as CheckForUpdatesCommand. `updateReady` is
        // @Published on appUpdater, so a staged update re-renders this and updates the row.
        UpdatesSettingsContent(updater: appUpdater.updater, updateReady: appUpdater.updateReady)
    }
}

private struct UpdatesSettingsContent: View {
    let updater: SPUUpdater
    let updateReady: String?
    @StateObject private var menu: UpdaterMenuModel
    // Mirrors Sparkle's persisted automaticallyChecksForUpdates (SPUUpdater isn't
    // observable) — seeded onAppear, written back on toggle.
    @State private var autoCheckUpdates = true
    @State private var autoDownloadUpdates = true

    init(updater: SPUUpdater, updateReady: String?) {
        self.updater = updater
        self.updateReady = updateReady
        _menu = StateObject(wrappedValue: UpdaterMenuModel(updater))
    }

    var body: some View {
        Form {
            Section("Version") {
                LabeledContent("You’re running", value: "Vireo \(ReleaseNotes.appVersion)")
                if let ready = updateReady {
                    LabeledContent("Update ready") {
                        Text("Vireo \(ready)").foregroundStyle(Theme.accent)
                    }
                    Text(autoDownloadUpdates
                         ? "Downloaded and ready — click “Relaunch to update” in the sidebar, or just quit Vireo and it installs itself."
                         : "Choose Install now or Install on quit in the sidebar.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    LabeledContent("Latest found",
                                   value: menu.sessionInProgress ? "Checking…" : "You’re up to date")
                }
            }

            Section("Software updates") {
                Button(menu.sessionInProgress ? "Checking for Updates…" : "Check for Updates…") {
                    updater.checkForUpdates()
                }
                .disabled(!menu.canCheckForUpdates)

                // Toggle + tip share ONE form row (grouped forms ignore
                // .listRowSeparator, so a sibling-row tip draws a hairline).
                VStack(alignment: .leading, spacing: 6) {
                    Toggle("Check for updates automatically", isOn: $autoCheckUpdates)
                        .onChange(of: autoCheckUpdates) {
                            updater.automaticallyChecksForUpdates = autoCheckUpdates
                        }
                    Tip("On by default. Vireo asks its update server for the latest version shortly after launch and about every 30 minutes; the request reveals your IP address and Vireo's version — nothing else. Turn this off and Vireo only checks when you press Check for Updates.", icon: "arrow.down.circle")
                }
                VStack(alignment: .leading, spacing: 6) {
                    Toggle("Download updates in the background", isOn: $autoDownloadUpdates)
                        .onChange(of: autoDownloadUpdates) {
                            updater.automaticallyDownloadsUpdates = autoDownloadUpdates
                        }
                        .disabled(!autoCheckUpdates)
                    Tip("On by default. A new version downloads quietly, then the sidebar shows “Relaunch to update” — one click and it's running, no waiting. If you never click it, the update installs when you next quit Vireo, so you're on the new version the next time you open it. Turn this off to be asked first: the sidebar then offers **Install now** or **Install on quit**, and nothing downloads until you choose.", icon: "square.and.arrow.down")
                }
            }
        }
        .formStyle(.grouped).padding()
        .onAppear {
            autoCheckUpdates = updater.automaticallyChecksForUpdates
            autoDownloadUpdates = updater.automaticallyDownloadsUpdates
        }
    }
}
