import SwiftUI

/// First-run setup wizard — a full-window overlay (like `LaunchOverlay`) that
/// supersedes the empty state until the user has a syncing account. One centered
/// card walks Welcome → Account → Notifications → Assistant → Default client →
/// Diagnostics → Done; the inbox renders underneath the whole time, so
/// completion is just a fade.
///
/// Navigation lives in the card footer (Back · progress dots · Skip/Continue);
/// panes with a real action (verify account, enable assistant, set default)
/// render that action prominently in their own body — same split as the
/// embedded `AccountForm`, whose "Verify & Continue" is the account step's
/// primary. "Set up later" under the card bails to the regular empty state.
struct OnboardingView: View {
    @EnvironmentObject var state: AppState
    @State private var flow = OnboardingFlow()

    /// Fixed pane height, so the card — and especially the footer's Continue
    /// button — never moves between steps. Shorter steps center their content
    /// in it; taller ones (the account form on a small window) scroll.
    private static let paneHeight: CGFloat = 460

    var body: some View {
        GeometryReader { geo in
            ZStack {
                // The launch splash's gradient, so on a fresh install the splash fades
                // into the wizard on an unchanging canvas — the brand frame stays, the
                // bird gives way to the (deliberately calm) setup card.
                LinearGradient(colors: [Theme.iconGradientTop, Theme.iconGradientBottom],
                               startPoint: .top, endPoint: .bottom)
                    .ignoresSafeArea()
                VStack(spacing: 14) {
                    // On a short window, shrink below the fixed height rather than
                    // pushing the footer/"Set up later" off screen.
                    card(paneHeight: min(Self.paneHeight, max(geo.size.height - 220, 220)))
                    setUpLater
                }
                .padding(32)
                .frame(maxWidth: .infinity, maxHeight: .infinity)   // centered on the gradient
            }
        }
    }

    private func card(paneHeight: CGFloat) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                pane
                    .padding(24)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(minHeight: paneHeight)   // vertically centers short steps
            }
            .frame(height: paneHeight)
            Divider()
            footer
                .padding(.horizontal, Theme.gutter)
                .padding(.vertical, 12)
        }
        .frame(maxWidth: 560)
        .background(
            RoundedRectangle(cornerRadius: Theme.radius)
                .fill(Color(nsColor: .controlBackgroundColor))
                .shadow(color: .black.opacity(0.15), radius: 20, y: 6)
        )
        .overlay(RoundedRectangle(cornerRadius: Theme.radius).strokeBorder(.quaternary))
    }

    /// The current step's content. Steps slide in from the trailing edge (the
    /// compose spring), so the walk reads left-to-right like the dots.
    @ViewBuilder private var pane: some View {
        Group {
            switch flow.step {
            case .welcome:       WelcomePane()
            case .account:       AccountPane(onAdvance: { flow.advance() })
            case .notifications: NotificationsPane()
            case .assistant:     AssistantOptInPane(onAdvance: { flow.advance() })
            case .defaultClient: DefaultMailClientPane()
            case .diagnostics:   DiagnosticsOptInPane(onAdvance: { flow.advance() })
            case .done:          DonePane()
            }
        }
        .id(flow.step)
        .transition(.asymmetric(insertion: .move(edge: .trailing).combined(with: .opacity),
                                removal: .move(edge: .leading).combined(with: .opacity)))
        .animation(.spring(response: 0.34, dampingFraction: 0.86), value: flow.step)
    }

    private var footer: some View {
        HStack {
            if flow.canGoBack {
                Button("Back") { flow.back() }.buttonStyle(.link)
            }
            Spacer()
            stepDots
            Spacer()
            trailingButtons
        }
    }

    /// Nav buttons for the current step. Steps whose primary action lives in the
    /// pane (account form, assistant enable) only get Skip here; pure-info steps
    /// get the prominent Continue.
    @ViewBuilder private var trailingButtons: some View {
        switch flow.step {
        case .welcome:
            Button("Continue") { flow.advance() }.buttonStyle(.borderedProminent)
        case .account:
            if state.accounts.isEmpty {
                Button("Skip") { flow.advance() }.buttonStyle(.bordered)
            } else {
                Button("Continue") { flow.advance() }.buttonStyle(.borderedProminent)
            }
        case .notifications:
            // The pane's toggle live-applies; Continue just confirms — and,
            // with the toggle on, asks macOS for banner permission NOW (the
            // moment of expressed intent, not a surprise at the first arrival).
            Button("Continue") {
                state.confirmNewMailNotificationChoice()
                flow.advance()
            }.buttonStyle(.borderedProminent)
        case .assistant:
            Button("Skip") { flow.advance() }.buttonStyle(.bordered)
        case .defaultClient:
            Button("Continue") { flow.advance() }.buttonStyle(.borderedProminent)
        case .diagnostics:
            // Primary ("Turn On") lives in the pane; footer only offers to skip
            // (leaving crash reporting off — the default).
            Button("Not Now") { flow.advance() }.buttonStyle(.bordered)
        case .done:
            Button("Start Flying") { state.completeOnboarding() }
                .buttonStyle(.borderedProminent)
        }
    }

    /// Decorative progress dots (non-interactive, like the bird mark).
    private var stepDots: some View {
        HStack(spacing: 8) {
            ForEach(OnboardingStep.allCases, id: \.rawValue) { s in
                Circle()
                    .fill(s == flow.step ? Theme.accent : Color.secondary.opacity(0.25))
                    .frame(width: 6, height: 6)
            }
        }
    }

    /// The escape hatch: bail to the normal empty state (its Add Account button
    /// still works) and never auto-show again. Hidden on Done — at that point
    /// finishing IS the exit.
    @ViewBuilder private var setUpLater: some View {
        if flow.step != .done {
            Button("Set up later") { state.completeOnboarding() }
                .buttonStyle(.link)
                .font(.caption)
                .foregroundStyle(.white.opacity(0.85))   // sits on the gradient, not the card
        }
    }
}
