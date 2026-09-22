import Foundation

/// Generates the mbsyncrc from config, runs `mbsync -a` to sync every account's
/// mail into its maildir, then `notmuch new` to index. Two-way for flags
/// (`Sync Pull Push … Flags`): new mail is pulled, and read/unread, flagged, and
/// trashed states propagate back to the server (notmuch syncs those tags to
/// maildir flags). Sending goes out via SMTP separately.
actor MbsyncRunner {
    enum SyncError: LocalizedError {
        case mbsync(String)
        var errorDescription: String? {
            switch self { case .mbsync(let s): return s.isEmpty ? "mbsync failed." : s }
        }
    }

    /// `onProgress(done, total)` reports near-side (local) message additions as
    /// mbsync streams them. Totals aren't known in advance — mbsync discovers
    /// them per mailbox — so `total` grows over the run.
    /// One channel's failure, with the raw stderr and its human translation —
    /// the status line shows `message`; Settings ▸ Logs has the raw.
    struct ChannelFailure {
        let channel: String        // account.maildir
        let address: String        // for the status line
        let message: String        // translated (see translate(stderr:))
        let raw: String
    }

    /// The outcome of one sync pass, per channel (0.0.39 sync-failure
    /// hardening): channels run INDEPENDENTLY, so one broken account no
    /// longer reads as "all mail down" (the 2026-07-12 lesson — a missing
    /// SASL plugin on one Gmail channel blocked everything for 80 minutes).
    struct SyncReport {
        var succeeded: [String] = []
        var failures: [ChannelFailure] = []
        var allFailed: Bool { succeeded.isEmpty && !failures.isEmpty }
    }

    @discardableResult
    func syncAll(servers: [MailServer], accounts: [Account],
                 onProgress: (@Sendable (Int, Int) -> Void)? = nil) async throws -> SyncReport {
        try await run(servers: servers, accounts: accounts, pulling: accounts, box: nil,
                      onProgress: onProgress)
    }

    /// Scoped pass (the IDLE doorbell): sync ONLY `pulling`'s channels, and only
    /// `box` on each — mbsync's `channel:box` syntax (`mbsync gmail:INBOX`).
    /// `accounts` stays the FULL account list: the generated mbsyncrc always
    /// describes every channel, so a scoped pass can never clobber the shared
    /// config file with a subset. Everything else — per-channel isolation,
    /// case-collision learning, the report shape — is the same code path as
    /// the full pass.
    ///
    /// Why channel:box scoping and not time scoping ("only the last 10
    /// minutes"): mbsync already syncs pure state diffs — it never
    /// re-downloads mail it has. The cost of a full pass is WALKING every
    /// channel × folder: one IMAP connection per channel, then a per-box UID
    /// compare across every folder. Narrowing to the one ringing channel's
    /// INBOX eliminates that walk; a date filter couldn't (mbsync has no such
    /// concept, and the walk — not the data — is what "takes quite some time").
    @discardableResult
    func syncScoped(servers: [MailServer], accounts: [Account], pulling: [Account],
                    box: String, onProgress: (@Sendable (Int, Int) -> Void)? = nil) async throws -> SyncReport {
        try await run(servers: servers, accounts: accounts, pulling: pulling, box: box,
                      onProgress: onProgress)
    }

    /// The mbsync command-line target for a channel, optionally narrowed to one
    /// box — mbsync's `channel[:box]` syntax. Pure — golden-pinned in tests.
    static func invocationTarget(channel: String, box: String?) -> String {
        guard let box, !box.isEmpty else { return channel }
        return "\(channel):\(box)"
    }

    private func run(servers: [MailServer], accounts: [Account], pulling: [Account],
                     box: String?,
                     onProgress: (@Sendable (Int, Int) -> Void)? = nil) async throws -> SyncReport {
        guard !pulling.isEmpty else { return SyncReport() }

        // Make sure the bundled OpenSSL (mbsync) has a CA bundle to verify server certs.
        BundledTools.ensureCABundle()
        Self.logEnvironmentFingerprint()

        let rcURL = BundledTools.supportDirectory.appendingPathComponent("mbsyncrc")
        for account in accounts {
            let dir = URL(fileURLWithPath: "\(MbsyncConfig.maildirRoot)/\(account.maildir)")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        // Case-insensitive macOS FS can't hold two server folders differing only in
        // case (e.g. "Spam" and "spam"). Exclusions are PERSISTED and LEARNED from the
        // failure: mbsync names the box it couldn't open, so we exclude it, remember it
        // forever, and retry that channel.
        var exclusions = Self.persistedExclusions()
        try writeConfig(servers: servers, accounts: accounts, exclusions: exclusions, to: rcURL)

        // Packaging self-check (the silent-fallback lesson): an OAuth account
        // with no XOAUTH2 SASL plugin can only fail with the cryptic
        // "Unable to find a callback: 18948" — fail those channels EARLY with
        // a real message, and let the password channels sync on regardless.
        let saslMissing = BundledTools.saslPluginDirectory == nil

        var report = SyncReport()
        for account in pulling {
            if account.auth == .oauth, saslMissing {
                report.failures.append(ChannelFailure(
                    channel: account.maildir, address: account.address,
                    message: "OAuth sign-in is unavailable — the bundled XOAUTH2 plugin is missing from this copy of Vireo (try reinstalling).",
                    raw: "packaging self-check: saslPluginDirectory == nil"))
                DebugLog.error("sync: \(account.address) skipped — XOAUTH2 SASL plugin missing (packaging)")
                continue
            }
            var attempts = 0
            while true {
                do {
                    try await runPull(rcURL: rcURL,
                                      target: Self.invocationTarget(channel: account.maildir, box: box),
                                      onProgress: onProgress)
                    report.succeeded.append(account.maildir)
                    break
                } catch let SyncError.mbsync(stderr) {
                    attempts += 1
                    if attempts <= 3, let (channel, box) = Self.caseCollision(in: stderr) {
                        exclusions[channel, default: []] = Array(Set(exclusions[channel, default: []]).union([box]))
                        Self.savePersistedExclusions(exclusions)
                        try writeConfig(servers: servers, accounts: accounts, exclusions: exclusions, to: rcURL)
                        DebugLog.warn("sync: excluded case-collision box \"\(box)\" on \(channel); retrying")
                        continue
                    }
                    let message = Self.translate(stderr: stderr)
                    report.failures.append(ChannelFailure(channel: account.maildir,
                                                          address: account.address,
                                                          message: message, raw: stderr))
                    let rawFirst = stderr.split(separator: "\n").first.map(String.init) ?? ""
                    DebugLog.error("sync: channel \(account.maildir) FAILED — \(message) [raw: \(rawFirst)]")
                    break
                }
            }
        }
        // LAN-blip resilience (recurring field find, 2026-06→07): the launch
        // burst opens a dozen connections to one host at once and macOS
        // sporadically answers "No route to host" for a LAN server that is UP —
        // IDLE reconnects to the very same host seconds later. One delayed
        // retry for connection-class failures, and only when OTHER channels
        // succeeded: a truly-down network/server still reports honestly, with
        // no added delay.
        let retriable = Self.connectionRetryChannels(failures: report.failures,
                                                     anySucceeded: !report.succeeded.isEmpty)
        if !retriable.isEmpty {
            DebugLog.warn("sync: \(retriable.count) channel(s) failed with connection errors — retrying once in \(Int(Self.connectionRetryDelay))s")
            try? await Task.sleep(for: .seconds(Self.connectionRetryDelay))
            for channel in retriable where !Task.isCancelled {
                guard let account = pulling.first(where: { $0.maildir == channel }) else { continue }
                do {
                    try await runPull(rcURL: rcURL,
                                      target: Self.invocationTarget(channel: channel, box: box),
                                      onProgress: onProgress)
                    report.succeeded.append(channel)
                    report.failures.removeAll { $0.channel == channel }
                    DebugLog.log("sync: channel \(channel) recovered on retry")
                } catch {
                    let raw = (error as? SyncError).flatMap {
                        if case .mbsync(let stderr) = $0 { return stderr.split(separator: "\n").first.map(String.init) } else { return nil }
                    } ?? error.localizedDescription
                    DebugLog.error("sync: channel \(channel) (\(account.address)) retry FAILED [raw: \(raw)]")
                }
            }
        }
        // Nothing synced at all → the caller's existing failure path (incl. the
        // transient-network retry) still applies; single-account setups and the
        // integration tests keep their throw-on-failure contract.
        if report.allFailed, let first = report.failures.first {
            throw SyncError.mbsync(first.raw)
        }
        return report
    }

    /// How long the one connection-failure retry waits — long enough for the
    /// launch burst / Wi-Fi blip to clear, short enough that the status line's
    /// "partial" verdict still arrives promptly when the retry also fails.
    static let connectionRetryDelay: TimeInterval = 10

    /// The stderr phrases that mean "couldn't reach the host at all" — the only
    /// failure class the delayed retry may touch (auth/TLS/UIDVALIDITY failures
    /// are deterministic; retrying them would just double the noise).
    static let connectionFailurePhrases = [
        "no route to host", "network is unreachable", "connection refused",
        "could not resolve host", "name resolution", "timed out",
        "connection reset", "host is down", "network is down",
    ]

    /// Whether a channel failure is connection-class (see above). Pure for tests.
    static func isTransientConnectionFailure(stderr: String) -> Bool {
        let s = stderr.lowercased()
        return connectionFailurePhrases.contains { s.contains($0) }
    }

    /// Which failed channels earn the one delayed retry: connection-class
    /// failures, and ONLY when at least one channel succeeded (all-failed means
    /// the network or server is genuinely down — report it, don't stall).
    /// Pure for tests.
    static func connectionRetryChannels(failures: [ChannelFailure], anySucceeded: Bool) -> [String] {
        guard anySucceeded else { return [] }
        return failures.filter { isTransientConnectionFailure(stderr: $0.raw) }.map(\.channel)
    }

    // MARK: - Failure hardening (0.0.39)

    /// mbsync/SASL stderr → a sentence a user can act on. The raw text stays
    /// in the log; this is what the status line shows.
    static func translate(stderr: String) -> String {
        let s = stderr.lowercased()
        if s.contains("unable to find a callback") {
            // Apple's system XOAUTH2 plugin picked up instead of ours — the
            // packaged-app silent-fallback failure (2026-07-12, 80 minutes).
            return "Sign-in failed inside the mail engine — Vireo's XOAUTH2 plugin wasn't used (try reinstalling Vireo)."
        }
        if s.contains("authenticationfailed") || s.contains("invalid credentials")
            || s.contains("login failed") || s.contains("authentication failed")
            || (s.contains("authenticate") && s.contains("failed")) {
            return "The server rejected the sign-in — check the account's password or re-authorize it in Settings ▸ Accounts."
        }
        if s.contains("uidvalidity") {
            return "The server reset a folder's sync state — Vireo is re-downloading it (tags are backed up; see Settings ▸ Diagnostics if anything looks wrong)."
        }
        if s.contains("certificate") || s.contains("ssl") || s.contains("tls") {
            return "Couldn't make a secure connection to the server (certificate/TLS problem)."
        }
        if connectionFailurePhrases.contains(where: s.contains) {
            return "Couldn't reach the mail server — the network or the server looks down."
        }
        // Fallback: mbsync's own last line, which at least names the operation.
        let lastLine = stderr.split(separator: "\n").map(String.init)
            .last { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        return lastLine ?? "The mail engine reported an error (see Settings ▸ Logs)."
    }

    /// One line per CHANGE of the effective sync environment — which mbsync
    /// binary runs and whether the SASL plugin resolved. This is the first
    /// thing to check when a sync failure makes no sense; logging it every
    /// sync would be noise at a 1-minute interval.
    private static var lastEnvFingerprint: String?
    static func logEnvironmentFingerprint() {
        let mbsync = BundledTools.path(for: "mbsync")
        let bundled = mbsync.contains("/Contents/Helpers/")
        let sasl = BundledTools.saslPluginDirectory
        let fingerprint = "engine=\(mbsync) bundled=\(bundled) sasl=\(sasl ?? "MISSING")"
        guard fingerprint != lastEnvFingerprint else { return }
        lastEnvFingerprint = fingerprint
        DebugLog.log("sync: \(fingerprint)")
    }

    private func writeConfig(servers: [MailServer], accounts: [Account],
                             exclusions: [String: [String]], to rcURL: URL) throws {
        let rc = MbsyncConfig.generate(servers: servers, accounts: accounts, exclusions: exclusions)
        try rc.write(to: rcURL, atomically: true, encoding: .utf8)
    }

    /// `mbsync <target>` for ONE channel (isolation: a broken account fails
    /// alone) — `target` is `channel` or `channel:box` (see `invocationTarget`)
    /// — parsing near-side progress counters as they stream (throttled
    /// to ~1%/total). Throws `SyncError.mbsync(stderr)` on failure.
    private func runPull(rcURL: URL, target: String, onProgress: (@Sendable (Int, Int) -> Void)?) async throws {
        let mbsync = BundledTools.path(for: "mbsync")
        let last = Reported()
        let pull = try await Subprocess.runWithProgress(
            mbsync, ["-c", rcURL.path, target], env: BundledTools.childEnvironment
        ) { line in
            // Resync forensics: UIDVALIDITY complaints and sync-state notices are
            // the breadcrumbs for the tag-wiping full-re-download class of event
            // (2026-07-10) — mbsync only prints them at the moment it happens,
            // so capture them as they stream, success or not.
            if Self.isForensicLine(line) { DebugLog.warn("sync-forensics: mbsync: \(line)") }
            guard let (done, total) = Self.parseNearProgress(line), total > 0 else { return }
            let (lastDone, lastTotal) = last.value
            if total != lastTotal || done == total || done - lastDone >= max(1, total / 100) {
                last.value = (done, total)
                onProgress?(done, total)
            }
        }
        guard pull.status == 0 else {
            throw SyncError.mbsync(String(decoding: pull.stderr, as: UTF8.self))
        }
    }

    // MARK: - Case-collision exclusions (persisted + learned from failures)

    private static let exclusionsKey = "mbsyncCaseExclusions"

    /// Learned exclusions are PROFILE state. Under a test profile
    /// (`supportDirectoryOverride`) they live in a file inside that profile —
    /// never `UserDefaults.standard`, which the test host SHARES with the real
    /// app: a transient mbsync failure inside one test run once "learned"
    /// `fixture: [Archive, Drafts]` into the developer's real defaults, and
    /// every later run (any commit) silently skipped those folders.
    private static var exclusionsFileURL: URL? {
        BundledTools.supportDirectoryOverride?.appendingPathComponent("mbsync-exclusions.json")
    }

    static func persistedExclusions() -> [String: [String]] {
        if let url = exclusionsFileURL {
            guard let data = try? Data(contentsOf: url),
                  let dict = try? JSONDecoder().decode([String: [String]].self, from: data) else { return [:] }
            return dict
        }
        guard let data = AppDefaults.store.data(forKey: exclusionsKey),
              let dict = try? JSONDecoder().decode([String: [String]].self, from: data) else { return [:] }
        return dict
    }
    static func savePersistedExclusions(_ ex: [String: [String]]) {
        guard let data = try? JSONEncoder().encode(ex) else { return }
        if let url = exclusionsFileURL { try? data.write(to: url) }
        else { AppDefaults.store.set(data, forKey: exclusionsKey) }
    }

    /// Parse mbsync's case-collision failure — "channel <ch>: near/far side box <box>
    /// cannot be opened anymore." → the (channel, box) to exclude.
    static func caseCollision(in stderr: String) -> (channel: String, box: String)? {
        let range = NSRange(stderr.startIndex..., in: stderr)
        guard let m = caseCollisionRegex.firstMatch(in: stderr, range: range),
              let cr = Range(m.range(at: 1), in: stderr),
              let br = Range(m.range(at: 2), in: stderr) else { return nil }
        return (String(stderr[cr]), String(stderr[br]))
    }
    private static let caseCollisionRegex =
        try! NSRegularExpression(pattern: #"channel (\S+): (?:near|far) side box (.+?) cannot be opened"#)

    /// mbsync output worth keeping for the resync post-mortem: UIDVALIDITY
    /// changes/recoveries, sync-state (journal) complaints, and maildir
    /// UIDVALIDITY recreation notices.
    static func isForensicLine(_ line: String) -> Bool {
        let l = line.lowercased()
        return l.contains("uidvalidity") || l.contains("journal") || l.contains("sync state")
    }

    /// Extract near-side added messages from a progress line, e.g.
    /// `C: 1/2  B: 3/4  F: +13/13 *0/0 #0/0 -0/0  N: +120/3450 *0/0 #0/0 -0/0`
    /// → (120, 3450). `N` is the local (near) store we're pulling into.
    static func parseNearProgress(_ line: String) -> (Int, Int)? {
        let range = NSRange(line.startIndex..., in: line)
        guard let m = nearProgressRegex.firstMatch(in: line, range: range),
              let dr = Range(m.range(at: 1), in: line), let tr = Range(m.range(at: 2), in: line),
              let done = Int(line[dr]), let total = Int(line[tr]) else { return nil }
        return (done, total)
    }

    private static let nearProgressRegex = try! NSRegularExpression(pattern: #"N: \+(\d+)/(\d+)"#)

    /// Serial holder for the last reported (done, total) — the PTY reader calls
    /// the progress closure from a single queue, so plain mutation is safe.
    private final class Reported: @unchecked Sendable { var value = (-1, -1) }

    /// Server-side folder names for a channel via `mbsync --list` (empty on error).
    private func farFolders(channel: String, rcURL: URL) async -> [String] {
        let mbsync = BundledTools.path(for: "mbsync")
        guard let result = try? await Subprocess.run(
            mbsync, ["--list", "-c", rcURL.path, channel],
            env: BundledTools.childEnvironment), result.status == 0 else { return [] }
        return String(decoding: result.stdout, as: UTF8.self)
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// `notmuch new` — picks up new mail and drops messages whose files are gone
    /// (e.g. after an account's maildir is deleted). Takes the shared write gate:
    /// a triage `notmuch tag` issued mid-index queues behind it instead of dying
    /// on the single-writer lock (a silently lost user action).
    ///
    /// Returns whether the index actually changed, so callers can skip the whole
    /// UI refresh cascade on a quiet pass. Unparseable output counts as changed —
    /// refreshing spuriously is safe, skipping is not.
    @discardableResult
    func reindex() async throws -> Bool {
        BundledTools.ensureNotmuchConfig()   // clean installs have none → nothing indexes
        let notmuch = BundledTools.path(for: "notmuch")
        let result = try await NotmuchWriteGate.shared.withLock {
            try await Subprocess.run(notmuch, ["new"], env: BundledTools.childEnvironment)
        }
        return !Self.isQuietPass(String(data: result.stdout, encoding: .utf8) ?? "")
    }

    /// Did `notmuch new` report that nothing at all happened? Pure, so the exact
    /// wording is pinned by tests instead of by hope (`NotmuchQuietPassTests`).
    ///
    /// This is read-state's whole delivery path, and it was broken by ONE WORD.
    /// Reading a message on a phone sets `\Seen` on the server; mbsync pulls the
    /// flag by RENAMING the maildir file (`…:2,` → `…:2,S`); notmuch then drops
    /// the `unread` tag. The only thing `notmuch new` prints for that is:
    ///
    ///     No new mail. Detected 1 file rename.
    ///
    /// The old check asked for `"renamed"`, which notmuch NEVER emits — its
    /// vocabulary is "rename"/"renames" (format string ` Detected %d file %s.`).
    /// So a flag-only pass looked quiet, the refresh cascade was skipped, and the
    /// list row and unread badges kept showing mail as unread until some
    /// unrelated change happened to bump them. The intent was right all along —
    /// the old comment even said "flag flips are maildir renames".
    ///
    /// Now keyed on "Detected", which covers both singular and plural and cannot
    /// drift with the count, plus the two other things a pass can report.
    nonisolated static func isQuietPass(_ output: String) -> Bool {
        guard output.contains("No new mail") else { return false }
        for report in ["Detected", "Added", "Removed"] where output.contains(report) {
            return false
        }
        return true
    }
}
