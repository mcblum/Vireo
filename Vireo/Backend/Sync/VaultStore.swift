import Foundation
import SQLite3

/// The Vault's sidecar index (BACKUPS.md §2.1): inode → vault-file map (primary
/// dedup key — a flag rename keeps the inode, so no re-link is needed) and a
/// (message-id, content-sha) map (secondary dedup key — a UIDVALIDITY reset
/// re-downloads the same mail as new inodes; this stops it from doubling
/// storage). Raw SQLite3 in WAL mode, modeled directly on
/// `Backend/Contacts/ContactsStore.swift` — same "actor + batched-transaction"
/// shape, chosen over JSON because this table is queried by key on every sync
/// tick at up to ~100k rows (BACKUPS-IMPL.md Stage-0 recon, R4).
///
/// `tombstones` (BACKUPS.md §2.3) is read/written by Stage 2: intentional
/// permanent deletes (Empty Folder, Delete Folder, Delete Account) write a
/// row via the `MailEvent.purged` sink; the Fallen reconcile reads it to
/// tell "the user deleted this" from "the server lost this," then drops the
/// row once honored. `purgatory_state` (legacy on-disk name) is the reconcile's own lastmod
/// watermark (see `FallenEngine`). Lives in Application Support
/// (`BundledTools.supportDirectory`), NEVER inside `~/Mail` — BACKUPS.md §2.1
/// is explicit that the sidecar is not part of the maildir tree.
actor VaultStore {
    struct Row {
        let inode: Int64
        let vaultPath: String
        let messageID: String
        let contentSHA: String
        let origFolder: String
        let origFilename: String
        let vaultedAt: Date
    }

    private var db: OpaquePointer?

    private let schema = """
    PRAGMA journal_mode = WAL;
    PRAGMA synchronous  = NORMAL;

    CREATE TABLE IF NOT EXISTS vaulted (
      inode        INTEGER PRIMARY KEY,   -- primary dedup key (survives flag rename)
      vault_path   TEXT NOT NULL,
      message_id   TEXT NOT NULL,
      content_sha  TEXT NOT NULL,
      orig_folder  TEXT NOT NULL,
      orig_filename TEXT NOT NULL,
      vaulted_at   REAL NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_vaulted_msgsha ON vaulted(message_id, content_sha);
    -- The retention sweep's candidate query (BACKUPS.md §2.5) selects by age;
    -- `ensureOpen` re-executes this whole schema string on every open, so this
    -- CREATE INDEX IF NOT EXISTS retrofits existing stores for free.
    CREATE INDEX IF NOT EXISTS idx_vaulted_at ON vaulted(vaulted_at);

    CREATE TABLE IF NOT EXISTS tombstones (
      message_id TEXT PRIMARY KEY,
      reason     TEXT NOT NULL,
      created_at REAL NOT NULL
    );

    -- Fallen reconcile's lastmod watermark (BACKUPS-IMPL.md Stage 2 log —
    -- the candidate sweep): a single row, everything at or before `lastmod` in
    -- database incarnation `db_uuid` has already been considered. Mirrors
    -- WorkflowStateStore's per-workflow Mark, but there's only ever one
    -- Fallen pass, so one row (not a table keyed by id) suffices.
    -- The TABLE keeps its 0.0.52 on-disk name through the Fallen rename —
    -- renaming it would reset every existing store's watermark for nothing.
    CREATE TABLE IF NOT EXISTS purgatory_state (
      id      INTEGER PRIMARY KEY CHECK (id = 0),
      db_uuid TEXT NOT NULL,
      lastmod INTEGER NOT NULL
    );

    -- Bulk restore's durable work queue (BACKUPS.md §2.4's "safe to quit
    -- mid-way"): one row per message-id still OWED a restore. Rows are deleted
    -- as each chunk lands, so the table always *is* the remaining work — an
    -- interrupted 100k-message DR restore resumes by reading it at launch,
    -- with no separate cursor to keep honest.
    --
    -- `to_original` carries the restore MODE (0 = Inbox, 1 = the sidecar's
    -- orig_folder) and `dest_maildir` a user-chosen fallback account for
    -- orphaned mail — both IN the row, because a restore that survives
    -- quit/relaunch must survive with its semantics, not just its ids.
    -- `failed` parks unrestorable ids by REASON (RestoreFailureReason:
    -- 1 = vault copy missing, 2 = owning account no longer configured) so a
    -- doomed message can't spin the runner forever — and so the orphaned kind
    -- can outlive the run and be re-queued once the user picks a destination.
    CREATE TABLE IF NOT EXISTS restore_queue (
      message_id   TEXT PRIMARY KEY,
      failed       INTEGER NOT NULL DEFAULT 0,
      to_original  INTEGER NOT NULL DEFAULT 0,
      dest_maildir TEXT,
      enqueued_at  REAL NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_restore_queue_failed ON restore_queue(failed);

    -- "Which messages were sitting in a Trash/Spam folder at the last pre-sync
    -- tick" (BACKUPS.md §2.2, condemned-mail rule). Mail the user already threw
    -- away and left for the server's own retention sweep to collect is EXPECTED
    -- loss, not a mass-loss event — but by the time the Fallen reconcile runs,
    -- the only file left is the vault copy, so the folder has to be captured
    -- BEFORE mbsync expunges it. Neither existing signal can substitute: the
    -- vault path records where a message was FIRST vaulted (an inbox message
    -- trashed later keeps its INBOX path), and the `deleted` tag is only
    -- written by Vireo's own trash action, so mail filed by the server, the
    -- screener, or another client carries none.
    --
    -- Rewritten wholesale each pre-sync pass (it is a snapshot, not a log), so
    -- a message rescued OUT of Trash stops being condemned on the next tick.
    CREATE TABLE IF NOT EXISTS condemned (
      message_id TEXT PRIMARY KEY
    );
    """

    /// Test seam mirroring `BundledTools.supportDirectoryOverride` /
    /// `MbsyncConfig.maildirRootOverride` — settable per-test; nil in production.
    nonisolated(unsafe) static var databaseURLOverride: URL?

    static var databaseURL: URL {
        databaseURLOverride ?? BundledTools.supportDirectory.appendingPathComponent("vault.sqlite")
    }

    /// Opens lazily on first use (idempotent) so nothing needs to remember to
    /// call `open()` at launch — every public method starts with this.
    private func ensureOpen() throws {
        guard db == nil else { return }
        guard sqlite3_open(Self.databaseURL.path, &db) == SQLITE_OK else { throw err() }
        try exec(schema)
        try migrateRestoreQueueIfNeeded()
    }

    /// `restore_queue` grew `to_original`/`dest_maildir` during 0.0.53's own
    /// development — no RELEASED build ever wrote the narrow shape, but a dev
    /// build from mid-cycle may have, and `CREATE TABLE IF NOT EXISTS` keeps
    /// whatever exists. Without this, every INSERT would then fail and the
    /// silent `try?` at the call sites would make restore do NOTHING quietly.
    private func migrateRestoreQueueIfNeeded() throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(restore_queue)", -1, &stmt, nil) == SQLITE_OK else { throw err() }
        var columns: Set<String> = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let c = sqlite3_column_text(stmt, 1) { columns.insert(String(cString: c)) }
        }
        sqlite3_finalize(stmt)
        if !columns.contains("to_original") {
            try exec("ALTER TABLE restore_queue ADD COLUMN to_original INTEGER NOT NULL DEFAULT 0")
        }
        if !columns.contains("dest_maildir") {
            try exec("ALTER TABLE restore_queue ADD COLUMN dest_maildir TEXT")
        }
    }

    /// Every inode already vaulted, loaded once per VaultKeeper pass so a
    /// 100k-file maildir walk costs one query + in-memory `Set` lookups, not a
    /// DB round trip per file.
    func knownInodes() throws -> Set<Int64> {
        try ensureOpen()
        var out: Set<Int64> = []
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT inode FROM vaulted", -1, &stmt, nil) == SQLITE_OK else { throw err() }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.insert(sqlite3_column_int64(stmt, 0))
        }
        return out
    }

    /// The vault path already on file for this (message-id, content-sha) pair,
    /// if any — the UIDVALIDITY-reset dedup check. A hit means a DIFFERENT
    /// inode has already vaulted byte-identical content; the caller should
    /// record the new inode against this SAME path rather than hardlink again.
    func vaultPath(messageID: String, contentSHA: String) throws -> String? {
        try ensureOpen()
        var stmt: OpaquePointer?
        let sql = "SELECT vault_path FROM vaulted WHERE message_id = ? AND content_sha = ? LIMIT 1"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw err() }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, messageID, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, contentSHA, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }

    /// Insert a batch of newly-vaulted (or newly-deduped) inodes in ONE
    /// transaction — one-at-a-time inserts are ~100x slower at this row count
    /// (same rationale as `ContactsStore.upsert`). `inode` is the primary key,
    /// so a second pass re-seeing the same inode (shouldn't happen — callers
    /// filter against `knownInodes()` first) is ignored rather than crashing.
    func recordBatch(_ rows: [Row]) throws {
        guard !rows.isEmpty else { return }
        try ensureOpen()
        try exec("BEGIN")
        defer { try? exec("COMMIT") }
        let sql = """
        INSERT OR IGNORE INTO vaulted
          (inode, vault_path, message_id, content_sha, orig_folder, orig_filename, vaulted_at)
        VALUES (?, ?, ?, ?, ?, ?, ?)
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw err() }
        defer { sqlite3_finalize(stmt) }
        for row in rows {
            sqlite3_bind_int64(stmt, 1, row.inode)
            sqlite3_bind_text(stmt, 2, row.vaultPath, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 3, row.messageID, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 4, row.contentSHA, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 5, row.origFolder, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 6, row.origFilename, -1, SQLITE_TRANSIENT)
            sqlite3_bind_double(stmt, 7, row.vaultedAt.timeIntervalSince1970)
            sqlite3_step(stmt)
            sqlite3_reset(stmt)
        }
    }

    /// Total vaulted-row count — test/diagnostic convenience (Settings ▸
    /// Backups stats are Stage 3's concern; this is just a count query).
    func rowCount() throws -> Int {
        try ensureOpen()
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM vaulted", -1, &stmt, nil) == SQLITE_OK else { throw err() }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    /// Test-only: drop the open handle so a fresh `databaseURLOverride` takes
    /// effect on the next call (SQLite handles don't follow the URL override).
    func closeForTesting() {
        if let db { sqlite3_close(db) }
        db = nil
    }

    // MARK: - Tombstones (BACKUPS.md §2.3 — Stage 2)

    /// Record intentional-delete rows (upsert: a re-tombstone of the same id
    /// just refreshes reason/timestamp, never errors).
    func writeTombstones(_ messageIDs: [String], reason: String) throws {
        guard !messageIDs.isEmpty else { return }
        try ensureOpen()
        try exec("BEGIN")
        defer { try? exec("COMMIT") }
        let sql = "INSERT OR REPLACE INTO tombstones (message_id, reason, created_at) VALUES (?, ?, ?)"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw err() }
        defer { sqlite3_finalize(stmt) }
        let now = Date().timeIntervalSince1970
        for id in messageIDs {
            sqlite3_bind_text(stmt, 1, id, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, reason, -1, SQLITE_TRANSIENT)
            sqlite3_bind_double(stmt, 3, now)
            sqlite3_step(stmt)
            sqlite3_reset(stmt)
        }
    }

    /// Which of `ids` carry an open tombstone — chunked to stay well under
    /// SQLite's default ~999 bound-parameter limit for a big candidate batch.
    func tombstonedIDs(among ids: [String]) throws -> Set<String> {
        guard !ids.isEmpty else { return [] }
        try ensureOpen()
        var out: Set<String> = []
        for start in stride(from: 0, to: ids.count, by: 200) {
            let chunk = Array(ids[start..<min(start + 200, ids.count)])
            let placeholders = chunk.map { _ in "?" }.joined(separator: ",")
            var stmt: OpaquePointer?
            let sql = "SELECT message_id FROM tombstones WHERE message_id IN (\(placeholders))"
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw err() }
            defer { sqlite3_finalize(stmt) }
            for (i, id) in chunk.enumerated() {
                sqlite3_bind_text(stmt, Int32(i + 1), id, -1, SQLITE_TRANSIENT)
            }
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let c = sqlite3_column_text(stmt, 0) { out.insert(String(cString: c)) }
            }
        }
        return out
    }

    /// Drop tombstones once honored (the vault copy is gone too) or once the
    /// id's account is purged wholesale — a lingering tombstone for an id that
    /// can never resurface is just table bloat.
    func dropTombstones(_ ids: [String]) throws {
        guard !ids.isEmpty else { return }
        try ensureOpen()
        try exec("BEGIN")
        defer { try? exec("COMMIT") }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "DELETE FROM tombstones WHERE message_id = ?", -1, &stmt, nil) == SQLITE_OK else { throw err() }
        defer { sqlite3_finalize(stmt) }
        for id in ids {
            sqlite3_bind_text(stmt, 1, id, -1, SQLITE_TRANSIENT)
            sqlite3_step(stmt)
            sqlite3_reset(stmt)
        }
    }

    // MARK: - Condemned snapshot (BACKUPS.md §2.2 — Trash/Spam residents)

    /// Replace the snapshot with the ids currently sitting in a Trash/Spam
    /// folder. Wholesale, in one transaction: a partial snapshot would read as
    /// "these were rescued", and wrongly re-arm the Fallen banner for mail the
    /// user threw away weeks ago.
    func setCondemned(_ messageIDs: [String]) throws {
        try ensureOpen()
        try exec("BEGIN")
        defer { try? exec("COMMIT") }
        try exec("DELETE FROM condemned")
        guard !messageIDs.isEmpty else { return }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT OR IGNORE INTO condemned (message_id) VALUES (?)",
                                 -1, &stmt, nil) == SQLITE_OK else { throw err() }
        defer { sqlite3_finalize(stmt) }
        for id in messageIDs {
            sqlite3_bind_text(stmt, 1, id, -1, SQLITE_TRANSIENT)
            sqlite3_step(stmt)
            sqlite3_reset(stmt)
        }
    }

    /// Which of `ids` were condemned at the last pre-sync tick. Chunked like
    /// `tombstonedIDs`, for the same bound-parameter reason.
    func condemnedIDs(among ids: [String]) throws -> Set<String> {
        guard !ids.isEmpty else { return [] }
        try ensureOpen()
        var out: Set<String> = []
        for start in stride(from: 0, to: ids.count, by: 200) {
            let chunk = Array(ids[start..<min(start + 200, ids.count)])
            let placeholders = chunk.map { _ in "?" }.joined(separator: ",")
            var stmt: OpaquePointer?
            let sql = "SELECT message_id FROM condemned WHERE message_id IN (\(placeholders))"
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw err() }
            defer { sqlite3_finalize(stmt) }
            for (i, id) in chunk.enumerated() {
                sqlite3_bind_text(stmt, Int32(i + 1), id, -1, SQLITE_TRANSIENT)
            }
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let c = sqlite3_column_text(stmt, 0) { out.insert(String(cString: c)) }
            }
        }
        return out
    }

    /// Test/diagnostic convenience: rows in the condemned snapshot.
    func condemnedCount() throws -> Int {
        try ensureOpen()
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM condemned", -1, &stmt, nil) == SQLITE_OK else { throw err() }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    /// Test/diagnostic convenience: total open tombstone count.
    func tombstoneCount() throws -> Int {
        try ensureOpen()
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM tombstones", -1, &stmt, nil) == SQLITE_OK else { throw err() }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    // MARK: - Vault-path lookups + purges (tombstone honoring, account deletion)

    /// Every distinct vault path on file for one message-id (usually one; more
    /// than one only if different content was ever vaulted under the same id —
    /// see `vaultPath(messageID:contentSHA:)`'s dedup note).
    func vaultPaths(forMessageID messageID: String) throws -> [String] {
        try ensureOpen()
        var stmt: OpaquePointer?
        let sql = "SELECT DISTINCT vault_path FROM vaulted WHERE message_id = ?"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw err() }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, messageID, -1, SQLITE_TRANSIENT)
        var out: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let c = sqlite3_column_text(stmt, 0) { out.append(String(cString: c)) }
        }
        return out
    }

    /// Drop every vaulted row for one message-id (its tombstone is being
    /// honored — the vault copy is being deleted right along with it).
    func deleteVaultRows(forMessageID messageID: String) throws {
        try ensureOpen()
        try exec("BEGIN")
        defer { try? exec("COMMIT") }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "DELETE FROM vaulted WHERE message_id = ?", -1, &stmt, nil) == SQLITE_OK else { throw err() }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, messageID, -1, SQLITE_TRANSIENT)
        sqlite3_step(stmt)
    }

    /// Drop every vaulted row whose path lives under one account's Vault
    /// subtree (`deleteAccount` purging the whole account) — returns the
    /// removed vault paths so the caller can also unlink the files themselves.
    @discardableResult
    func deleteVaultRows(vaultPathPrefix prefix: String) throws -> [String] {
        try ensureOpen()
        var selectStmt: OpaquePointer?
        let selectSQL = "SELECT vault_path FROM vaulted WHERE vault_path LIKE ?"
        guard sqlite3_prepare_v2(db, selectSQL, -1, &selectStmt, nil) == SQLITE_OK else { throw err() }
        sqlite3_bind_text(selectStmt, 1, "\(prefix)%", -1, SQLITE_TRANSIENT)
        var out: [String] = []
        while sqlite3_step(selectStmt) == SQLITE_ROW {
            if let c = sqlite3_column_text(selectStmt, 0) { out.append(String(cString: c)) }
        }
        sqlite3_finalize(selectStmt)

        try exec("BEGIN")
        defer { try? exec("COMMIT") }
        var deleteStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "DELETE FROM vaulted WHERE vault_path LIKE ?", -1, &deleteStmt, nil) == SQLITE_OK else { throw err() }
        defer { sqlite3_finalize(deleteStmt) }
        sqlite3_bind_text(deleteStmt, 1, "\(prefix)%", -1, SQLITE_TRANSIENT)
        sqlite3_step(deleteStmt)
        return out
    }

    /// The recorded source folder per message-id (Stage 1 wrote `orig_folder`
    /// on every vaulted row precisely so Phase B could read it) — batched for
    /// the restore chunk, chunked like `tombstonedIDs` for the same
    /// bound-parameter reason. A message vaulted from several folders keeps
    /// its FIRST row's folder (MIN() for determinism); missing ids simply
    /// aren't in the result and the caller falls back to INBOX.
    func origFolders(forMessageIDs ids: [String]) throws -> [String: String] {
        guard !ids.isEmpty else { return [:] }
        try ensureOpen()
        var out: [String: String] = [:]
        for start in stride(from: 0, to: ids.count, by: 200) {
            let chunk = Array(ids[start..<min(start + 200, ids.count)])
            let placeholders = chunk.map { _ in "?" }.joined(separator: ",")
            var stmt: OpaquePointer?
            let sql = "SELECT message_id, MIN(orig_folder) FROM vaulted WHERE message_id IN (\(placeholders)) GROUP BY message_id"
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw err() }
            defer { sqlite3_finalize(stmt) }
            for (i, id) in chunk.enumerated() {
                sqlite3_bind_text(stmt, Int32(i + 1), id, -1, SQLITE_TRANSIENT)
            }
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let idC = sqlite3_column_text(stmt, 0),
                      let folderC = sqlite3_column_text(stmt, 1) else { continue }
                out[String(cString: idC)] = String(cString: folderC)
            }
        }
        return out
    }

    // MARK: - Retention pruning (BACKUPS.md §2.5 — Phase B, 0.0.55)

    /// Distinct message-ids with ANY row vaulted before `cutoff` — the
    /// retention sweep's candidate query, backed by `idx_vaulted_at`. ANY-row
    /// (i.e. MIN(vaulted_at) < cutoff) is the right semantics: a message
    /// re-recorded recently (UIDVALIDITY-reset dedup) still ages from its
    /// FIRST vaulting, and if it truly came back to life it has a live file
    /// and the sweep's vault-only check skips it anyway.
    func messageIDsVaultedBefore(_ cutoff: Date) throws -> [String] {
        try ensureOpen()
        var stmt: OpaquePointer?
        let sql = "SELECT DISTINCT message_id FROM vaulted WHERE vaulted_at < ?"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw err() }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, cutoff.timeIntervalSince1970)
        var out: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let c = sqlite3_column_text(stmt, 0) { out.append(String(cString: c)) }
        }
        return out
    }

    /// How many distinct message-ids `messageIDsVaultedBefore` would return —
    /// the Settings picker's count-bearing confirmation ("this will remove up
    /// to ~N messages on the next sweep"). Approximate by design: it doesn't
    /// subtract Fallen-tagged / restore-queued / still-live ids, which the
    /// sweep itself excludes — hence "up to".
    func countVaultedBefore(_ cutoff: Date) throws -> Int {
        try ensureOpen()
        var stmt: OpaquePointer?
        let sql = "SELECT COUNT(DISTINCT message_id) FROM vaulted WHERE vaulted_at < ?"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw err() }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, cutoff.timeIntervalSince1970)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    /// EVERY id on the restore queue, in ANY state — pending (`failed = 0`,
    /// possibly mid-job) AND parked failures (`failed = 1` missing-vault,
    /// `failed = 2` orphaned-account rows that persist across sessions
    /// awaiting the destination picker). The retention sweep excludes them
    /// all: pruning the vault copy behind a queued row destroys mail a
    /// restore has promised to deliver. (`pendingRestoreIDs(limit:)` is
    /// capped and pending-only, so it can't serve this.)
    func allRestoreQueueIDs() throws -> [String] {
        try ensureOpen()
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT message_id FROM restore_queue", -1, &stmt, nil) == SQLITE_OK else { throw err() }
        defer { sqlite3_finalize(stmt) }
        var out: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let c = sqlite3_column_text(stmt, 0) { out.append(String(cString: c)) }
        }
        return out
    }

    /// Batched form of `deleteVaultRows(forMessageID:)` for the retention
    /// sweep: one transaction per call (not one per id — the recordBatch
    /// rationale), `IN (…)` statements chunked at 200 ids to stay well under
    /// SQLite's ~999 bound-parameter limit (same chunking as `tombstonedIDs`).
    func deleteVaultRows(forMessageIDs ids: [String]) throws {
        guard !ids.isEmpty else { return }
        try ensureOpen()
        try exec("BEGIN")
        defer { try? exec("COMMIT") }
        for start in stride(from: 0, to: ids.count, by: 200) {
            let chunk = Array(ids[start..<min(start + 200, ids.count)])
            let placeholders = chunk.map { _ in "?" }.joined(separator: ",")
            var stmt: OpaquePointer?
            let sql = "DELETE FROM vaulted WHERE message_id IN (\(placeholders))"
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw err() }
            defer { sqlite3_finalize(stmt) }
            for (i, id) in chunk.enumerated() {
                sqlite3_bind_text(stmt, Int32(i + 1), id, -1, SQLITE_TRANSIENT)
            }
            sqlite3_step(stmt)
        }
    }

    // MARK: - Fallen watermark (the candidate sweep's lastmod mark)

    /// The last-considered `(db_uuid, lastmod)` pair, if any pass has ever run.
    func fallenWatermark() throws -> (dbUUID: String, lastmod: Int)? {
        try ensureOpen()
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT db_uuid, lastmod FROM purgatory_state WHERE id = 0", -1, &stmt, nil) == SQLITE_OK else { throw err() }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        let uuid = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
        let lastmod = Int(sqlite3_column_int64(stmt, 1))
        return (uuid, lastmod)
    }

    func setFallenWatermark(dbUUID: String, lastmod: Int) throws {
        try ensureOpen()
        let sql = "INSERT OR REPLACE INTO purgatory_state (id, db_uuid, lastmod) VALUES (0, ?, ?)"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw err() }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, dbUUID, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int64(stmt, 2, Int64(lastmod))
        sqlite3_step(stmt)
    }

    // MARK: - Restore queue (BACKUPS.md §2.4 — the resumable bulk restore)

    /// Why a queue row is parked. Raw values are the `failed` column.
    enum RestoreFailureReason: Int {
        case missingVaultCopy = 1
        case orphanedAccount = 2
    }

    /// One unit of owed restore work, semantics included (see the schema doc).
    struct PendingRestore {
        let messageID: String
        let toOriginal: Bool
        let destMaildir: String?
    }

    /// Enqueue ids owed a restore. `INSERT OR IGNORE`, so re-enqueuing an id
    /// already pending is a no-op (it keeps its original position AND its
    /// original mode) and re-enqueuing one parked as `failed` leaves it
    /// parked — a user who re-runs Restore on a message whose vault copy is
    /// genuinely gone shouldn't reopen the same doomed work.
    /// (`assignDestinationAndRequeue` is the deliberate un-parking path.)
    func enqueueRestore(_ ids: [String], toOriginal: Bool = false) throws {
        guard !ids.isEmpty else { return }
        try ensureOpen()
        try exec("BEGIN")
        defer { try? exec("COMMIT") }
        let sql = "INSERT OR IGNORE INTO restore_queue (message_id, failed, to_original, enqueued_at) VALUES (?, 0, ?, ?)"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw err() }
        defer { sqlite3_finalize(stmt) }
        let now = Date().timeIntervalSince1970
        for id in ids {
            sqlite3_bind_text(stmt, 1, id, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int(stmt, 2, toOriginal ? 1 : 0)
            sqlite3_bind_double(stmt, 3, now)
            sqlite3_step(stmt)
            sqlite3_reset(stmt)
        }
    }

    /// The next chunk of work still owed, oldest enqueue first (FIFO — a
    /// restore requested before the app quit finishes before one requested
    /// after it resumed). Parked failures are excluded, so the runner's
    /// "chunk came back empty" is a true end-of-work signal.
    func pendingRestores(limit: Int) throws -> [PendingRestore] {
        try ensureOpen()
        var stmt: OpaquePointer?
        let sql = """
        SELECT message_id, to_original, dest_maildir FROM restore_queue
        WHERE failed = 0 ORDER BY enqueued_at, message_id LIMIT ?
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw err() }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(limit))
        var out: [PendingRestore] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let c = sqlite3_column_text(stmt, 0) else { continue }
            out.append(.init(messageID: String(cString: c),
                             toOriginal: sqlite3_column_int(stmt, 1) != 0,
                             destMaildir: sqlite3_column_text(stmt, 2).map { String(cString: $0) }))
        }
        return out
    }

    /// Ids-only convenience (tests, counts).
    func pendingRestoreIDs(limit: Int) throws -> [String] {
        try pendingRestores(limit: limit).map(\.messageID)
    }

    /// The parked orphaned-account ids — the destination picker's work list,
    /// durable across quit (an unanswered picker re-offers at next launch).
    func orphanedRestoreIDs() throws -> [String] {
        try ensureOpen()
        var stmt: OpaquePointer?
        let sql = "SELECT message_id FROM restore_queue WHERE failed = \(RestoreFailureReason.orphanedAccount.rawValue)"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw err() }
        defer { sqlite3_finalize(stmt) }
        var out: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let c = sqlite3_column_text(stmt, 0) { out.append(String(cString: c)) }
        }
        return out
    }

    /// Un-park the orphaned rows with a user-chosen destination account —
    /// they rejoin the pending set and the runner routes them to `destMaildir`
    /// (keeping each row's own restore MODE: an original-folder restore stays
    /// an original-folder restore, just inside the new account).
    func assignDestinationAndRequeue(_ ids: [String], destMaildir: String) throws {
        guard !ids.isEmpty else { return }
        try ensureOpen()
        try exec("BEGIN")
        defer { try? exec("COMMIT") }
        var stmt: OpaquePointer?
        let sql = "UPDATE restore_queue SET failed = 0, dest_maildir = ? WHERE message_id = ?"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw err() }
        defer { sqlite3_finalize(stmt) }
        for id in ids {
            sqlite3_bind_text(stmt, 1, destMaildir, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, id, -1, SQLITE_TRANSIENT)
            sqlite3_step(stmt)
            sqlite3_reset(stmt)
        }
    }

    /// Drop rows for ids that landed — the chunk's commit point.
    func finishRestore(_ ids: [String]) throws {
        guard !ids.isEmpty else { return }
        try ensureOpen()
        try exec("BEGIN")
        defer { try? exec("COMMIT") }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "DELETE FROM restore_queue WHERE message_id = ?", -1, &stmt, nil) == SQLITE_OK else { throw err() }
        defer { sqlite3_finalize(stmt) }
        for id in ids {
            sqlite3_bind_text(stmt, 1, id, -1, SQLITE_TRANSIENT)
            sqlite3_step(stmt)
            sqlite3_reset(stmt)
        }
    }

    /// Park ids that couldn't restore, by reason. They stay on the table (so
    /// counts are reportable, and orphaned rows can be re-queued via the
    /// destination picker) but never come back from `pendingRestores`.
    func markRestoreFailed(_ ids: [String], reason: RestoreFailureReason) throws {
        guard !ids.isEmpty else { return }
        try ensureOpen()
        try exec("BEGIN")
        defer { try? exec("COMMIT") }
        var stmt: OpaquePointer?
        let sql = "UPDATE restore_queue SET failed = \(reason.rawValue) WHERE message_id = ?"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw err() }
        defer { sqlite3_finalize(stmt) }
        for id in ids {
            sqlite3_bind_text(stmt, 1, id, -1, SQLITE_TRANSIENT)
            sqlite3_step(stmt)
            sqlite3_reset(stmt)
        }
    }

    /// Ids still owed a restore — the progress bar's denominator.
    func pendingRestoreCount() throws -> Int {
        try restoreQueueCount(where: "failed = 0")
    }

    /// Ids parked as unrestorable, ANY reason — diagnostics/tests.
    func failedRestoreCount() throws -> Int {
        try restoreQueueCount(where: "failed != 0")
    }

    private func restoreQueueCount(where clause: String) throws -> Int {
        try ensureOpen()
        var stmt: OpaquePointer?
        let sql = "SELECT COUNT(*) FROM restore_queue WHERE \(clause)"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw err() }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    /// Drop parked failures of ONE reason once handled (missing-vault after
    /// the notice; orphaned after the picker is answered or cancelled).
    /// Deliberately NOT a whole-table wipe: a job can end with failures AND
    /// unfinished work (Stop pressed mid-run), and pending rows must survive —
    /// as must the OTHER reason's parked rows (orphaned rows outlive the run
    /// while the destination picker is on screen).
    func clearFailedRestores(reason: RestoreFailureReason) throws {
        try ensureOpen()
        try exec("DELETE FROM restore_queue WHERE failed = \(reason.rawValue)")
    }

    // MARK: - helpers
    private func exec(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw err() }
    }
    private func err() -> NSError {
        NSError(domain: "sqlite", code: Int(sqlite3_errcode(db)),
                userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
    }
}

// SQLite wants this transient-destructor constant for bound Swift strings.
private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
