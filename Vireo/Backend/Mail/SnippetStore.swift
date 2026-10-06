import Foundation
import SwiftUI
import SQLite3

/// Persistent first-characters-of-body store for the list's preview line
/// (Appearance ▸ "First characters of the message").
///
/// Message bodies are immutable, so each snippet is computed ONCE and kept
/// forever: visible rows ask for what they're missing, misses are fetched in
/// batches off the background lane (one `notmuch show` filename lookup per 200
/// ids + a 48KB head-read per file), and every hit after that is a dictionary
/// lookup. A fixed 400-character snippet is stored — display truncates to the
/// user's preview-length setting, so changing that setting never invalidates
/// the store. The reader backfills snippets for free when a message is opened.
///
/// Storage is SQLite (0.0.64, `snippets.sqlite`, the VaultStore/ContactsStore
/// shape) — snippets.json before it grew to ~10MB, and "the store is small"
/// assumptions had its whole-file decode + poisoning heal running on the main
/// thread at every launch (~9s of the 2026-08-08 launch stall) and every
/// debounced persist re-encoding the entire store on the main actor. Rows now
/// upsert individually off-main; the in-memory dictionary rows render from is
/// prewarmed off-main at init and announces itself via `revision` (first
/// render shows blank previews for the prewarm beat instead of a frozen app).
/// Write-once is enforced at the DB too (INSERT OR IGNORE). A legacy
/// snippets.json imports once — healed, then renamed `.imported`.
@MainActor
final class SnippetStore: ObservableObject {
    /// Stored length — the settings maximum, truncated at display time.
    static let storedLength = 400
    /// Bumped when the preview's quote rule changes so stored rows re-heal
    /// once (`SnippetDB.quoteHealVersion`). 1 = PreviewText (2026-10-02):
    /// previews show the message's own words, never the quoted history.
    static let quoteHealVersion: Int32 = 1
    /// A plain-text body is scanned for its own contribution synchronously
    /// (the note() contract); bound the scan — a 400-character preview never
    /// needs more than the head of a pathological multi-MB body.
    private static let plainScanLimit = 16 * 1024

    /// Bumps when new snippets land so the list refreshes its badge map.
    @Published private(set) var revision = 0

    private var cache: [String: String] = [:]
    private var inFlight = Set<String>()
    private var fetchTask: Task<Void, Never>?
    /// Row writes in flight — awaited by `flushPendingWrites()` (tests, and
    /// anything that must see the DB caught up); entries remove themselves.
    private var pendingWrites: [UUID: Task<Void, Never>] = [:]
    /// Lands when the off-main prewarm (legacy import + full row read) has
    /// merged into `cache`. `request()` no-ops until then — the prewarm's
    /// `revision` bump re-triggers the caller's rebuild, which re-requests.
    private(set) var prewarmTask: Task<Void, Never>?
    private var prewarmed = false
    private let notmuch: any NotmuchIndexing
    private let db: SnippetDB

    init(notmuch: any NotmuchIndexing) {
        self.notmuch = notmuch
        let support = BundledTools.supportDirectory
        let db = SnippetDB(url: support.appendingPathComponent("snippets.sqlite"))
        self.db = db
        let legacyURL = support.appendingPathComponent("snippets.json")
        prewarmTask = Task { [weak self] in
            // One-time legacy import: decode + heal OFF-main (the two main-
            // thread stalls the move exists to kill), rows INSERT OR IGNOREd,
            // then the JSON renamed `.imported` — rollback insurance for one
            // version, and the rename is what makes the import one-time.
            // (#21: the existence check and the rename run off main too.)
            let healed = await Task.detached(priority: .utility) { () -> [String: String]? in
                guard FileManager.default.fileExists(atPath: legacyURL.path) else { return nil }
                guard let data = try? Data(contentsOf: legacyURL),
                      let stored = try? JSONDecoder().decode([String: String].self, from: data)
                else { return [:] }
                return Self.healed(stored)
            }.value
            if let healed {
                await db.insertIgnoring(healed)
                await Task.detached(priority: .utility) {
                    let importedURL = legacyURL.appendingPathExtension("imported")
                    try? FileManager.default.removeItem(at: importedURL)
                    try? FileManager.default.moveItem(at: legacyURL, to: importedURL)
                }.value
            }
            var rows = await db.all()
            // One-time heal of rows stored before previews dropped quoted
            // history (write-once had kept "… On <date>, X wrote:" forever).
            // Off-main, changed rows only, persisted, then marked done so
            // later launches never re-scan.
            if await db.quoteHealVersion() < Self.quoteHealVersion {
                let snapshot = rows
                let healed = await Task.detached(priority: .utility) {
                    Self.quoteHealed(snapshot)
                }.value
                await db.replace(healed)
                await db.setQuoteHealVersion(Self.quoteHealVersion)
                rows.merge(healed) { _, new in new }
            }
            guard let self, !Task.isCancelled else { return }
            // The DB is the write-once authority: for any id both sides know,
            // its row won (a racing `note()` lost its INSERT OR IGNORE too).
            self.cache.merge(rows) { _, dbRow in dbRow }
            self.prewarmed = true
            if !rows.isEmpty { self.revision += 1 }   // blank previews refill
        }
    }

