import Foundation

/// The onboarding wizard's step sequence. Raw values give a cheap ordered
/// walk (advance/back) and drive the progress dots.
enum OnboardingStep: Int, CaseIterable {
    case welcome, account, notifications, assistant, defaultClient, diagnostics, done
}

/// Pure step machine for the first-run wizard — a value type with no SwiftUI
/// so the navigation rules are unit-testable. `OnboardingView` holds one in
/// `@State` and renders the pane for `step`.
struct OnboardingFlow: Equatable {
    private(set) var step: OnboardingStep = .welcome

    mutating func advance() { step = OnboardingStep(rawValue: step.rawValue + 1) ?? .done }

    mutating func back() {
        guard canGoBack else { return }
        step = OnboardingStep(rawValue: step.rawValue - 1) ?? .welcome
    }

    /// Welcome has nothing to go back to; Done is a commitment point (the
    /// account exists and sync is running — walking back would only confuse).
    var canGoBack: Bool { step != .welcome && step != .done }

    /// Every step between Welcome and Done is optional. Skip == advance
    /// without performing the step's action.
    var canSkip: Bool {
        step == .account || step == .notifications || step == .assistant
            || step == .defaultClient || step == .diagnostics
    }

    /// First-run gate: show the wizard only for a fresh install that has never
    /// completed (or been backfilled past) onboarding AND has no accounts yet.
    static func shouldShow(accountsEmpty: Bool, completed: Bool) -> Bool {
        !completed && accountsEmpty
    }
}
