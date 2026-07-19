import XCTest
@testable import Vireo

/// Tests for `OnboardingFlow` — the pure step machine behind the first-run
/// wizard. The rules that matter: forward walk terminates at .done, back is
/// blocked at the edges (welcome, done), every middle step is skippable, and
/// the show-once gate only fires for a fresh install.
final class OnboardingFlowTests: XCTestCase {

    func test_advanceWalksAllStepsInOrder() {
        var flow = OnboardingFlow()
        var seen: [OnboardingStep] = [flow.step]
        for _ in 0..<(OnboardingStep.allCases.count - 1) {
            flow.advance()
            seen.append(flow.step)
        }
        XCTAssertEqual(seen, OnboardingStep.allCases)
    }

    func test_advancePastDoneStaysAtDone() {
        var flow = OnboardingFlow()
        for _ in 0..<10 { flow.advance() }
        XCTAssertEqual(flow.step, .done)
    }

    func test_backFromWelcomeIsBlocked() {
        var flow = OnboardingFlow()
        XCTAssertFalse(flow.canGoBack)
        flow.back()
        XCTAssertEqual(flow.step, .welcome)
    }

    func test_backFromDoneIsBlocked() {
        // Done is a commitment point: the account exists and sync is running.
        var flow = OnboardingFlow()
        for _ in 0..<10 { flow.advance() }
        XCTAssertFalse(flow.canGoBack)
        flow.back()
        XCTAssertEqual(flow.step, .done)
    }

    func test_backStepsToPreviousStep() {
        var flow = OnboardingFlow()
        flow.advance(); flow.advance()          // welcome → account → notifications
        XCTAssertEqual(flow.step, .notifications)
        flow.back()
        XCTAssertEqual(flow.step, .account)
    }

    func test_middleStepsAreSkippable_edgesAreNot() {
        var flow = OnboardingFlow()
        XCTAssertFalse(flow.canSkip)            // welcome
        flow.advance(); XCTAssertTrue(flow.canSkip)   // account
        flow.advance(); XCTAssertTrue(flow.canSkip)   // notifications
        flow.advance(); XCTAssertTrue(flow.canSkip)   // assistant
        flow.advance(); XCTAssertTrue(flow.canSkip)   // defaultClient
        flow.advance(); XCTAssertTrue(flow.canSkip)   // diagnostics
        flow.advance(); XCTAssertFalse(flow.canSkip)  // done
    }

    func test_notificationsStepFollowsAccount() {
        // The ask sits right after account setup — the first "how should mail
        // behave" question, before the assistant opt-in.
        var flow = OnboardingFlow()
        flow.advance(); flow.advance()          // welcome → account → notifications
        XCTAssertEqual(flow.step, .notifications)
        flow.advance()
        XCTAssertEqual(flow.step, .assistant)
    }

    func test_shouldShowOnlyForFreshInstall() {
        XCTAssertTrue(OnboardingFlow.shouldShow(accountsEmpty: true, completed: false))
        // Existing user upgrading (accounts present, flag not yet backfilled): never show.
        XCTAssertFalse(OnboardingFlow.shouldShow(accountsEmpty: false, completed: false))
        // Completed once → never auto-show again, even after deleting all accounts.
        XCTAssertFalse(OnboardingFlow.shouldShow(accountsEmpty: true, completed: true))
        XCTAssertFalse(OnboardingFlow.shouldShow(accountsEmpty: false, completed: true))
    }
}
