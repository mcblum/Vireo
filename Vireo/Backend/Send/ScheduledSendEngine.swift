import Foundation

/// Send Later's timing engine (0.0.55). Owns the scheduled drafts, their
/// precise wakes, the sweep safety net, and launch catch-up — the same
/// three-path shape as ReminderEngine, funneled into ONE fire implementation.
/// The DraftStore record (scheduledAt) is the durable truth; this engine is
/// the running mirror. Semantics are Apple Mail's, stated in the UI: local
/// only, sends fire while Vireo is awake, and a fire missed while the app was
/// closed ALWAYS sends at next launch (Matt's ruling 2026-07-30) — the 5s
/// undo hold + toast apply on every fire path, catch-up included.
///
/// What this engine deliberately does NOT do: SMTP, assembly, or account
/// resolution — the fire hook hands the draft back to AppState, whose
/// queueSend/performSend path owns send choreography (one send path, ever).
/// Scheduled drafts NEVER ride `pendingSends` before fire time: the quit-time
/// `flushPendingSends` fires everything it holds, and quitting must not send
/// tomorrow's mail now. Quit simply cancels the wakes; launch re-arms.
@MainActor
final class ScheduledSendEngine: ObservableObject {

    struct Hooks {
        /// Persist the draft's current state (scheduledAt/sendError changes).
        var saveDraft: (ComposeDraft) -> Void
        /// Fire: validate the account still exists, assemble, and queue the
        /// send with the standard 5s hold. Failure parks the draft back here
        /// via `parkFailed` — never reopens a composer unattended.
        var fire: (ComposeDraft) async -> Void
        /// A fire failed — tell the user (banner). Subject, error.
        var notifyFailure: (String, String) -> Void
        /// Is this draft OPEN in a composer right now? A due send never fires
        /// under the user's cursor (Matt's ruling 2026-07-30 — scheduled
        /// drafts open for editing WITHOUT unscheduling): the entry stays
        /// booked and the sweep retries, so it goes out shortly after close.
        var isDraftBusy: (UUID) -> Bool
    }

    var hooks: Hooks?

    /// Scheduled drafts, soonest first. Entries with `sendError` set are
    /// parked (visible with an error badge, never re-fired by the sweep —
    /// Send Now retries deliberately).
    @Published private(set) var drafts: [ComposeDraft] = []

    private var wakes: [UUID: Task<Void, Never>] = [:]
    private var sweepTimer: Timer?
    private var started = false

    // MARK: - Lifecycle

    /// Launch: adopt the persisted scheduled drafts, catch up anything that
    /// came due while the app was closed (always sends — the ruling), then
    /// arm precise wakes + the 60s sweep. Called from startAutoSync AFTER its
    /// XCTest/--smoke guards; never arm timers anywhere else.
    func start(with persisted: [ComposeDraft]) {
        guard !started else { return }
        started = true
        drafts = persisted
        sortDrafts()
        processDue()
        for d in drafts { armWake(d) }
        let timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in
            Task { @MainActor [weak self] in self?.processDue() }
        }
        timer.tolerance = 5
        sweepTimer = timer
    }

    // MARK: - Scheduling

    /// Park a draft for later sending. The composer has already validated and
    /// closed (validation happens at SCHEDULE time, while the user can fix
    /// things — the queueSend doctrine); assembly happens at fire time so the
    /// draft record stays the single truth.
    func schedule(_ draft: ComposeDraft, at date: Date) {
        draft.scheduledAt = date
        draft.sendError = nil
        hooks?.saveDraft(draft)
        drafts.removeAll { $0.id == draft.id }
        drafts.append(draft)
        sortDrafts()
        if started { armWake(draft) }
    }

    /// Cancel back to a plain draft: the schedule clears, the caller decides
    /// where the draft goes (pill or composer). Returns nil if unknown.
    func cancel(_ id: UUID) -> ComposeDraft? {
        guard let draft = remove(id) else { return nil }
        draft.scheduledAt = nil
        draft.sendError = nil
        hooks?.saveDraft(draft)
        return draft
    }

    /// Fire immediately (the row's Send Now — also the retry for a parked
    /// failure).
    func sendNow(_ id: UUID) {
        guard let draft = drafts.first(where: { $0.id == id }) else { return }
        draft.sendError = nil
        Task { await fire(draft) }
    }

    /// The draft left the world entirely (discarded) — drop our mirror.
    func forget(_ id: UUID) {
        _ = remove(id)
    }

    /// A fire failed after the draft left the list (account gone, SMTP error).
    /// Park it back with the error visible; the sweep skips parked entries, so
    /// nothing silently retries at 3am — Send Now is the deliberate retry.
    /// Both the error AND a scheduledAt stamp persist: the record must keep
    /// routing to this engine at relaunch (scheduledAt was claimed to nil at
    /// fire time — re-stamp it, keeping the original when it survived, else
    /// the attempt time), and the persisted error is what stops launch
    /// catch-up from silently auto-retrying (review find).
    func parkFailed(_ draft: ComposeDraft, error: String) {
        draft.sendError = error
        draft.scheduledAt = draft.scheduledAt ?? Date()
        hooks?.saveDraft(draft)
        drafts.removeAll { $0.id == draft.id }
        drafts.append(draft)
        sortDrafts()
        hooks?.notifyFailure(draft.subject.isEmpty ? "(no subject)" : draft.subject, error)
    }

    // MARK: - Firing

    /// Everything due fires. Overdue ALWAYS sends (Apple Mail parity ruling);
    /// parked failures never re-fire from here. `now` injected for tests.
    func processDue(now: Date = Date()) {
        for draft in drafts
        where draft.sendError == nil && (draft.scheduledAt ?? .distantFuture) <= now {
            Task { await fire(draft) }
        }
    }

    /// The single fire implementation, all paths (wake, sweep, catch-up,
    /// Send Now). Membership check = idempotence: the wake and the sweep can
    /// both reach a due draft in the same second; the second call no-ops.
    /// Busy check = mid-edit deferral: the entry STAYS booked (not removed)
    /// and the 60s sweep retries after the composer closes.
    private func fire(_ draft: ComposeDraft) async {
        guard drafts.contains(where: { $0.id == draft.id }) else { return }
        if hooks?.isDraftBusy(draft.id) == true { return }
        _ = remove(draft.id)
        await hooks?.fire(draft)
    }

    // MARK: - Timing plumbing

    private func armWake(_ draft: ComposeDraft) {
        wakes[draft.id]?.cancel()
        guard draft.sendError == nil, let fireDate = draft.scheduledAt else { return }
        wakes[draft.id] = Task { [weak self] in
            let interval = fireDate.timeIntervalSinceNow
            if interval > 0 {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            }
            guard !Task.isCancelled else { return }
            guard let self, let live = self.drafts.first(where: { $0.id == draft.id }) else { return }
            await self.fire(live)
        }
    }

    private func remove(_ id: UUID) -> ComposeDraft? {
        wakes[id]?.cancel()
        wakes[id] = nil
        guard let idx = drafts.firstIndex(where: { $0.id == id }) else { return nil }
        return drafts.remove(at: idx)
    }

    private func sortDrafts() {
        drafts.sort { ($0.scheduledAt ?? .distantFuture) < ($1.scheduledAt ?? .distantFuture) }
    }
}
