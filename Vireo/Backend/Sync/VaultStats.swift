import Foundation

/// Stats for Settings ▸ Backups (BACKUPS.md §2.5): vault size on disk, message
/// count, and Purgatory count. Async and cheap enough to run once on the
/// pane's `onAppear` — never on a hot path (sync tick, list render).
///
/// **"Real bytes on disk" deliberately does NOT reuse
/// `TroubleshootingBundle.directorySizeKB`'s `du -sk` shellout**
/// (`.claude/backups-recon/settings-storage-tests.md` §7): `du` reports the
/// FULL size of every hardlinked file, even the ones still fully paid-for by
/// the live maildir sharing the same inode — two separate `du` walks each
/// count a shared inode in full. Only files whose `st_nlink == 1` (the
/// vault's link is the SOLE surviving reference — the live copy was already
/// expunged) cost real marginal disk; this walks the vault tree once and
/// sums exactly those. `st_nlink >= 2` files still count toward
/// "messages protected" (the sidecar row count) but not toward vault bytes.
enum VaultStats {
    struct Snapshot {
        var messageCount = 0
        var vaultBytes: Int64 = 0
        var purgatoryCount = 0
    }

    /// The Purgatory count's query — naming `tag:vireo::purgatory` explicitly
    /// is the ONE opt-in clause `NotmuchClient.excluding` recognizes; every
    /// other query silently strips Purgatory mail by design (BACKUPS.md §2.2),
    /// so this must never be rewritten as a bare tag string elsewhere.
    static let purgatoryQuery = NotmuchQuery.tag(PurgatoryEngine.purgatoryTag)

    /// One full pass: sidecar row count, a stat-walk of the vault directory,
    /// and an explicit Purgatory count — run concurrently since none depend
    /// on each other. Failures degrade to 0 rather than throwing (a stats
    /// panel is not worth surfacing an error alert over).
    static func snapshot(store: VaultStore, notmuch: NotmuchClient) async -> Snapshot {
        async let messages = messageCount(store: store)
        async let bytes = Int64(realBytesOnDisk())
        async let purgatory = purgatoryCount(notmuch: notmuch)
        return await Snapshot(messageCount: messages, vaultBytes: bytes, purgatoryCount: purgatory)
    }

    static func messageCount(store: VaultStore) async -> Int {
        (try? await store.rowCount()) ?? 0
    }

    /// `lane: .background` — this is pane-appear work, not a user gesture on
    /// the interactive path (ARCHITECTURE.md rule #1).
    static func purgatoryCount(notmuch: NotmuchClient) async -> Int {
        (try? await notmuch.count(purgatoryQuery, lane: .background)) ?? 0
    }

    /// Vault root: sibling of account maildirs under the maildir root
    /// (BACKUPS.md §2.1) — `~/Mail/Vault` in production, relocated together
    /// with `MbsyncConfig.maildirRootOverride` in tests, exactly like
    /// `VaultKeeper`'s own walk.
    static var vaultRoot: String {
        "\(MbsyncConfig.maildirRoot)/\(VaultKeeper.vaultDirName)"
    }

    /// Sum of `st_size` for every regular file under `root` whose
    /// `st_nlink == 1`. Takes an explicit `root` (rather than only reading
    /// `vaultRoot`) so tests can point it at a scratch fixture directly
    /// without routing through `MbsyncConfig`'s override machinery.
    static func realBytesOnDisk(root: String? = nil) -> Int {
        let rootPath = root ?? vaultRoot
        let rootURL = URL(fileURLWithPath: rootPath, isDirectory: true)
        guard let enumerator = FileManager.default.enumerator(
            at: rootURL, includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]) else { return 0 }
        var total = 0
        for case let url as URL in enumerator {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
            var st = stat()
            guard stat(url.path, &st) == 0, st.st_nlink == 1 else { continue }
            total += Int(st.st_size)
        }
        return total
    }
}
