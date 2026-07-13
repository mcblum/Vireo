import Foundation
import SwiftUI

/// The sync subsystem, extracted from AppState (the first cut of the standing
/// decomposition ruling: touch a subsystem → move it out). Owns the sync
/// STATE (status, last-sync date, the shared `SyncActivity` progress object),
/// the auto-sync timer, the serialized sync chain, the transient-network
/// retry, and — new with the 0.0.39 resync forensics — the pre-sync tag
/// backup and the sync-state journal watchdog.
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
        /// The app's single indexer (`notmuch new` + refresh cascade). Called
        /// every few seconds DURING a pull (progressive fill) and once after.
        var indexNewMail: @MainActor () async -> Void
        /// The post-success cascade: contacts top-up, subscription reconcile,
        /// spam/not-spam/restore/trash routing retries.
        var afterSync: @MainActor () async -> Void
    }

    private let runner: MbsyncRunner
    private let hooks: Hooks
    private var chain: Task<Void, Never>?
    private var timer: Timer?

    init(runner: MbsyncRunner, hooks: Hooks) {
        self.runner = runner
        self.hooks = hooks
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
        let prior = chain
        let task = Task { @MainActor in
            if let prior { _ = await prior.value }
            await self.runOnce()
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

    // MARK: - One pass

    private func runOnce() async {
        let (servers, accounts) = hooks.configuration()
        guard !accounts.isEmpty else { return }
        status = .syncing
        activity.progress = nil
        // Resync forensics (the 2026-07-10 tag wipe): snapshot the sync-state
        // journals and back up the notmuch tags BEFORE mbsync runs, so a
        // full re-download is (a) attributable and (b) recoverable.
        let journals = SyncForensics.journalSnapshot(accounts: accounts)
        await SyncForensics.backUpTags()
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
            let report = try await attempt(servers: servers, accounts: accounts)
            indexer.cancel()
            _ = await indexer.value      // ensure no periodic reindex is mid-flight
            await hooks.indexNewMail()   // final pass catches the tail
            let anomalies = SyncForensics.compareJournals(before: journals, accounts: accounts)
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
                DebugLog.log("sync: completed OK")
            }
            activity.progress = nil
            await hooks.afterSync()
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
    private func attempt(servers: [MailServer], accounts: [Account]) async throws -> MbsyncRunner.SyncReport {
        let maxAttempts = 3
        for attemptNumber in 1...maxAttempts {
            do {
                try await hooks.prepareCredentials(servers, accounts)
                return try await runner.syncAll(servers: servers, accounts: accounts, onProgress: { done, total in
                    Task { @MainActor in self.activity.progress = .init(done: done, total: total) }
                })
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
