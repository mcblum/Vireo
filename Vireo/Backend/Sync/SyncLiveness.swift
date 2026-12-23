import Foundation

/// Signs of life from the work a sync pass is waiting on.
///
/// The stall watchdog (`SyncStallMonitor`) has to tell a pass that is slow
/// from one that is stuck, and the pass's own steps are too coarse for that:
/// one account's spam reconcile is a server search per message, and a
/// thousand slow answers in a row is a healthy pass that finishes no step for
/// a long time. So the leaves report instead. Every line an IMAP server
/// sends, every notmuch call that returns and every file the vault examines
/// calls `SyncLiveness.pulse()`, and `SyncEngine` counts a pass as alive
/// while pulses keep arriving.
///
/// The heartbeat rides a task-local that `SyncEngine` binds around the whole
/// pass, so a leaf needs no plumbing and new awaited work is covered the day
/// it is written. Outside a pass the task-local is nil and a pulse does
/// nothing — a user's own move, or an IDLE connection, never feeds it.
///
/// Every pass gets a heartbeat of its own. An unstructured `Task { }`
/// started from inside a pass inherits the task-local, so fire-and-forget
/// work a pass kicks off (the subscription reconcile, say) keeps pulsing
/// after that pass has returned — into that pass's heartbeat, which the
/// engine stopped reading when the next pass began. It can never vouch for
/// a later pass.
///
/// One known softness remains, within a single pass: such work also pulses
/// while its own pass is still running, which can delay the warning for
/// that pass by as long as the work keeps getting answers. Never
/// indefinitely — it ends, and each of its own exchanges has a deadline.
enum SyncLiveness {
    @TaskLocal static var heartbeat: SyncHeartbeat?

    /// The current sync pass, if this code is running inside one, just saw
    /// its work move. Safe from any thread; a no-op outside a pass.
    static func pulse() { heartbeat?.beat() }
}

/// A thread-safe pulse counter. The engine only ever asks "did this move
/// since I last looked?", so a count is enough — no clock is read off the
/// main actor, and nothing hops threads per pulse.
final class SyncHeartbeat: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func beat() {
        lock.lock(); defer { lock.unlock() }
        count &+= 1
    }

    var beats: Int {
        lock.lock(); defer { lock.unlock() }
        return count
    }
}
