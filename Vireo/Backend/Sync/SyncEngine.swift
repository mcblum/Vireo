import Foundation
import SwiftUI

/// The sync subsystem, extracted from AppState (the first cut of the standing
/// decomposition ruling: touch a subsystem → move it out). Owns the sync
/// STATE (status, last-sync date, the shared `SyncActivity` progress object),
/// the auto-sync timer, the serialized sync chain, the transient-network
/// retry, the stuck-pass detection (`SyncStallMonitor`), and — new with the
/// 0.0.39 resync forensics — the pre-sync tag backup and the sync-state
/// journal watchdog.
///
/// The engine knows nothing about AppState: everything app-shaped (config,
/// credentials, the post-sync index/reconcile cascade) is injected as `Hooks`,
/// so it can be driven headless in tests exactly like the other stores.
/// Views observe the engine directly (`.environmentObject(state.syncEngine)`)
/// — a status flip re-renders the footer, not every AppState observer.
@MainActor
final class SyncEngine: ObservableObject {
    enum Status: Equatable { case idle, syncing, failed(String) }

    @Published private(set) var status: Status = .idle
    @Published private(set) var lastSyncDate: Date?
    /// A sync-state journal vanished/collapsed — the tag-wipe signature. The
    /// PROMPTED restore flow keys off this (Settings ▸ Diagnostics); ruled:
    /// never auto-restore. Cleared by a restore or by dismissing there.
    @Published var tagWipeSuspectedAt: Date?
    /// The in-flight pass has shown no sign of life for
    /// `SyncStallMonitor.threshold` — mail has stopped arriving and nothing
    /// queued behind it can run. The footer says so instead of keeping its
    /// healthy "Last synced…" look. Cleared the moment the pass moves or ends.
    @Published private(set) var isStalled = false
    /// High-frequency progress, its own object so ~100 ticks per big pull only
    /// re-render the footer views that declare it (see SyncActivity).
    let activity = SyncActivity()

    /// Everything the engine needs from the app, injected so the engine stays
    /// AppState-free. All hooks run on the main actor.
    struct Hooks {
        /// Current servers + accounts, with built-in presets (Gmail) folded in.
        var configuration: @MainActor () -> (servers: [MailServer], accounts: [Account])
        /// Write the per-account credential files mbsync's PassCmd reads.
        var prepareCredentials: @MainActor ([MailServer], [Account]) async throws -> Void
        /// The Vault link pass (BACKUPS.md §2.1), run BEFORE mbsync so this
        /// sync's expunges can't outrun it. A no-op when the vault is off.
        var vaultPass: @MainActor ([Account]) async -> Void
        /// The app's single indexer (`notmuch new` + refresh cascade). Called
        /// every few seconds DURING a pull (progressive fill) and once after.
        var indexNewMail: @MainActor () async -> Void
        /// The post-success cascade. `scopedPass` = this was an IDLE-doorbell
        /// INBOX pass, not a full sync — AppState uses it to skip the
        /// periodic-maintenance pieces (contacts top-up, LSUB subscription
        /// reconcile) that belong on the timer's cadence, while the routing
        /// reconciles (spam/not-spam/restore/trash) run after EVERY pass.
        /// `syncedOK` = the account maildirs whose channel succeeded THIS
        /// pass — the folder-move retry lane's reachability signal (a parked
        /// move only re-queues once its account's server answered a sync).
        var afterSync: @MainActor (_ scopedPass: Bool, _ syncedOK: Set<String>) async -> Void
    }

    private let runner: MbsyncRunner
    private let hooks: Hooks
    private var chain: Task<Void, Never>?
    private var timer: Timer?
    private var stallMonitor = SyncStallMonitor()
    /// Pulses from the I/O the CURRENT pass is waiting on (see
    /// `SyncLiveness`): bound as a task-local around the pass, read by
    /// `checkForStall`. Replaced at the start of every pass (`runOnce`), so
    /// work an earlier pass started and never waited for keeps pulsing a
    /// heartbeat nobody reads any more — it cannot make a later, stuck pass
    /// look alive. Readable so tests can stand in for a server that keeps
    /// answering.
    private(set) var heartbeat = SyncHeartbeat()
    private var beatsSeen = 0
    /// Re-checks for a stall while a pass is in flight; nil between passes.
    private var stallWatch: Task<Void, Never>?
    /// Awake-time clock for stall detection. Production reads the system
    /// uptime (which stops during sleep); tests inject one they advance by hand.
    private let uptime: @MainActor () -> TimeInterval
    /// How the stall watchdog waits between checks. Production sleeps; tests
    /// inject a wait they release by hand, so "the watchdog ticked" never
    /// depends on how loaded the host is (same seam as IdleEngine.coalesceWait).
    private let stallCheckWait: @MainActor (TimeInterval) async -> Void