    /// Entries that are recognizably raw markup, removed — applied when a
    /// legacy snippets.json imports. Deliberately narrow — a plain-text
    /// snippet legitimately starting with "<3" must survive; whole-document
    /// markers can only come from an unflattened HTML body (the 0.0.62
    /// note()-stored-raw damage, permanent under write-once). Pure so tests
    /// pin it.
    nonisolated static func healed(_ stored: [String: String]) -> [String: String] {
        stored.filter {
            !($0.value.localizedCaseInsensitiveContains("<!doctype")
              || $0.value.localizedCaseInsensitiveContains("<html")
              || $0.value.localizedCaseInsensitiveContains("<blockquote"))
        }
    }

    /// Stored rows whose text changes under the quote rule, mapped to their
    /// healed text — ONLY the changed ones, so the write-back is minimal.
    /// Pure so tests pin it.
    nonisolated static func quoteHealed(_ rows: [String: String]) -> [String: String] {
        var out: [String: String] = [:]
        for (mid, text) in rows {
            let healed = PreviewText.stripFlattened(text)
            if healed != text { out[mid] = healed }
        }
        return out
    }

    /// A body in hand → its preview text: the sender's OWN contribution
    /// (quoted history, attributions and reply headers dropped), flattened.
    /// HTML runs the quote-container pre-pass before flattening.
    nonisolated static func ownPreview(body: String, isHTML: Bool) -> String {
        let text = isHTML
            ? HTMLSanitizer.plainText(from: PreviewText.stripQuoteMarkup(body))
            : String(body.prefix(plainScanLimit))
        return PreviewText.stripFlattened(clean(PreviewText.ownContribution(text)))
    }

    func snippet(for mid: String) -> String? { cache[mid] }

    /// Write-once backfill from a path that already has the body in hand (the
    /// reader, thread previews) — no fetch ever needed for mail you've opened.
    /// HTML bodies are flattened OFF-MAIN before storing: this path used to
    /// trust its caller and stored raw markup verbatim, which put
    /// "<!DOCTYPE html>…" in a fresh draft's preview line whenever the
    /// expansion backfill won the race against the tag-stripping fetch path.
    func note(messageID mid: String, body: String, isHTML: Bool) {
        guard cache[mid] == nil, !inFlight.contains(mid) else { return }
        guard isHTML else {
            let cleaned = Self.ownPreview(body: body, isHTML: false)
            cache[mid] = cleaned
            persistRows([mid: cleaned])
            return
        }
        inFlight.insert(mid)
        Task { [weak self] in
            let cleaned = await Task.detached(priority: .utility) {
                Self.ownPreview(body: body, isHTML: true)
            }.value
            guard let self else { return }
            self.inFlight.remove(mid)
            guard self.cache[mid] == nil else { return }
            self.cache[mid] = cleaned
            self.revision += 1   // async land — rows re-render with the clean text
            self.persistRows([mid: cleaned])
        }
    }

    /// Ask for snippets the view is missing. Ids already stored or in flight
    /// are ignored; the rest fetch in one debounced background pass, then
    /// `revision` bumps so rows re-render. Safe to call on every rebuild.
    func request(_ mids: [String]) {
        guard prewarmed else { return }   // prewarm's bump re-triggers the rebuild that called us
        let missing = mids.filter { cache[$0] == nil && !inFlight.contains($0) }
        guard !missing.isEmpty else { return }
        inFlight.formUnion(missing)
        let batch = missing
        fetchTask = Task { [weak self] in
            // Coalesce a burst of rebuilds into one pass.
            try? await Task.sleep(for: .milliseconds(150))
            guard let self, !Task.isCancelled else { return }
            let pairs = (try? await self.notmuch.firstFiles(forMessageIDs: batch,
                                                            lane: .background)) ?? []
            // The head-reads happen OFF the main actor — this store is
            // main-actor-bound, and 2000 small file reads in its own context
            // would stall the UI (the interactive-lane lesson, again).
            let found = await Task.detached(priority: .utility) {
                var out: [String: String] = [:]
                for (mid, file) in pairs {
                    // cleanBody already drops blockquotes / "> " lines /
                    // one-line attributions; the flattened pass catches what
                    // it can't (wrapped attributions, Outlook header blocks).
                    out[mid] = PreviewText.stripFlattened(
                        Self.clean(LLMClassifier.extract(file)?.snippet ?? ""))
                }
                return out
            }.value
            self.inFlight.subtract(batch)
            guard !found.isEmpty else { return }
            self.cache.merge(found) { old, _ in old }   // write-once
            self.revision += 1
            self.persistRows(found)
        }
    }

