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
    func syncAll(servers: [MailServer], accounts: [Account],
                 onProgress: (@Sendable (Int, Int) -> Void)? = nil) async throws {
        guard !accounts.isEmpty else { return }

        // Make sure the bundled OpenSSL (mbsync) has a CA bundle to verify server certs.
        BundledTools.ensureCABundle()

        let rcURL = BundledTools.supportDirectory.appendingPathComponent("mbsyncrc")
        for account in accounts {
            let dir = URL(fileURLWithPath: "\(MbsyncConfig.maildirRoot)/\(account.maildir)")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        // Case-insensitive macOS FS can't hold two server folders differing only in
        // case (e.g. "Spam" and "spam"). Exclusions are PERSISTED and LEARNED from the
        // failure: mbsync names the box it couldn't open, so we exclude it, remember it
        // forever, and retry. This replaces a fragile per-sync `mbsync --list` probe
        // that dropped the exclusion whenever the LIST flaked and let the pull fail
        // (and cost a network round-trip per account every sync).
        var exclusions = Self.persistedExclusions()
        try writeConfig(servers: servers, accounts: accounts, exclusions: exclusions, to: rcURL)

        var attempts = 0
        while true {
            do {
                try await runPull(rcURL: rcURL, onProgress: onProgress)
                return   // indexing (`notmuch new`) is driven by the caller
            } catch let SyncError.mbsync(stderr) {
                attempts += 1
                guard attempts <= 3, let (channel, box) = Self.caseCollision(in: stderr) else {
                    throw SyncError.mbsync(stderr)
                }
                exclusions[channel, default: []] = Array(Set(exclusions[channel, default: []]).union([box]))
                Self.savePersistedExclusions(exclusions)
                try writeConfig(servers: servers, accounts: accounts, exclusions: exclusions, to: rcURL)
                DebugLog.warn("sync: excluded case-collision box \"\(box)\" on \(channel); retrying")
            }
        }
    }

    private func writeConfig(servers: [MailServer], accounts: [Account],
                             exclusions: [String: [String]], to rcURL: URL) throws {
        let rc = MbsyncConfig.generate(servers: servers, accounts: accounts, exclusions: exclusions)
        try rc.write(to: rcURL, atomically: true, encoding: .utf8)
    }

    /// `mbsync -a` for every channel, parsing near-side progress counters as they
    /// stream (throttled to ~1%/total). Throws `SyncError.mbsync(stderr)` on failure.
    private func runPull(rcURL: URL, onProgress: (@Sendable (Int, Int) -> Void)?) async throws {
        let mbsync = BundledTools.path(for: "mbsync")
        let last = Reported()
        let pull = try await Subprocess.runWithProgress(
            mbsync, ["-c", rcURL.path, "-a"], env: BundledTools.childEnvironment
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
        guard let data = UserDefaults.standard.data(forKey: exclusionsKey),
              let dict = try? JSONDecoder().decode([String: [String]].self, from: data) else { return [:] }
        return dict
    }
    static func savePersistedExclusions(_ ex: [String: [String]]) {
        guard let data = try? JSONEncoder().encode(ex) else { return }
        if let url = exclusionsFileURL { try? data.write(to: url) }
        else { UserDefaults.standard.set(data, forKey: exclusionsKey) }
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
    /// UI refresh cascade on a quiet pass. `notmuch new` prints a bare
    /// "No new mail." when the maildir is untouched; any added/removed/renamed
    /// report (flag flips are maildir renames) still counts as changed. Unparseable
    /// output counts as changed — refreshing spuriously is safe, skipping is not.
    @discardableResult
    func reindex() async throws -> Bool {
        BundledTools.ensureNotmuchConfig()   // clean installs have none → nothing indexes
        let notmuch = BundledTools.path(for: "notmuch")
        let result = try await NotmuchWriteGate.shared.withLock {
            try await Subprocess.run(notmuch, ["new"], env: BundledTools.childEnvironment)
        }
        let out = String(data: result.stdout, encoding: .utf8) ?? ""
        let quiet = out.contains("No new mail")
            && !out.contains("Added") && !out.contains("removed") && !out.contains("renamed")
        return !quiet
    }
}
