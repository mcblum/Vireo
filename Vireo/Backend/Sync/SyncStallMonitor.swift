import Foundation

/// Notices a sync pass that has stopped moving.
///
/// Sync passes run one at a time on a serial chain, so a pass that never
/// returns holds every later one behind it — and nothing used to notice.
/// Field case 2026-12-22: a post-sync IMAP read hung, 26 hours of timer syncs
/// and new-mail doorbells queued behind it, and the footer kept its healthy
/// look throughout. That hang now has a deadline (`IMAPClient.ioTimeout`);
/// this is the net under whatever hangs next. It only detects: the engine
/// publishes the result and logs the stage, it does not abandon the pass (an
/// abandoned mbsync would race the next one on the sync channels).
///
/// A pure value type so the rules are pinned without running a pass. Times
/// are AWAKE seconds (`ProcessInfo.systemUptime`), never wall-clock: a Mac
/// that sleeps eight hours with a pass in flight has not stalled.
struct SyncStallMonitor: Equatable {
    /// What a pass is doing, coarse enough to name in a log line.
    enum Stage: String, Equatable {
        case preparing = "pre-sync preparation"
        case pulling = "mbsync"
        case indexing = "final index"
        case cascade = "post-sync cascade"
    }

    /// How long a pass may show no sign of life before it counts as stuck.
    /// Long on purpose: a first index of a big mailbox, or a reconcile
    /// working through hundreds of stranded messages, is slow but alive, and
    /// a warning that tells someone to restart mid-work is worse than a late
    /// one. The case this exists for lasted 26 hours.
    static let threshold: TimeInterval = 20 * 60

    /// How often the engine's watchdog re-checks while a pass is in flight.
    /// The warning therefore appears at most this long after the threshold is
    /// crossed, whatever the sync interval is set to.
    static let checkInterval: TimeInterval = 5 * 60

    /// The in-flight pass's stage, and when it last showed life. Both nil
    /// between passes.
    private(set) var stage: Stage?
    private(set) var lastActivityAt: TimeInterval?

    /// The pass moved to a new stage.
    func entering(_ stage: Stage, at now: TimeInterval) -> SyncStallMonitor {
        var next = self
        next.stage = stage
        next.lastActivityAt = now
        return next
    }

    /// `stage` reported progress: mbsync downloaded a message, the post-sync
    /// cascade finished a reconcile step or one account's batch, or the I/O
    /// the stage is waiting on pulsed (`SyncLiveness` — a server reply, a
    /// finished notmuch call). A long stage is not a stuck one while these
    /// keep coming — the threshold measures the gap since the last one, not
    /// the stage's total run time.
    ///
    /// Counts only while `stage` is the running stage: mbsync's ticks hop to
    /// the main actor asynchronously, and a late one must not revive a pass
    /// that has already moved on or ended.
    func progressing(in stage: Stage, at now: TimeInterval) -> SyncStallMonitor {
        guard self.stage == stage else { return self }
        var next = self
        next.lastActivityAt = now
        return next
    }

    /// The pass ended (success or failure).
    func finished() -> SyncStallMonitor { SyncStallMonitor() }

    /// How long the in-flight pass has been silent, when that is long enough
    /// to call it stuck; nil when no pass is in flight or it is still inside
    /// the threshold.
    func stalledFor(now: TimeInterval) -> TimeInterval? {
        guard let lastActivityAt else { return nil }
        let silent = now - lastActivityAt
        return silent >= Self.threshold ? silent : nil
    }
}
