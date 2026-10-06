import SwiftUI
import AppKit
import UserNotifications

/// Settings ▸ Notifications — the one place to see and manage everything that
/// can ping you: pending snoozes and reminders (cancellable), which Nests
/// notify on new mail, and the system authorization state. Banner style/sound
/// live in macOS System Settings, linked from here.
struct NotificationSettings: View {
    @EnvironmentObject var state: AppState
    @State private var authorization: UNAuthorizationStatus?
    @State private var styleIsBanner: Bool?
    @AppStorage(DockBadge.enabledKey) private var showDockBadge = true

    var body: some View {
        Form {
            Section("Snoozed & reminders") {
                if state.reminders.items.isEmpty {
                    Text("Nothing scheduled. Snooze a conversation or set a reminder from a message's right-click menu (or the reader's clock).")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                } else {
                    ForEach(pending) { reminder in
                        HStack(spacing: 10) {
                            Image(systemName: reminder.kind == .snooze ? "clock" : "bell")
                                .foregroundStyle(Theme.accent)
                                .frame(width: 16)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(reminder.subject.isEmpty
                                     ? ReminderStore.cleanSender(reminder.sender) : reminder.subject)
                                    .lineLimit(1)
                                Text("\(ReminderStore.cleanSender(reminder.sender))  ·  \(reminder.kind == .snooze ? "returns" : "reminds") \(Self.when.string(from: reminder.fireDate))")
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            TextPillButton(title: reminder.kind == .snooze ? "Wake Now" : "Cancel",
                                           tint: .secondary) {
                                state.cancelReminder(reminder)
                            }
                        }
                    }
                }
            }

            Section {
                // One-click starters, each hidden once a pipeline covers its
                // query (pipelineCovers/addPipelinePreset — the same shared
                // pair the onboarding Notifications step uses). New Mail is the
                // first-run seed; its starter here is the one-click way back
                // for anyone who turned it off.
                let presets: [(NotificationPipeline, String, String)] = [
                    (.newMail, "Any New Mail", "envelope.badge"),
                    (.humansOnly, "Notify for People Only", "person.wave.2"),
                    (.newslettersQuietly, "Newsletters, Quietly", "newspaper"),
                    (.strangersQuietly, "Strangers, Quietly", "person.crop.circle.badge.questionmark"),
                ]
                HStack(spacing: 8) {
                    ForEach(presets, id: \.0.name) { preset, title, icon in
                        if !state.pipelineCovers(preset) {
                            Button { state.addPipelinePreset(preset) } label: {
                                Label(title, systemImage: icon)
                            }
                        }
                    }
                }

                ForEach(state.pipelines) { pipeline in
                    PipelineRow(pipeline: pipeline)
                }

                PipelineAddRow()
            } header: {
                HStack(spacing: 5) {
                    Text("Pipelines")
                    Tip("Notification rules built on search — any query can carry a bell. **Time Sensitive** breaks through Focus, **Quiet** files into Notification Center without a banner.", icon: "bell.badge")
                }
            }

            Section {
                if state.savedSearches.isEmpty {
                    Text("Save a search as a Nest and it can notify you when new mail matches.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    ForEach(state.savedSearches) { nest in
                        Toggle(isOn: Binding(
                            get: { nest.notify },
                            set: { state.setSavedSearchNotify(nest.name, $0) }
                        )) {
                            Label(nest.name, systemImage: nest.icon ?? NestStyle.defaultIcon)
                        }
                    }
                }
            } header: {
                HStack(spacing: 5) {
                    Text("Nest notifications")
                    Tip("A banner posts when NEW unread mail starts matching a Nest. Also in each Nest's right-click menu.", icon: "bell")
                }
            }

            Section("Dock") {
                // DockBadge observes the same key — flipping this updates the
                // icon at once.
                Toggle("Show unread count on the Dock icon", isOn: $showDockBadge)
            }

            Section("System") {
                // Row + its (conditional) tip fuse into ONE form row — grouped
                // forms ignore .listRowSeparator, so a sibling-row tip draws a
                // hairline above itself.
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(authorizationLabel)
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        TextPillButton(title: "Open System Settings…", tint: Theme.accent) {
                            AppState.openNotificationSettings()
                        }
                    }
                    // Style is a USER setting apps can't change — surface it while
                    // it's Banners so "my reminder vanished in seconds" has a fix.
                    if styleIsBanner == true {
                        Text("Notifications are set to the style that disappears after a few seconds. In System Settings, set Vireo's alert style to \u{201C}Persistent\u{201D} (called \u{201C}Alerts\u{201D} before macOS 26) and reminders stay on screen until you dismiss them.")
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .formStyle(.grouped).padding()
        .task {
            authorization = await UNUserNotificationCenter.current()
                .notificationSettings().authorizationStatus
            styleIsBanner = await ReminderStore.alertStyleIsBanner()
        }
    }

    private var pending: [MailReminder] {
        state.reminders.items.sorted { $0.fireDate < $1.fireDate }
    }

    private var authorizationLabel: String {
        switch authorization {
        case .authorized, .provisional: return "Notifications are allowed for Vireo."
        case .denied: return "Notifications are OFF for Vireo in System Settings — banners won't show."
        case .notDetermined: return "macOS will ask for permission on your first snooze, reminder, or Nest alert."
        default: return "Checking notification permission…"
        }
    }

    private static let when: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        f.doesRelativeDateFormatting = true   // "today, 6:00 PM"
        return f
    }()
}

// MARK: - Pipelines (notification rules on search semantics)

/// One pipeline: enable toggle, name + query, delivery style, sound, delete.
/// Edits commit immediately through `updatePipeline` (live-apply, no OK —
/// same contract as the icon picker).
private struct PipelineRow: View {
    @EnvironmentObject var state: AppState
    let pipeline: NotificationPipeline

