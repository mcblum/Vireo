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
    @AppStorage(SyncInterval.storageKey) private var syncMinutes = SyncInterval.defaultMinutes

    var body: some View {
        Form {
            Section("Appearance") {
                Picker("Appearance", selection: $appearanceRaw) {
                    ForEach(AppearanceMode.allCases) { mode in
                        Text(mode.label).tag(mode.rawValue)
                    }
                }
                .onChange(of: appearanceRaw) { AppearanceMode.applyCurrent() }
                Text("System follows your Mac's appearance. Light and Dark pin Vireo regardless of the system setting — the Reader restyles with it; Original view keeps the sender's own colors.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section("Text size") {
                Picker("Text size", selection: $textSizeRaw) {
                    ForEach(TextSize.allCases) { size in
                        Text(size.label).tag(size.rawValue)
                    }
                }
                Text("Type size for the message list and Reader view. Applies immediately, including to the open message. Compose and the sidebar are unaffected.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section("Message list") {
                HStack(spacing: 12) {
                    Text("Emails to load")
                    Spacer(minLength: 12)
                    TextField("", value: $listLimit, format: .number)
                        .frame(width: 80).multilineTextAlignment(.trailing).textFieldStyle(.roundedBorder)
                }
                Text("How many of the newest emails the list loads by default. Enter 0 to load all of them. The whole mailbox is always searchable either way, and “Load all” in the list footer loads everything for one view. Higher values load more slowly on very large mailboxes.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section("Checking for mail") {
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
                Text("How often Vireo syncs mail in the background, in minutes (minimum 1). Vireo also checks the moment you open it and whenever you press the refresh button in the message list.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped).padding()
    }
}