    init(runner: MbsyncRunner, hooks: Hooks,
         uptime: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         stallCheckWait: @escaping @MainActor (TimeInterval) async -> Void = {
             try? await Task.sleep(for: .seconds($0))
         }) {
        self.runner = runner
        self.hooks = hooks
        self.uptime = uptime
        self.stallCheckWait = stallCheckWait
    }

    // MARK: - Driving

    /// Fire-and-forget sync (UI button / timer). Serialized via `sync()`.
    func refresh() { _ = sync() }

    /// Run a sync, serialized so two `mbsync` runs never overlap (a second call
    /// chains after the first instead of being dropped). Returns the Task so
    /// callers that need the mail reconciled before acting — e.g. a folder move
    /// waiting for the local maildir to relocate — can `await` it.
    @discardableResult
    func sync() -> Task<Void, Never> {
        checkForStall()
        fullPassesPending += 1
        let prior = chain
        let task = Task { @MainActor in
            if let prior { _ = await prior.value }
            await self.runOnce(scope: .all)
            self.fullPassesPending -= 1
        }
        chain = task
        return task
    }

    // MARK: - Scoped syncs (the IDLE doorbell)

    /// Full passes currently running or queued on the chain. A scoped request
    /// arriving while this is non-zero coalesces into that full pass (which
    /// covers every INBOX anyway). `private(set)` so tests can pin the
    /// bookkeeping returning to zero.
    private(set) var fullPassesPending = 0
    /// Account ids with a scoped pass queued or running — a second ring for
    /// the same account is absorbed instead of stacking.
    private(set) var scopedPending: Set<String> = []
    /// A full timer sync due within this window makes a scoped pass pointless:
    /// the full pass covers the INBOX seconds later, so the full sync wins.
    nonisolated static let fullSyncImminentWindow: TimeInterval = 30

    enum ScopedOutcome: Equatable { case run, coalesceIntoFull, alreadyQueued }

    /// The decision for an incoming scoped-sync request — pure, pinned in
    /// tests. The FULL sync always wins: a running/queued full pass absorbs
    /// the request, and so does an imminent timer fire (`nextFullSyncIn` =
    /// seconds until the auto-sync timer's next full pass; nil = no timer,
    /// e.g. before startAutoSync). A same-account scoped pass already on the
    /// chain absorbs a duplicate ring.
    nonisolated static func scopedOutcome(fullPassesPending: Int,
                                          nextFullSyncIn: TimeInterval?,
                                          alreadyQueued: Bool) -> ScopedOutcome {
        if fullPassesPending > 0 { return .coalesceIntoFull }
        if let nextFullSyncIn, nextFullSyncIn <= fullSyncImminentWindow { return .coalesceIntoFull }
        if alreadyQueued { return .alreadyQueued }
        return .run
    }

    /// Scoped sync — ONE account's INBOX (`mbsync <channel>:INBOX`), the IDLE
    /// doorbell's pass. Joins the SAME serialized chain as every full sync
    /// (ARCHITECTURE.md "Rules for new features" #3: one sync at a time, one
    /// trigger family), so a scoped pass can never overlap a full pass or
    /// another scoped one — requests that can't add value coalesce (see
    /// `scopedOutcome`) instead of stacking, the same shape as the workflow
    /// tick's overlap handling.
    @discardableResult
    func syncScoped(account: Account) -> Task<Void, Never> {
        checkForStall()
        let outcome = Self.scopedOutcome(
            fullPassesPending: fullPassesPending,
            nextFullSyncIn: timer?.fireDate.timeIntervalSinceNow,
            alreadyQueued: scopedPending.contains(account.id))
        guard outcome == .run else {
            DebugLog.log("sync: scoped \(account.address) request "
                         + (outcome == .coalesceIntoFull ? "coalesced into the pending/imminent full sync"
                                                         : "absorbed — already queued"))
            return chain ?? Task {}
        }
        scopedPending.insert(account.id)
        let prior = chain
        let task = Task { @MainActor in
            if let prior { _ = await prior.value }
            // Re-check at run time: a full pass queued while we waited on the
            // chain covers this INBOX — the full sync wins, skip the connect.
            if self.fullPassesPending == 0 {
                await self.runOnce(scope: .inbox(account))
            }
            self.scopedPending.remove(account.id)
        }
        chain = task
        return task
    }

