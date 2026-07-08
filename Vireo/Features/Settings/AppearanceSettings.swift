import SwiftUI

/// Settings ▸ Appearance — how Vireo looks: light/dark override, reading type
/// size, and how much of the mailbox the list shows. All persist via @AppStorage
/// (TextSize pattern — settings flips never route through an AppState @Published).
struct AppearanceSettings: View {
    @AppStorage(AppearanceMode.storageKey) private var appearanceRaw = AppearanceMode.system.rawValue
    @AppStorage(TextSize.storageKey) private var textSizeRaw = TextSize.standard.rawValue
    @AppStorage("pmListLimit") private var listLimit = 2000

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
        }
        .formStyle(.grouped).padding()
    }
}
