import SwiftUI

// The onboarding steps' content. Navigation (Back/Skip/Continue/dots) is
// owned by OnboardingView's footer; a pane only renders its own primary action
// when it has one (verify account, enable assistant, set default client).

// MARK: - Welcome

struct WelcomePane: View {
    var body: some View {
        VStack(spacing: 16) {
            // Static mark — the animated draw-on is reserved for waits (STYLEGUIDE).
            VireoBirdMark(color: Theme.accent, animated: false, weight: 0.6)
                .frame(width: 72, height: 64)
            Text("Welcome to Vireo").font(Theme.title)
            Text("A fast, minimalist email client. No calendar, no to-dos — just your mail, incredible search, and a crisp reading view.")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Text("Let's get your first account set up.")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
    }
}

// MARK: - Account

/// The account step. Empty accounts → the embedded `AccountForm` (its
/// "Verify & Continue" is the step's primary; success advances the wizard and
/// the first sync is already running via `saveAccount` → `refreshMail()`).
/// With an account present (Back, or a Help ▸ Setup Wizard re-run) it shows
/// a summary instead — never a blank form that could create a duplicate.
struct AccountPane: View {
    @EnvironmentObject var state: AppState
    let onAdvance: () -> Void
    @State private var addingAnother = false

    var body: some View {
        if state.accounts.isEmpty || addingAnother {
            VStack(alignment: .leading, spacing: 4) {
                Text("Add your account").font(Theme.title)
                Text("Vireo connects directly to your mail server. Nothing goes through anyone else's cloud.")
                    .font(.caption).foregroundStyle(.secondary)
                AccountForm(original: blankAccount, isNew: true, presentation: .embedded,
                            onSaved: { _ in addingAnother = false; onAdvance() })
                    .environmentObject(state)
            }
        } else {
            summary
        }
    }

    private var summary: some View {
        VStack(spacing: 12) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 40))
                .foregroundStyle(.green)
            Text(state.accounts.map(\.address).joined(separator: ", "))
                .font(.system(size: 14, weight: .semibold))
            Text("Account added — your mail is downloading.")
                .font(.caption).foregroundStyle(.secondary)
            Button("Add another account…") { addingAnother = true }
                .buttonStyle(.link).font(.caption)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
    }

    private var blankAccount: Account {
        Account(displayName: "", address: "", username: "",
                server: state.servers.first?.name ?? "",
                maildir: "", keychainService: "Vireo", authMethod: .password)
    }
}

// MARK: - Notifications (the "silent by default" ask)

/// The notifications ask. New-mail notifications are OFF by default (no seed —
/// a first-time account add otherwise bannered years of backfilled mail, field
/// report 2026-08-06), so this step is where the user opts IN. The toggle is a
/// live lens over "does the New Mail rule exist" (defaults OFF on a fresh
/// install, honest on a Help ▸ Setup Wizard re-run), so what it shows is always
/// what's true. Continue with it on asks macOS for banner permission — the
/// moment of expressed intent; left off, nothing is created and nothing is asked.
struct NotificationsPane: View {
    @EnvironmentObject var state: AppState

    private var notifying: Bool { state.pipelineCovers(.newMail) }

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: notifying ? "bell.badge" : "bell.slash")
                .font(.system(size: 40))
                .foregroundStyle(notifying ? Theme.accent : .secondary)
            Text("Get a notification when new mail arrives").font(Theme.title)
            Text("A system banner for each new message that lands in your inbox. Leave it off to check mail on your own time.")
                .font(.caption).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Toggle("Notify me about new mail", isOn: Binding(
                get: { state.pipelineCovers(.newMail) },
                set: { state.setNewMailNotifications($0) }))
                .toggleStyle(.switch)
            // Honest about the mechanics: this is an ordinary notification
            // rule, already saved, and fully theirs to change or remove.
            Text("This is saved as a notification rule — see it, tune it, or delete it anytime in Settings › Notifications. Continuing with it on will ask macOS for permission to show banners.")
                .font(.caption2).foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 20)
    }
}

// MARK: - Assistant opt-in

/// Brief AI opt-in: one endpoint field + advisory connection test. Enabling
/// writes `LLMConfig` with the safe-but-visible Confirm-first mode; Skip (in
/// the wizard footer) leaves the assistant off — the default.
struct AssistantOptInPane: View {
    @EnvironmentObject var state: AppState
    let onAdvance: () -> Void
    @State private var url = ""
    @State private var testStatus: StatusInfo?
    /// Default to on-device when this Mac can do it — zero setup, nothing
    /// leaves the machine. Otherwise the API path is the only choice.
    @State private var backend: AssistantBackend =
        AppleIntelligenceAvailability.probe() == .available ? .appleIntelligence : .api
    @State private var aiAvailability = AppleIntelligenceAvailability.probe()