    /// The in-flight (or most recent) sync, for callers that only want to wait
    /// for whatever is already running rather than start another.
    var pendingSync: Task<Void, Never>? { chain }

    /// (Re)arm the background timer at the configured interval, replacing any
    /// existing one. The caller (AppState's launch orchestration) owns the
    /// decision of WHETHER to run a live loop — tests and `--smoke` never call this.
    func startTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: SyncInterval.seconds(), repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    /// React to the user changing the sync interval in Settings. No-op unless
    /// the timer is already running (so tests/`--smoke` never spin up a live
    /// loop). Re-arming restarts the cadence from now; it deliberately doesn't
    /// trigger an immediate sync, so nudging the stepper doesn't hammer the server.
    func rescheduleTimer() {
        guard timer != nil else { return }
        startTimer()
    }

    // MARK: - Stall detection

    /// Has the in-flight pass stopped moving? Asked by the pass's own
    /// watchdog (`beginPass`) every `SyncStallMonitor.checkInterval`, and
    /// again by every sync request (timer fire, doorbell, ↻, queue drain)
    /// that lands behind it. The watchdog is what bounds the delay: requests
    /// alone can be up to two hours apart at the longest sync interval.
    /// Logs once per stall, naming the stage, so the next "sync died" report
    /// is one grep instead of a reconstruction.
    /// Internal (with the lifecycle calls below) so tests can drive a pass
    /// without running mbsync.
    func checkForStall() {
        absorbHeartbeat()
        guard !isStalled, let silent = stallMonitor.stalledFor(now: uptime()) else { return }
        isStalled = true
        let stage = stallMonitor.stage?.rawValue ?? "?"
        DebugLog.error("sync: STALLED — no progress for \(Int(silent / 60))m in \(stage); "
                       + "\(fullPassesPending) full pass(es) queued behind it")
    }

