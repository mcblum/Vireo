import Foundation

/// Admission control for a shared scarce resource (for Vireo: the notmuch
/// database + its subprocess queue). Interactive work — anything a user is
/// actively waiting on — takes right-of-way; background work PARKS until no
/// interactive call is in flight.
///
/// This exists because ordering fixes don't survive new features: every
/// background addition (retag, screening, reconciles, splice probes) competes
/// with the interactive path unless the resource itself enforces priority.
/// See DESIGN.md → "Interactive lane" for the binding rule.
actor InteractiveGate {
    private var interactiveInFlight = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func beginInteractive() {
        interactiveInFlight += 1
    }

    func endInteractive() {
        interactiveInFlight -= 1
        if interactiveInFlight == 0 {
            let parked = waiters
            waiters = []
            parked.forEach { $0.resume() }
        }
    }

    /// Suspends until no interactive work is in flight. Re-checks after each
    /// wake: a new interactive call may have started while this waiter queued.
    func waitUntilInteractiveIdle() async {
        while interactiveInFlight > 0 {
            await withCheckedContinuation { waiters.append($0) }
        }
    }

    /// Test/diagnostic visibility.
    var inFlightCount: Int { interactiveInFlight }
    var parkedCount: Int { waiters.count }
}