    private var testing: Bool { testStatus?.kind == .running }
    private var canEnable: Bool {
        backend == .appleIntelligence ? aiAvailability == .available : !url.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Vireo can use a local AI to catch spam").font(Theme.title)
            Text("Optional — and private. The assistant runs on-device with Apple Intelligence, or against a server you run (like Ollama) — never a third party. Nothing is moved without your approval, and every decision is recorded for review.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            // The engine picker, its availability caveats, and the per-engine
            // privacy tip are one cluster — the tip hugs the control it
            // explains (same fused-row pattern as Settings ▸ Assistant).
            VStack(alignment: .leading, spacing: 6) {
                Picker("", selection: $backend) {
                    Text("Apple Intelligence (on-device)").tag(AssistantBackend.appleIntelligence)
                        .selectionDisabled(aiAvailability == .deviceNotEligible
                                           || aiAvailability == .osTooOld)
                    Text("API endpoint (Ollama-compatible)").tag(AssistantBackend.api)
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
                if backend == .appleIntelligence {
                    if aiAvailability != .available {
                        Text(aiAvailability.explanation)
                            .font(.caption)
                            .foregroundStyle(Color.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if aiAvailability == .notEnabled {
                        Button("Enable Apple Intelligence in System Settings…") {
                            NSWorkspace.shared.open(
                                URL(string: "x-apple.systempreferences:com.apple.Siri-Settings.extension")!)
                        }
                        .buttonStyle(.bordered)
                    }
                    Tip("Each message's sender, subject, and the beginning of its text are processed on this Mac by Apple Intelligence. Mail content never leaves your machine.",
                        icon: "lock.shield",
                        link: ("Privacy policy", URL(string: "https://dearvireo.com/privacy.html")!),
                        alwaysExpanded: true)
                } else {
                    LabeledField(label: "Ollama server", text: $url,
                                 placeholder: "https://ollama.example.com")
                    Tip("Each message's sender, subject, and the beginning of its text are sent to this server — and nowhere else. Use a server you trust.",
                        icon: "network",
                        link: ("Privacy policy", URL(string: "https://dearvireo.com/privacy.html")!),
                        alwaysExpanded: true)
                }
            }
            HStack {
                if backend == .api {
                    Button("Test Connection") { test() }
                        .buttonStyle(.bordered)
                        .disabled(url.isEmpty || testing)
                    StatusIndicator(status: testStatus)
                }
                Spacer()
                Button("Enable Assistant") { enable() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canEnable || testing)
            }
            Text("Not now? Skip this — you can turn the assistant on anytime in Settings › Assistant.")
                .font(.caption2).foregroundStyle(.tertiary)
        }
        .onAppear { aiAvailability = .probe() }
        .task {   // live-refresh while the user enables it in System Settings
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                let now = AppleIntelligenceAvailability.probe()
                if now != aiAvailability { aiAvailability = now }
            }
        }
    }

    /// Advisory only: a failure (unreachable, or the default model missing)
    /// reports why but never blocks enabling — the model is fixable in Settings.
    private func test() {
        testStatus = .running("Checking…")
        let client = LLMClient(baseURL: url, model: state.llm.model)
        Task {
            do {
                let count = try await client.test()
                testStatus = .success("Connected — \(count) model\(count == 1 ? "" : "s") installed")
            } catch {
                testStatus = .failure(error.localizedDescription)
            }
        }
    }

    private func enable() {
        var cfg = state.llm
        cfg.enabled = true
        cfg.backend = backend
        if backend == .api { cfg.baseURL = url.trimmingCharacters(in: .whitespaces) }
        cfg.mode = .confirmFirst   // safe (nothing moves unapproved) but visible
        state.llm = cfg            // didSet persists + rebuilds the spam filter
        onAdvance()
    }
}

// MARK: - Default mail client

/// Offer to make Vireo the mailto: handler. macOS shows its own confirmation
/// dialog; declining (or any LaunchServices failure) is a soft note — the
/// footer's Continue never blocks on this step.
struct DefaultMailClientPane: View {
    @State private var isDefault = false
    @State private var status: StatusInfo?

    private var busy: Bool { status?.kind == .running }

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: isDefault ? "checkmark.seal.fill" : "envelope.badge.person.crop")
                .font(.system(size: 40))
                .foregroundStyle(isDefault ? .green : Theme.accent)
            if isDefault {
                Text("Vireo is your default email app").font(Theme.title)
                Text("Email links everywhere will open a new Vireo message.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("Make Vireo your default email app?").font(Theme.title)
                Text("Links like someone@example.com will open a new Vireo message instead of Mail.")
                    .font(.caption).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button("Set as Default") { setDefault() }
                    .buttonStyle(.borderedProminent)
                    .disabled(busy)
                if let status, status.kind == .failure {
                    Text(status.message)
                        .font(.caption).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 20)
        .onAppear { refresh() }
    }

    private func refresh() {
        isDefault = DefaultMailClient.isDefault
    }

    private func setDefault() {
        status = .running("Asking macOS…")
        Task {
            do {
                try await DefaultMailClient.makeDefault()
                status = nil
                isDefault = true
            } catch {
                // User declined the system dialog, or LaunchServices refused.
                status = .failure("Not changed — you can set this later in System Settings › Desktop & Dock.")
            }
        }
    }
}

// MARK: - Diagnostics opt-in (crash reporting)

/// Opt-in crash reporting. Off by default; enabling writes
/// `DiagnosticsConfig.enabled` (its didSet starts the reporter). The copy is
/// deliberately explicit about what leaves the machine (a crash's stack trace +
/// versions) and what never does (any mail content), to match Vireo's "nothing
/// leaves your Mac unless you asked it to" promise. Re-running setup with it
/// already on shows a confirmation instead of the button.
struct DiagnosticsOptInPane: View {
    @EnvironmentObject var state: AppState
    let onAdvance: () -> Void
    /// Reaching this step counts as being asked, so the one-time upgrade prompt
    /// (see RootView.maybeAskDiagnosticsConsent) never double-asks a wizard user.
    @AppStorage("diagnosticsConsentAsked") private var diagnosticsConsentAsked = false

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: state.diagnostics.enabled ? "checkmark.seal.fill" : "ladybug")
                .font(.system(size: 40))
                .foregroundStyle(state.diagnostics.enabled ? .green : Theme.accent)

            if state.diagnostics.enabled {
                Text("Thanks — crash reports are on").font(Theme.title)
                Text("If Vireo ever crashes, we'll get the technical details and fix it. Turn this off anytime in Settings › Diagnostics.")
                    .font(.caption).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Help make Vireo more reliable").font(Theme.title)
                Text("If Vireo ever crashes, it can send the technical details — the stack trace, plus your Vireo and macOS versions — to Vireo's own server so we can find the bug and fix it. No third party is ever involved.")
                    .font(.caption).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                // The reassurance that matters most for a mail app — set apart so it
                // can't be missed.
                Text("Your mail is never included: no addresses, subjects, message bodies, account names, or passwords. A report is just the crash, and it can't identify you.")
                    .font(.caption).foregroundStyle(.primary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(10)
                    .frame(maxWidth: .infinity)
                    .background(RoundedRectangle(cornerRadius: Theme.radius).fill(Theme.accent.opacity(0.08)))
                    .overlay(RoundedRectangle(cornerRadius: Theme.radius).strokeBorder(Theme.accent.opacity(0.20)))

                Button("Turn On Crash Reports") { enable() }
                    .buttonStyle(.borderedProminent)

                Text("Off unless you turn it on. You can change this anytime in Settings › Diagnostics.")
                    .font(.caption2).foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 16)
        .onAppear { diagnosticsConsentAsked = true }
    }

    private func enable() {
        state.diagnostics.enabled = true   // didSet persists + starts the reporter
        onAdvance()
    }
}

// MARK: - Done

/// The hand-off: one line, plus the live first-sync affordance (progress from
/// `SyncActivity`). The footer's "Start using Vireo" fades the wizard out over
/// the inbox that's been rendering underneath.
struct DonePane: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var syncEngine: SyncEngine
    @EnvironmentObject var syncActivity: SyncActivity

    var body: some View {
        VStack(spacing: 16) {
            VireoBirdMark(color: Theme.accent, animated: false, weight: 0.6)
                .frame(width: 56, height: 50)
            Text("You're all set").font(Theme.title)
            if state.accounts.isEmpty {
                Text("You can add an account anytime under Settings › Accounts.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if case .failed(let message) = syncEngine.status {
                // Don't say "ready" over a failed first sync — own it and point at
                // the retry affordances.
                VStack(spacing: 6) {
                    Label("The first sync hit a problem", systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                    Text(message)
                        .font(.caption).foregroundStyle(.secondary)
                        .lineLimit(3).multilineTextAlignment(.center)
                        .frame(maxWidth: 320)
                    Text("You can retry with the ↻ button, and check your account under Settings › Accounts.")
                        .font(.caption).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
            } else if let p = syncActivity.progress, p.total > 0 {
                VStack(spacing: 6) {
                    ProgressView(value: Double(p.done), total: Double(p.total))
                        .frame(maxWidth: 260)
                    Text("Downloading mail — \(p.done) of \(p.total)")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                Text("Your inbox is ready.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
    }
}