    /// A pass has started: note it, and watch it until `endPass`.
    func beginPass() {
        enterStage(.preparing)
        stallWatch?.cancel()
        stallWatch = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let wait = self?.stallCheckWait else { return }
                await wait(SyncStallMonitor.checkInterval)
                guard !Task.isCancelled else { return }
                self?.checkForStall()
            }
        }
    }

    func enterStage(_ stage: SyncStallMonitor.Stage) {
        stallMonitor = stallMonitor.entering(stage, at: uptime())
        beatsSeen = heartbeat.beats   // pulses from the stage just left say nothing about this one
        clearStall(reason: "reached \(stage.rawValue)")
    }

    /// Credit the running stage with any pulses since the last look (see
    /// `SyncLiveness`). This is what keeps one long batch alive — a server
    /// search per message for a thousand messages finishes no step, but the
    /// server answers every one. Read here, at check time, because checks are
    /// the only place a stall is declared: a pulse since the previous check
    /// means the pass is not stuck at this one. A stalled pass that starts
    /// pulsing again is cleared at the watchdog's next check.
    private func absorbHeartbeat() {
        let beats = heartbeat.beats
        guard beats != beatsSeen else { return }
        beatsSeen = beats
        guard let stage = stallMonitor.stage else { return }
        noteProgress(in: stage, reason: "\(stage.rawValue) is working again")
    }

    /// mbsync reported a downloaded message.
    func noteSyncProgress() {
        noteProgress(in: .pulling, reason: "mbsync is downloading again")
    }

    /// The post-sync cascade finished a step (one reconciler, or one
    /// account's batch inside a reconciler). The cascade is a sequence of
    /// independent pieces of work, some of them one IMAP session per account:
    /// its total run time says nothing about whether it is stuck, only the
    /// gap since the last finished piece does. Callers: AppState's
    /// `afterSync` between reconcilers, TriageEngine's per-account routing.
    /// Work INSIDE one piece (a server search per message) is covered by
    /// the heartbeat instead — see `absorbHeartbeat`.
    func noteCascadeProgress() {
        noteProgress(in: .cascade, reason: "the post-sync cascade is working again")
    }

    private func noteProgress(in stage: SyncStallMonitor.Stage, reason: String) {
        let updated = stallMonitor.progressing(in: stage, at: uptime())
        guard updated != stallMonitor else { return }
        stallMonitor = updated
        clearStall(reason: reason)
    }

    func endPass() {
        stallWatch?.cancel()
        stallWatch = nil
        stallMonitor = stallMonitor.finished()
        clearStall(reason: "the pass ended")
    }

    private func clearStall(reason: String) {
        guard isStalled else { return }
        isStalled = false
        DebugLog.log("sync: moving again — \(reason)")
    }

    // MARK: - One pass

    /// What one pass covers: everything (the timer / ↻ / drain sync), or a
    /// single account's INBOX (the IDLE doorbell). One body for both — the
    /// scoped pass is the SAME pipeline (credentials → mbsync → indexNewMail →
    /// forensics → afterSync) with a narrower mbsync invocation, never a
    /// parallel one.
    private enum Scope { case all, inbox(Account) }

    private func runOnce(scope: Scope) async {
        // Everything the pass awaits can report signs of life (SyncLiveness)
        // — to a heartbeat of this pass's own, so nothing left running by an
        // earlier pass can vouch for this one.
        let passHeartbeat = SyncHeartbeat()
        heartbeat = passHeartbeat
        beatsSeen = 0
        await SyncLiveness.$heartbeat.withValue(passHeartbeat) { await self.runPass(scope: scope) }
    }

    private func runPass(scope: Scope) async {
        let (servers, accounts) = hooks.configuration()
        guard !accounts.isEmpty else { return }
        // Scoped: re-resolve the ringing account from CURRENT config — it may
        // have been edited or removed while this pass sat on the chain.
        let pulling: [Account]
        let box: String?
        switch scope {
        case .all:
            pulling = accounts; box = nil
        case .inbox(let stale):
            guard let current = accounts.first(where: { $0.id == stale.id }) else { return }
            pulling = [current]; box = "INBOX"
        }
        status = .syncing
        activity.progress = nil
        beginPass()
        defer { endPass() }
        // Resync forensics (the 2026-07-10 tag wipe): snapshot the sync-state
        // journals and back up the notmuch tags BEFORE mbsync runs, so a
        // full re-download is (a) attributable and (b) recoverable. Scoped
        // passes only snapshot the channel they touch; backUpTags is
        // internally throttled, so doorbell-frequency passes stay cheap.
        // Directory listing + a stat per mailbox journal: off main (#13).
        let journals = await Task.detached(priority: .utility) {
            SyncForensics.journalSnapshot(accounts: pulling)
        }.value
        await SyncForensics.backUpTags()
        // Vault pass BEFORE mbsync: hardlink any not-yet-vaulted message file
        // so this pass's `Expunge Near` can never outrun the copy (BACKUPS.md
        // §2.1). Disjoint state from SyncForensics above — order between the
        // two doesn't matter, only that both land before `attempt(...)` runs
        // mbsync itself.
        await hooks.vaultPass(pulling)
        // Index + surface mail every few seconds *while* mbsync downloads, so a
        // big initial sync fills the list progressively instead of staying
        // blank until the very end (and the final index isn't one long stall).
        let indexer = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(8))
                guard !Task.isCancelled else { break }
                await self.hooks.indexNewMail()
            }
        }
        do {
            enterStage(.pulling)
            let report = try await attempt(servers: servers, accounts: accounts,
                                           pulling: pulling, box: box)
            enterStage(.indexing)
            indexer.cancel()
            _ = await indexer.value      // ensure no periodic reindex is mid-flight
            let signpost = Signposts.begin("post-sync cascade")   // final index → afterSync
            defer { Signposts.end(signpost) }
            await hooks.indexNewMail()   // final pass catches the tail
            // #13: the index pass just bumped the list signals (MailTicker) —
            // let that render pass, the watchdog and any user input take
            // their turn before the (off-main) journal compare and the status
            // publishes, so the post-sync tail is several short main-thread
            // stretches, not one long one ending in "sync: completed OK".
            await Task.yield()
            let anomalies = await Task.detached(priority: .utility) {
                SyncForensics.compareJournals(before: journals, accounts: pulling)
            }.value
            if !anomalies.isEmpty {
                tagWipeSuspectedAt = Date()
                await SyncForensics.postWipeSuspicionBanner(journalCount: anomalies.count)
            }
            lastSyncDate = Date()
            // Per-channel isolation (0.0.39): some accounts synced, some
            // didn't → the healthy ones get the full cascade below, and the
            // status line names exactly what failed instead of "all mail down".
            if let failure = report.failures.first {
                let others = report.failures.count > 1 ? " (+\(report.failures.count - 1) more)" : ""
                status = .failed("\(failure.address): \(failure.message)\(others) — other accounts are up to date")
                DebugLog.warn("sync: partial — \(report.succeeded.count) channel(s) OK, \(report.failures.count) failed")
            } else {
                status = .idle
                DebugLog.log(box == nil ? "sync: completed OK"
                             : "sync: scoped INBOX pass (\(pulling.first?.address ?? "?")) completed OK")
            }
            activity.progress = nil
            await Task.yield()           // same, before afterSync's cascade starts
            enterStage(.cascade)
            await hooks.afterSync(box != nil, Set(report.succeeded))
        } catch {
            indexer.cancel()
            let message = (error as? MbsyncRunner.SyncError).map { e -> String in
                if case let .mbsync(stderr) = e { return MbsyncRunner.translate(stderr: stderr) }
                return error.localizedDescription
            } ?? error.localizedDescription
            status = .failed(message)
            activity.progress = nil
            // Record the full mbsync stderr (not just the one-line footer) so a failed
            // sync is diagnosable from Settings ▸ Logs.
            DebugLog.error("sync: FAILED — \(error.localizedDescription)")
        }
    }

    /// The network often isn't up yet when the very first sync fires at launch
    /// (the timer kicks before Wi-Fi associates), so a connection-level failure is
    /// retried a few times with backoff before it's reported. Real failures (auth,
    /// bad config) carry different errors and surface immediately.
    /// `pulling`/`box` narrow the pass (see `Scope`): credentials refresh only
    /// for the channels being pulled, and a non-nil `box` routes through the
    /// runner's scoped `channel:box` invocation.
    private func attempt(servers: [MailServer], accounts: [Account],
                         pulling: [Account], box: String?) async throws -> MbsyncRunner.SyncReport {
        let maxAttempts = 3
        for attemptNumber in 1...maxAttempts {
            do {
                try await hooks.prepareCredentials(servers, pulling)
                let onProgress: @Sendable (Int, Int) -> Void = { done, total in
                    Task { @MainActor in
                        self.activity.progress = .init(done: done, total: total)
                        self.noteSyncProgress()
                    }
                }
                if let box {
                    return try await runner.syncScoped(servers: servers, accounts: accounts,
                                                       pulling: pulling, box: box,
                                                       onProgress: onProgress)
                }
                return try await runner.syncAll(servers: servers, accounts: accounts,
                                                onProgress: onProgress)
            } catch {
                guard attemptNumber < maxAttempts, Self.isTransientNetworkError(error) else { throw error }
                DebugLog.warn("sync: network not ready (attempt \(attemptNumber)/\(maxAttempts)), retrying — \(error.localizedDescription)")
                try? await Task.sleep(for: .seconds(Double(attemptNumber) * 3))   // 3s, then 6s
            }
        }
        return MbsyncRunner.SyncReport()   // unreachable: the loop returns or throws
    }

    /// True for connection-level errors that a moment's wait usually clears —
    /// distinct from auth/config failures, which should fail fast.
    static func isTransientNetworkError(_ error: Error) -> Bool {
        let m = error.localizedDescription.lowercased()
        return ["no route to host", "network is unreachable", "connection refused",
                "could not resolve host", "name resolution", "temporary failure",
                "operation timed out", "connection reset", "host is down",
                "network is down", "nodename nor servname"].contains { m.contains($0) }
    }
}
