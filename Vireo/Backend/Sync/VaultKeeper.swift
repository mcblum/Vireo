import Foundation
import CryptoKit

/// The Vault link pass (BACKUPS.md §2.1): walks each account's maildir and
/// hardlinks any not-yet-vaulted message file into
/// `~/Mail/Vault/<account-maildir>/<folder-path>/cur/<fresh-uniq-name>`. Runs
/// twice per sync (BACKUPS-IMPL.md Stage-0 recon, R1): once pre-mbsync (so
/// this sync's expunges can't outrun it, wired in `SyncEngine.runOnce`
/// alongside `SyncForensics.backUpTags()`) and once post-index (to catch
/// files that arrived in the same tick, wired in `AppState`'s `afterSync`
/// hook, before the — not-yet-built — Fallen reconcile).
///
/// Stage 1 scope only: no Fallen reconcile, no tombstone wiring (Stage 2),
/// no UI (Stage 3). This is purely "make sure a durable copy exists."
///
/// An `actor` (not `@MainActor`) — this is disk I/O + hashing across
/// potentially large maildirs, mirroring `MbsyncRunner`'s shape so it never
/// blocks `SyncEngine`'s main-actor context; callers `await` into it exactly
/// like they already await `MbsyncRunner`/`SyncForensics`.
actor VaultKeeper {
    struct Hooks {
        /// The Settings toggle (stays on AppState — bound `@Published`,
        /// mirroring `SpamPipeline.Hooks.spamFilteringEnabled` exactly).
        var vaultEnabled: @MainActor () -> Bool
    }

    /// Sibling-of-account-maildirs directory name. Must NOT start with a dot
    /// (notmuch skips dotfiles) and is excluded from mbsync via the `!Vault*`
    /// negative pattern in `MbsyncConfig` (defense-in-depth — see that file).
    static let vaultDirName = "Vault"
    /// `UserDefaults` key for the on/off toggle, default ON (BACKUPS.md §2.1).
    static let enabledKey = "vaultEnabled"

    private let store: VaultStore
    private let hooks: Hooks

    init(store: VaultStore, hooks: Hooks) {
        self.store = store
        self.hooks = hooks
    }

    /// One link pass over the given accounts' maildirs. No-ops entirely when
    /// the toggle is off — checked once up front, not per file.
    func vault(accounts: [Account]) async {
        guard await hooks.vaultEnabled() else { return }
        guard let known = try? await store.knownInodes() else {
            DebugLog.warn("vault: could not read sidecar inode set — skipping this pass")
            return
        }
        for account in accounts {
            await vaultAccount(account, knownInodes: known)
        }
    }

    // MARK: - Per-account walk

    private func vaultAccount(_ account: Account, knownInodes: Set<Int64>) async {
        // Defense-in-depth: never treat an account literally named "Vault" as
        // a source (MbsyncConfig flags the same edge case for its exclusion).
        guard account.maildir.caseInsensitiveCompare(Self.vaultDirName) != .orderedSame else { return }
        let root = "\(MbsyncConfig.maildirRoot)/\(account.maildir)"
        var newRows: [VaultStore.Row] = []
        for path in Self.candidateFiles(underAccountRoot: root) {
            SyncLiveness.pulse()   // a first vault of a big mailbox is long, not stuck
            guard let ino = Self.inode(ofFileAt: path), !knownInodes.contains(ino) else { continue }
            guard let (acctDir, folder) = MaildirMessage.folderLocation(path) else { continue }
            guard !Self.isDraftsFolder(folder, account: account) else { continue }
            guard let messageID = MaildirMessage.messageID(fromFile: path) else { continue }
            guard let sha = Self.sha256(ofFileAt: path) else { continue }
            let filename = (path as NSString).lastPathComponent

            if let existing = try? await store.vaultPath(messageID: messageID, contentSHA: sha) {
                // Same content already vaulted under a different inode (a
                // UIDVALIDITY-reset re-download, the 2026-07-10 failure class)
                // — record THIS inode against the EXISTING vault file so the
                // next pass skips it too, without a second hardlink/file.
                newRows.append(.init(inode: ino, vaultPath: existing, messageID: messageID,
                                      contentSHA: sha, origFolder: folder, origFilename: filename,
                                      vaultedAt: Date()))
                continue
            }

            let destDir = "\(MbsyncConfig.maildirRoot)/\(Self.vaultDirName)/\(acctDir)/\(folder)/cur"
            guard let vaultPath = try? MaildirMessage.hardlink(from: path, intoDir: destDir) else {
                DebugLog.warn("vault: hardlink failed for \(path)")
                continue
            }
            newRows.append(.init(inode: ino, vaultPath: vaultPath, messageID: messageID,
                                  contentSHA: sha, origFolder: folder, origFilename: filename,
                                  vaultedAt: Date()))
        }
        guard !newRows.isEmpty else { return }
        do {
            try await store.recordBatch(newRows)
        } catch {
            DebugLog.warn("vault: failed to record \(newRows.count) row(s) for \(account.maildir): \(error.localizedDescription)")
        }
    }

    // MARK: - Filesystem helpers (nonisolated pure/static — no actor state needed)

    /// Every regular file under `cur/` or `new/` (never `tmp/` — messages
    /// mid-delivery) beneath one account's maildir root. One recursive
    /// enumerator per account — the "single dir walk" the design calls for at
    /// 100k-file scale, not a query per file.
    ///
    /// The cur/new/tmp checks run on components BELOW the account root, never
    /// on the root's own prefix: a maildir that happens to live under a path
    /// containing a literal `tmp` component (found the hard way — the 0.0.53
    /// crash rehearsal pins its fixture under `/private/tmp` and every file
    /// silently failed the old whole-path check, i.e. a user with such a
    /// maildir path had an EMPTY vault and no warning) must vault normally,
    /// and a root containing `cur`/`new` must not sweep in non-maildir files.
    private nonisolated static func candidateFiles(underAccountRoot root: String) -> [String] {
        let rootURL = URL(fileURLWithPath: root, isDirectory: true)
        let rootDepth = rootURL.pathComponents.count
        guard let enumerator = FileManager.default.enumerator(
            at: rootURL, includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]) else { return [] }
        var out: [String] = []
        for case let url as URL in enumerator {
            let comps = url.pathComponents.dropFirst(rootDepth)
            guard comps.contains("cur") || comps.contains("new"), !comps.contains("tmp") else { continue }
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
            out.append(url.path)
        }
        return out
    }

    /// Drafts are excluded from vaulting for now (BACKUPS-IMPL.md open
    /// question, delete-paths.md): a draft is user-authored, still-live
    /// content the user can always recreate, and vaulting it would mean
    /// hardlinking every autosave edit as a "new" inode. Revisit in Stage 2 if
    /// that turns out wrong. Honors the same `Account.folderRoles` override
    /// `FolderStore.draftsFolderPaths()` uses; falls back to a bare "Drafts"
    /// last path component when no override is set.
    private nonisolated static func isDraftsFolder(_ folder: String, account: Account) -> Bool {
        if let override = account.folder(for: .drafts), !override.isEmpty {
            return folder.caseInsensitiveCompare(override) == .orderedSame
        }
        let last = folder.split(separator: "/").last.map(String.init) ?? folder
        return last.caseInsensitiveCompare(CommonFolder.drafts.rawValue) == .orderedSame
    }

    private nonisolated static func inode(ofFileAt path: String) -> Int64? {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        return Int64(st.st_ino)
    }

    /// Streaming SHA-256 of a whole message file — the secondary dedup key.
    /// Never holds the file in memory at once (same discipline as
    /// `MaildirMessage.messageID(fromFile:)`'s SHA-1 fallback).
    private nonisolated static func sha256(ofFileAt path: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk: Data?
            do { chunk = try handle.read(upToCount: 64 * 1024) } catch { return nil }
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