    /// Wait until every enqueued row write has committed (tests; the fetch
    /// pass's own write rides `fetchTask`).
    func flushPendingWrites() async {
        if let fetchTask { await fetchTask.value }
        for task in pendingWrites.values { await task.value }
    }

    nonisolated private static func clean(_ body: String) -> String {
        String(body.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                   .trimmingCharacters(in: .whitespacesAndNewlines)
                   .prefix(storedLength))
    }

    /// Row-level, off-main persistence — what replaced the debounced
    /// whole-file rewrite (encoding a ~10MB dictionary on the main actor
    /// every couple of seconds of activity).
    private func persistRows(_ rows: [String: String]) {
        let id = UUID()
        let db = self.db
        pendingWrites[id] = Task { [weak self] in
            await db.insertIgnoring(rows)
            self?.pendingWrites[id] = nil
        }
    }
}

/// The snippet store's SQLite sidecar — raw SQLite3 in WAL mode, modeled on
/// `VaultStore`/`ContactsStore`. One table, message-id keyed; write-once is
/// INSERT OR IGNORE (message bodies are immutable — the first snippet is the
/// right one forever). Lives in Application Support next to the store it
/// replaced.
actor SnippetDB {
    private let url: URL
    private var db: OpaquePointer?

    private static let schema = """
    PRAGMA journal_mode = WAL;
    PRAGMA synchronous  = NORMAL;

    CREATE TABLE IF NOT EXISTS snippets (
      message_id TEXT PRIMARY KEY,
      snippet    TEXT NOT NULL
    );
    """

    init(url: URL) { self.url = url }

    private func ensureOpen() -> OpaquePointer? {
        if let db { return db }
        var handle: OpaquePointer?
        guard sqlite3_open(url.path, &handle) == SQLITE_OK, let opened = handle else {
            if let handle { sqlite3_close(handle) }
            return nil
        }
        sqlite3_exec(opened, Self.schema, nil, nil, nil)
        db = opened
        return opened
    }

    /// Batch write-once insert — one transaction per batch, existing rows
    /// kept (the first write wins, cache and DB agreeing by construction).
    func insertIgnoring(_ rows: [String: String]) {
        guard !rows.isEmpty, let db = ensureOpen() else { return }
        sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil)
        var stmt: OpaquePointer?
        let sql = "INSERT OR IGNORE INTO snippets (message_id, snippet) VALUES (?, ?)"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            return
        }
        defer { sqlite3_finalize(stmt) }
        for (mid, snippet) in rows {
            sqlite3_bind_text(stmt, 1, mid, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, snippet, -1, SQLITE_TRANSIENT)
            sqlite3_step(stmt)
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
        }
        sqlite3_exec(db, "COMMIT", nil, nil, nil)
    }

    /// Write-back for the one-time quote heal — the ONE place a stored
    /// snippet is replaced (write-once otherwise; see quoteHealVersion).
    func replace(_ rows: [String: String]) {
        guard !rows.isEmpty, let db = ensureOpen() else { return }
        sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil)
        var stmt: OpaquePointer?
        let sql = "INSERT OR REPLACE INTO snippets (message_id, snippet) VALUES (?, ?)"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            return
        }
        defer { sqlite3_finalize(stmt) }
        for (mid, snippet) in rows {
            sqlite3_bind_text(stmt, 1, mid, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, snippet, -1, SQLITE_TRANSIENT)
            sqlite3_step(stmt)
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
        }
        sqlite3_exec(db, "COMMIT", nil, nil, nil)
    }

    /// Which quote-heal pass the stored rows have had (SQLite `user_version`;
    /// 0 on a fresh or pre-2026-10 DB).
    func quoteHealVersion() -> Int32 {
        guard let db = ensureOpen() else { return 0 }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA user_version", -1, &stmt, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? sqlite3_column_int(stmt, 0) : 0
    }

    func setQuoteHealVersion(_ v: Int32) {
        guard let db = ensureOpen() else { return }
        sqlite3_exec(db, "PRAGMA user_version = \(v)", nil, nil, nil)
    }

    /// The prewarm's one full read — a single table scan off the main actor,
    /// replacing the launch-time whole-file JSON decode.
    func all() -> [String: String] {
        guard let db = ensureOpen() else { return [:] }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT message_id, snippet FROM snippets",
                                 -1, &stmt, nil) == SQLITE_OK else { return [:] }
        defer { sqlite3_finalize(stmt) }
        var out: [String: String] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let mid = sqlite3_column_text(stmt, 0),
               let snippet = sqlite3_column_text(stmt, 1) {
                out[String(cString: mid)] = String(cString: snippet)
            }
        }
        return out
    }
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