    var body: some View {
        HStack(spacing: 10) {
            Toggle(isOn: Binding(
                get: { pipeline.enabled },
                set: { on in state.updatePipeline(with(\.enabled, on)) })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(pipeline.name).lineLimit(1)
                    Text(pipeline.query)
                        .font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer()
            CapsulePicker(selection: Binding(
                get: { pipeline.priority },
                set: { state.updatePipeline(with(\.priority, $0)) }),
                options: NotificationPipeline.Priority.allCases) {
                Text($0.label)
            }
            Button {
                state.updatePipeline(with(\.sound, !pipeline.sound))
            } label: {
                Image(systemName: pipeline.sound ? "speaker.wave.2" : "speaker.slash")
                    .foregroundStyle(pipeline.sound ? Color.primary : .secondary)
            }
            .buttonStyle(.borderless)
            .disabled(pipeline.priority == .quiet)
            .help(pipeline.sound ? "Sound on" : "Sound off")
            Button {
                state.removePipeline(pipeline.id)
            } label: {
                Image(systemName: "minus.circle.fill").foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help("Delete pipeline")
        }
    }

    private func with<T>(_ keyPath: WritableKeyPath<NotificationPipeline, T>, _ value: T) -> NotificationPipeline {
        var updated = pipeline
        updated[keyPath: keyPath] = value
        return updated
    }
}

/// The add row: name + query in Vireo's friendly search syntax. Labels are
/// hidden — inside a grouped Form, a labeled TextField renders "Name"/"Query"
/// captions and right-justifies the content into cramped boxes.
private struct PipelineAddRow: View {
    @EnvironmentObject var state: AppState
    @State private var name = ""
    @State private var query = ""

    var body: some View {
        HStack(spacing: 8) {
            TextField("", text: $name, prompt: Text("Name"))
                .textFieldStyle(.roundedBorder)
                .labelsHidden()
                .multilineTextAlignment(.leading)
                .frame(width: 150)
            TextField("", text: $query, prompt: Text("is:human is:unread"))
                .textFieldStyle(.roundedBorder)
                .labelsHidden()
                .font(.body.monospaced())
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity)
                .onSubmit(add)
            Button("Add", action: add)
                .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty ||
                          query.trimmingCharacters(in: .whitespaces).isEmpty)
        }
    }

    private func add() {
        let n = name.trimmingCharacters(in: .whitespaces)
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty, !q.isEmpty else { return }
        state.addPipeline(NotificationPipeline(name: n, query: q))
        name = ""; query = ""
    }
}
