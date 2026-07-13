import Foundation
import UserNotifications

/// Instrumentation + protection for the 2026-07-10 class of failure: a Gmail
/// maildir was silently re-downloaded in full (suspected server UIDVALIDITY
/// reset invalidating mbsync's sync state), wiping every notmuch tag —
/// read/unread, flags, inbox, llm-*. The trigger can't be reproduced on
/// demand, so the strategy is (a) make the NEXT occurrence attributable and
/// (b) make it recoverable:
///
/// - **Journal watchdog** — snapshot every mailbox's `.mbsyncstate` before a
///   sync; a journal that VANISHES or resets across one pull is the smoking
///   gun, logged loudly with the folder it happened to.
/// - **Tag backups** — `notmuch dump` (gzipped, rotated) before syncs, at most
///   once per `backupInterval`. A wipe stops being data loss: detection posts
///   a banner and Settings ▸ Diagnostics offers a one-click PROMPTED restore
///   (ruled 2026-07-13: never automatic — a backup is up to 30 min old, and
///   replaying it also reverts every legitimate change made since).
enum SyncForensics {

    // MARK: - Sync-state journal watchdog

    /// Per-mailbox mbsync journal fingerprint: path → byte size.
    /// `.mbsyncstate` lives inside each folder's maildir; its disappearance or
    /// dramatic shrink across one sync marks a discarded sync state.
    static func journalSnapshot(accounts: [Account]) -> [String: Int] {
        var sizes: [String: Int] = [:]
        let fm = FileManager.default
        for account in accounts {
            let root = "\(MbsyncConfig.maildirRoot)/\(account.maildir)"
            guard let boxes = try? fm.contentsOfDirectory(atPath: root) else { continue }
            for box in boxes where !box.hasPrefix(".") {
                let journal = "\(root)/\(box)/.mbsyncstate"
                if let size = (try? fm.attributesOfItem(atPath: journal))?[.size] as? Int {
                    sizes[journal] = size
                }
            }
        }
        return sizes
    }

    /// After a sync, compare against the pre-sync snapshot and shout about
    /// anything that points at a discarded sync state. A journal legitimately
    /// GROWS (new messages) — vanishing or collapsing to near-empty does not
    /// happen in normal operation. Returns the affected journals so the engine
    /// can surface the PROMPTED restore flow (ruled 2026-07-13: never
    /// auto-restore — backups are up to 30 min old, and replaying one would
    /// also revert every legitimate change made since).
    @discardableResult
    static func compareJournals(before: [String: Int], accounts: [Account]) -> [String] {
        let after = journalSnapshot(accounts: accounts)
        var anomalies: [String] = []
        for (journal, oldSize) in before {
            guard let newSize = after[journal] else {
                DebugLog.error("sync-forensics: journal VANISHED across one sync — \(journal) " +
                               "(was \(oldSize) bytes). This is the UIDVALIDITY-reset / state-loss " +
                               "signature that wipes tags via a full re-download.")
                anomalies.append(journal)
                continue
            }
            if oldSize > journalResetFloor && newSize < oldSize / 4 {
                DebugLog.error("sync-forensics: journal COLLAPSED \(oldSize)→\(newSize) bytes — \(journal). " +
                               "A rewritten sync state re-downloads the mailbox and wipes its tags.")
                anomalies.append(journal)
            }
        }
        return anomalies
    }

    /// The prompted recovery: replay the newest tag dump over the live index
    /// (`notmuch restore` reads the gzipped dump directly). Restores every tag
    /// to its backed-up state — which is exactly why it never runs
    /// automatically: changes made SINCE the backup revert too. The caller
    /// reindexes/bumps afterwards.
    static func restoreTags() async throws {
        guard let newest = backups().last else {
            throw NSError(domain: "SyncForensics", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "No tag backup exists yet."])
        }
        let result = try await Subprocess.run(BundledTools.path(for: "notmuch"),
                                              ["restore", "--input=\(newest.path)"],
                                              env: BundledTools.childEnvironment)
        guard result.status == 0 else {
            throw NSError(domain: "SyncForensics", code: Int(result.status),
                          userInfo: [NSLocalizedDescriptionKey:
                              "notmuch restore failed: \(String(decoding: result.stderr, as: UTF8.self))"])
        }
        DebugLog.log("sync-forensics: tags restored from \(newest.lastPathComponent)")
    }

    /// Detection banner (the prompted flow's ask). Same idiom as the nest
    /// notifier's move-failed alert.
    static func postWipeSuspicionBanner(journalCount: Int) async {
        guard await ReminderStore.ensureAuthorized() else { return }
        let content = UNMutableNotificationContent()
        content.title = "Possible mail tag loss detected"
        let noun = journalCount == 1 ? "folder" : "folders"
        content.body = "A sync rewrote \(journalCount) \(noun)'s sync state — read/flag state may have been wiped. " +
                       "Vireo keeps tag backups: restore from Settings ▸ Diagnostics."
        content.interruptionLevel = .active
        content.sound = .default
        let request = UNNotificationRequest(identifier: "tag-wipe-\(UUID().uuidString)",
                                            content: content, trigger: nil)
        try? await UNUserNotificationCenter.current().add(request)
    }

    /// The newest backup's timestamp, for the Diagnostics row.
    static var newestBackupDate: Date? {
        guard let newest = backups().last else { return nil }
        return (try? FileManager.default.attributesOfItem(atPath: newest.path))?[.modificationDate] as? Date
    }

    /// Journals under this size are too small for the shrink heuristic to mean
    /// anything (a near-empty test mailbox rewrites freely).
    private static let journalResetFloor = 4096

    // MARK: - Tag backups (the recovery path)

    static let backupDirectoryName = "tag-backups"
    static let backupsToKeep = 3
    /// At most one backup per interval — every sync would be wasteful at a
    /// 1-minute setting, and one recent-enough snapshot is all recovery needs.
    static let backupInterval: TimeInterval = 30 * 60

    static var backupDirectory: URL {
        BundledTools.supportDirectory.appendingPathComponent(backupDirectoryName, isDirectory: true)
    }

    /// `notmuch dump --gzip` into the rotating backup directory, throttled.
    /// Best-effort by design: a failed backup logs and never blocks the sync.
    static func backUpTags(now: Date = Date()) async {
        let fm = FileManager.default
        try? fm.createDirectory(at: backupDirectory, withIntermediateDirectories: true)
        let existing = backups()
        if let newest = existing.last,
           let modified = (try? fm.attributesOfItem(atPath: newest.path))?[.modificationDate] as? Date,
           now.timeIntervalSince(modified) < backupInterval {
            return   // fresh enough
        }
        let stamp = Int(now.timeIntervalSince1970)
        let target = backupDirectory.appendingPathComponent("tags-\(stamp).gz")
        do {
            _ = try await Subprocess.run(BundledTools.path(for: "notmuch"),
                                         ["dump", "--gzip", "--output=\(target.path)"],
                                         env: BundledTools.childEnvironment)
            for stale in backups().dropLast(backupsToKeep) { try? fm.removeItem(at: stale) }
            DebugLog.log("sync-forensics: tag backup written (\(target.lastPathComponent))")
        } catch {
            DebugLog.warn("sync-forensics: tag backup failed — \(error.localizedDescription)")
        }
    }

    /// Existing backups, oldest first.
    static func backups() -> [URL] {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: backupDirectory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.lastPathComponent.hasPrefix("tags-") }.sorted { $0.path < $1.path }
    }
}
