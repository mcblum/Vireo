import Foundation
import SwiftUI
import SQLite3

/// The mailing-list library (0.0.69): named recipient groups the composer
/// addresses as one chip, expanded at send time. New-subsystem doctrine: its
/// own engine + `.environmentObject`, nothing on AppState beyond the property.
///
/// Storage is SQLite (`contacts.sqlite` — the name the vestigial ranked-
/// contacts store reserved but never created; that dead code was deleted when
/// this landed), the SnippetStore shape: in-memory truth for rendering, an
/// actor over the DB, row writes off-main, a prewarm task at init. Lists are
/// hundreds of rows at most, so mutations persist whole rows in one
/// transaction — simple beats clever at this scale.
///
/// Organization mirrors the template library exactly (Matt's parity ruling
/// 2026-08-27): ONE level of folders in a REGISTRY (`folders` — so empty
/// folders can exist and folders have an explicit strip order), and the
/// in-memory `lists` array order is the display order (top level first, then
/// each folder's members) — drag-reorder rewrites it and positions persist.
@MainActor
final class MailingListStore: ObservableObject {
    @Published private(set) var lists: [MailingList] = []
    /// The folder registry, in strip display order. Independent of list
    /// membership (an empty folder is legal, exactly like templateFolders).
    @Published private(set) var folders: [String] = []

    private let db: MailingListDB
    /// Lands when the off-main load has merged into `lists`. Mutations before
    /// prewarm are legal; the prewarm MERGES around them — in-memory lists win
    /// by id, and a list deleted during the window stays deleted
    /// (`tombstones`) instead of resurrecting from the disk read.
    private(set) var prewarmTask: Task<Void, Never>?
    private var tombstones = Set<UUID>()
    private var prewarmed = false
    private var pendingWrites: [UUID: Task<Void, Never>] = [:]

    init(url: URL? = nil) {
        let db = MailingListDB(url: url
            ?? BundledTools.supportDirectory.appendingPathComponent("contacts.sqlite"))
        self.db = db
        prewarmTask = Task { [weak self] in
            let loaded = await db.loadAll()
            guard let self, !Task.isCancelled else { return }
            let inMemory = Set(self.lists.map(\.id))
            self.lists += loaded.lists.filter { !inMemory.contains($0.id) && !self.tombstones.contains($0.id) }
            // Registry heal: any folder a list names but the registry lost
            // (or a pre-registry v2 DB) appends to the strip.
            var registry = loaded.folders.filter { !self.folders.contains($0) }
            registry = self.folders + registry
            for name in self.lists.compactMap(\.folder) where !registry.contains(name) {
                registry.append(name)
            }
            self.folders = registry
            self.normalizeOrder()
            self.prewarmed = true
            self.tombstones = []
        }
    }

    // MARK: - Queries

    func list(id: UUID) -> MailingList? { lists.first { $0.id == id } }

    /// nil = the list no longer exists (a stale draft ref) — callers must
    /// treat that as an error, not an empty recipient set.
    func members(for id: UUID) -> [EmailAddress]? { list(id: id)?.members }

    /// A suggestion hit: the list, plus the keyword that matched when the
    /// NAME didn't — the row shows it ("LDN 2026-2027 B3 · 17 — hockey") so
    /// an alias hit doesn't read as a glitch.
    struct NameMatch: Identifiable {
        var list: MailingList
        var keyword: String?
        var id: UUID { list.id }
    }

    /// Match for the recipient field's suggestions — the same subsequence
    /// fuzzy rule as contacts, against the name AND each keyword alias, so
    /// "bkc" finds "Book Club" and "hock" finds the hockey team whatever
    /// it's actually called.
    func match(_ query: String, limit: Int = 3) -> [NameMatch] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return [] }
        var out: [NameMatch] = []
        for list in lists {
            if Self.fuzzy(q, in: list.name.lowercased()) {
                out.append(NameMatch(list: list, keyword: nil))
            } else if let hit = list.keywords.first(where: { Self.fuzzy(q, in: $0.lowercased()) }) {
                out.append(NameMatch(list: list, keyword: hit))
            }
            if out.count == limit { break }
        }
        return out
    }

    // MARK: - List mutations

    @discardableResult
    func create(name: String) -> MailingList {
        let list = MailingList(id: UUID(), name: uniqueName(name), members: [])
        lists.append(list)
        normalizeOrder()
        persistStructure()
        return list
    }

    func rename(_ id: UUID, to name: String) {
        guard var list = list(id: id) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed != list.name else { return }
        list.name = uniqueName(trimmed, excluding: id)
        replace(list)
    }

    func delete(_ id: UUID) {
        lists.removeAll { $0.id == id }
        if !prewarmed { tombstones.insert(id) }
        let db = self.db
        enqueue { await db.deleteList(id) }
        persistStructure()
    }

    /// Upsert members into a list, deduplicating case-insensitively on
    /// address. A re-import updates names in place instead of duplicating —
    /// same contract as the DB's UNIQUE(list_id, address). Returns what
    /// happened, for the import summary.
    @discardableResult
    func addMembers(_ incoming: [EmailAddress], to id: UUID) -> (added: Int, updated: Int) {
        guard var list = list(id: id) else { return (0, 0) }
        var index = Dictionary(uniqueKeysWithValues:
            list.members.enumerated().map { ($0.element.address.lowercased(), $0.offset) })
        var added = 0, updated = 0
        for member in incoming {
            let key = member.address.lowercased()
            if let at = index[key] {
                if let name = member.name, list.members[at].name != name {
                    list.members[at] = EmailAddress(name: name, address: list.members[at].address)
                    updated += 1
                }
            } else {
                index[key] = list.members.count
                list.members.append(member)
                added += 1
            }
        }
        if added > 0 || updated > 0 { replace(list) }
        return (added, updated)
    }

    func removeMember(_ address: String, from id: UUID) {
        guard var list = list(id: id) else { return }
        let key = address.lowercased()
        list.members.removeAll { $0.address.lowercased() == key }
        replace(list)
    }

    /// Edit one member IN PLACE — name, address, or both — keeping its position
    /// in the roster (0.0.81). `addMembers` can fill in a missing name but
    /// can't correct a typo'd address, and removing-then-adding sends the
    /// person to the bottom of the list.
    ///
    /// Returns false when the new address already belongs to someone ELSE on
    /// this list: the caller says so, rather than silently collapsing two
    /// people into one row.
    @discardableResult
    func updateMember(_ original: String, to member: EmailAddress, in id: UUID) -> Bool {
        guard var list = list(id: id) else { return false }
        let oldKey = original.lowercased()
        let newKey = member.address.lowercased()
        guard let at = list.members.firstIndex(where: { $0.address.lowercased() == oldKey }) else {
            return false
        }
        if newKey != oldKey, list.members.contains(where: { $0.address.lowercased() == newKey }) {
            return false
        }
        guard list.members[at] != member else { return true }   // nothing to write
        list.members[at] = member
        replace(list)
        return true
    }

    /// Replace a list's autocomplete aliases from the pane's free-text field.
    func setKeywords(_ id: UUID, fromText text: String) {
        guard var list = list(id: id) else { return }
        let parsed = MailingList.parseKeywords(text)
        guard parsed != list.keywords else { return }
        list.keywords = parsed
        replace(list)
    }

    // MARK: - Folders (registry + strip order — the templateFolders model)

    /// Create an empty folder (the container menu's New Folder…). Uniqued;
    /// appended to the strip.
    @discardableResult
    func createFolder(_ name: String) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        guard !folders.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) else {
            return folders.first { $0.caseInsensitiveCompare(trimmed) == .orderedSame }
        }
        folders.append(trimmed)
        persistStructure()
        return trimmed
    }

    func renameFolder(_ old: String, to new: String) {
        let trimmed = new.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed != old,
              let at = folders.firstIndex(of: old) else { return }
        folders[at] = trimmed
        for i in lists.indices where lists[i].folder == old { lists[i].folder = trimmed }
        persistStructure()
    }

    /// Delete a folder: it leaves the strip; its lists move to the top level
    /// (nothing else is deleted — the template-folder contract).
    func deleteFolder(_ name: String) {
        folders.removeAll { $0 == name }
        for i in lists.indices where lists[i].folder == name { lists[i].folder = nil }
        normalizeOrder()
        persistStructure()
    }

    /// Reorder the folder strip (drag): move `name` so it lands at `slot` in
    /// the CURRENT strip (slot counts include the folder's own position — the
    /// sidebar's remove-then-clamp math).
    func moveFolder(_ name: String, toIndex slot: Int) {
        guard let from = folders.firstIndex(of: name) else { return }
        var strip = folders
        strip.remove(at: from)
        let to = min(max(0, slot > from ? slot - 1 : slot), strip.count)
        strip.insert(name, at: to)
        guard strip != folders else { return }
        folders = strip
        normalizeOrder()
        persistStructure()
    }

    /// Move a list to a container (nil = top level) and optionally to a slot
    /// within it (nil = append on section change, no-op otherwise) — the
    /// drag-and-drop AND Move to Folder verb. A named folder auto-registers
    /// (the Move to Folder ▸ New Folder flow). Slot semantics are
    /// `AppState.reorderedTemplates`' exactly: an INSERTION index in the
    /// PRE-removal section (SidebarDnD proposals), so a downward drag within
    /// one section shifts by one once the item is removed.
    func moveList(_ id: UUID, toFolder folder: String?, atIndex slot: Int? = nil) {
        guard let reordered = Self.reorderedLists(lists, moving: id,
                                                  toFolder: folder, atIndex: slot) else { return }
        lists = reordered
        if let value = reordered.first(where: { $0.id == id })?.folder,
           !folders.contains(value) {
            folders.append(value)   // adopt + append the newcomer
        }
        normalizeOrder()
        persistStructure()
    }

    /// The pure move arithmetic — a mirror of `AppState.reorderedTemplates`
    /// (test-pinned there; pinned here too so the twins can't drift).
    nonisolated static func reorderedLists(_ lists: [MailingList], moving id: UUID,
                                           toFolder folder: String?,
                                           atIndex slot: Int?) -> [MailingList]? {
        guard let from = lists.firstIndex(where: { $0.id == id }) else { return nil }
        let trimmed = folder?.trimmingCharacters(in: .whitespaces)
        let value = (trimmed?.isEmpty ?? true) ? nil : trimmed
        guard lists[from].folder != value || slot != nil else { return nil }
        var adjustedSlot = slot
        if let slot, lists[from].folder == value,
           let preIdx = lists.filter({ $0.folder == value })
               .firstIndex(where: { $0.id == id }),
           preIdx < slot {
            adjustedSlot = slot - 1
        }
        var out = lists
        var moved = out.remove(at: from)
        moved.folder = value
        let section = out.enumerated().filter { $0.element.folder == value }
        let target: Int
        if let adjustedSlot, adjustedSlot < section.count {
            target = section[adjustedSlot].offset
        } else if let last = section.last {
            target = last.offset + 1
        } else {
            target = out.count
        }
        out.insert(moved, at: min(target, out.count))
        return out
    }

    /// Back-compat verb (chip menu / older call sites): move with no slot.
    func setFolder(_ id: UUID, folder: String?) { moveList(id, toFolder: folder) }

    /// Await every enqueued row write (tests; quit needs nothing — writes are
    /// enqueued synchronously with the mutation and finish in milliseconds).
    func flushPendingWrites() async {
        if let prewarmTask { await prewarmTask.value }
        for task in pendingWrites.values { await task.value }
    }

    // MARK: - Internals

    /// Canonical array order: top-level lists (their relative order kept),
    /// then each registry folder's members in strip order. Makes "position =
    /// array index" true by construction, so per-container filters render the
    /// dragged order and one integer column persists it.
    private func normalizeOrder() {
        let top = lists.filter { $0.folder == nil }
        var grouped = Dictionary(grouping: lists.filter { $0.folder != nil }, by: { $0.folder! })
        var ordered = top
        for folder in folders { ordered += grouped.removeValue(forKey: folder) ?? [] }
        // Folders a list names but the registry lost (shouldn't happen —
        // healed at load, auto-registered on move) still render last, never
        // vanish.
        for (_, strays) in grouped.sorted(by: { $0.key < $1.key }) { ordered += strays }
        if ordered.map(\.id) != lists.map(\.id) { lists = ordered }
    }

    private func replace(_ list: MailingList) {
        if let i = lists.firstIndex(where: { $0.id == list.id }) { lists[i] = list }
        let position = lists.firstIndex { $0.id == list.id } ?? 0
        let db = self.db
        enqueue { await db.save(list, position: position) }
    }

    /// Persist the whole structure — every list row (with its position) and
    /// the folder strip — in one transaction. Runs on every structural change
    /// (create/delete/move/folder ops); at library scale this is milliseconds
    /// off-main and can never drift from memory.
    private func persistStructure() {
        let snapshot = lists
        let strip = folders
        let db = self.db
        enqueue { await db.saveAll(snapshot, folders: strip) }
    }

    private func enqueue(_ work: @escaping () async -> Void) {
        let id = UUID()
        pendingWrites[id] = Task { [weak self] in
            await work()
            self?.pendingWrites[id] = nil
        }
    }

    /// "Book Club", "Book Club 2", … — the Signature.uniqueName convention.
    private func uniqueName(_ base: String, excluding: UUID? = nil) -> String {
        let trimmed = base.trimmingCharacters(in: .whitespaces)
        let name = trimmed.isEmpty ? "New List" : trimmed
        let taken = Set(lists.filter { $0.id != excluding }.map { $0.name.lowercased() })
        guard taken.contains(name.lowercased()) else { return name }
        var n = 2
        while taken.contains("\(name) \(n)".lowercased()) { n += 1 }
        return "\(name) \(n)"
    }

    private static func fuzzy(_ needle: String, in haystack: String) -> Bool {
        var i = needle.startIndex
        for c in haystack where i < needle.endIndex && c == needle[i] {
            i = needle.index(after: i)
        }
        return i == needle.endIndex
    }
}

/// The mailing lists' SQLite sidecar — raw SQLite3 in WAL mode, the
/// SnippetDB idiom. Three tables (lists / members / the folder registry);
/// order persists via `position`; re-import dedupe is enforced at the schema
/// (`UNIQUE` via the members primary key).
actor MailingListDB {
    private let url: URL
    private var db: OpaquePointer?

    private static let schema = """
    PRAGMA journal_mode = WAL;
    PRAGMA synchronous  = NORMAL;

    CREATE TABLE IF NOT EXISTS lists (
      id       TEXT PRIMARY KEY,
      name     TEXT NOT NULL,
      keywords TEXT,
      folder   TEXT,
      position INTEGER NOT NULL DEFAULT 0
    );
    CREATE TABLE IF NOT EXISTS members (
      list_id  TEXT NOT NULL,
      address  TEXT NOT NULL,
      name     TEXT,
      position INTEGER NOT NULL DEFAULT 0,
      PRIMARY KEY (list_id, address)
    );
    CREATE TABLE IF NOT EXISTS folders (
      name     TEXT PRIMARY KEY,
      position INTEGER NOT NULL DEFAULT 0
    );
    PRAGMA user_version = 2;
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
        migrateIfNeeded(opened)
        db = opened
        return opened
    }

    /// v1 → v2: the keywords/folder columns (aliases + folders, 0.0.69 second
    /// wave). Guarded by a COLUMN PROBE, not the version stamp alone — the
    /// schema exec above already restamped user_version on a v1 file whose
    /// CREATE IF NOT EXISTS no-opped (the VaultStore migration lesson). The
    /// folders table needs no probe: CREATE IF NOT EXISTS is its migration.
    private func migrateIfNeeded(_ db: OpaquePointer) {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(lists)", -1, &stmt, nil) == SQLITE_OK else { return }
        var columns = Set<String>()
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let name = sqlite3_column_text(stmt, 1) { columns.insert(String(cString: name)) }
        }
        sqlite3_finalize(stmt)
        if !columns.contains("keywords") {
            sqlite3_exec(db, "ALTER TABLE lists ADD COLUMN keywords TEXT", nil, nil, nil)
        }
        if !columns.contains("folder") {
            sqlite3_exec(db, "ALTER TABLE lists ADD COLUMN folder TEXT", nil, nil, nil)
        }
    }

    /// Whole-list upsert: the list row, then delete + reinsert its members in
    /// one transaction. At mailing-list scale (hundreds of rows) this is the
    /// simplest write that can't drift from memory.
    func save(_ list: MailingList, position: Int) {
        guard let db = ensureOpen() else { return }
        sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil)
        defer { sqlite3_exec(db, "COMMIT", nil, nil, nil) }
        upsertListRow(db, list, position: position)
        replaceMembers(db, list)
    }

    /// The structural snapshot: every list row's name/keywords/folder/position
    /// plus the folder strip, one transaction. Members are NOT touched — they
    /// ride the per-list `save` (a reorder must not rewrite every roster).
    func saveAll(_ lists: [MailingList], folders: [String]) {
        guard let db = ensureOpen() else { return }
        sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil)
        defer { sqlite3_exec(db, "COMMIT", nil, nil, nil) }
        for (position, list) in lists.enumerated() {
            upsertListRow(db, list, position: position)
        }
        sqlite3_exec(db, "DELETE FROM folders", nil, nil, nil)
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT INTO folders (name, position) VALUES (?, ?)",
                                 -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        for (position, name) in folders.enumerated() {
            sqlite3_bind_text(stmt, 1, name, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int64(stmt, 2, Int64(position))
            sqlite3_step(stmt)
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
        }
    }

    private func upsertListRow(_ db: OpaquePointer, _ list: MailingList, position: Int) {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT INTO lists (id, name, keywords, folder, position) VALUES (?, ?, ?, ?, ?) " +
                              "ON CONFLICT(id) DO UPDATE SET name = excluded.name, " +
                              "keywords = excluded.keywords, folder = excluded.folder, " +
                              "position = excluded.position",
                              -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, list.id.uuidString, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, list.name, -1, SQLITE_TRANSIENT)
        // Keywords join on "," — parseKeywords splits on it, so a keyword
        // can never itself contain one; round-trip is lossless.
        if list.keywords.isEmpty { sqlite3_bind_null(stmt, 3) }
        else { sqlite3_bind_text(stmt, 3, list.keywords.joined(separator: ","), -1, SQLITE_TRANSIENT) }
        if let folder = list.folder { sqlite3_bind_text(stmt, 4, folder, -1, SQLITE_TRANSIENT) }
        else { sqlite3_bind_null(stmt, 4) }
        sqlite3_bind_int64(stmt, 5, Int64(position))
        sqlite3_step(stmt)
    }

    private func replaceMembers(_ db: OpaquePointer, _ list: MailingList) {
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM members WHERE list_id = ?", -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, list.id.uuidString, -1, SQLITE_TRANSIENT)
            sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt); stmt = nil
        guard sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO members (list_id, address, name, position) " +
                                 "VALUES (?, ?, ?, ?)", -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        for (position, member) in list.members.enumerated() {
            sqlite3_bind_text(stmt, 1, list.id.uuidString, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, member.address, -1, SQLITE_TRANSIENT)
            if let name = member.name { sqlite3_bind_text(stmt, 3, name, -1, SQLITE_TRANSIENT) }
            else { sqlite3_bind_null(stmt, 3) }
            sqlite3_bind_int64(stmt, 4, Int64(position))
            sqlite3_step(stmt)
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
        }
    }

    func deleteList(_ id: UUID) {
        guard let db = ensureOpen() else { return }
        sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil)
        defer { sqlite3_exec(db, "COMMIT", nil, nil, nil) }
        for sql in ["DELETE FROM members WHERE list_id = ?", "DELETE FROM lists WHERE id = ?"] {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { continue }
            sqlite3_bind_text(stmt, 1, id.uuidString, -1, SQLITE_TRANSIENT)
            sqlite3_step(stmt)
            sqlite3_finalize(stmt)
        }
    }

    func loadAll() -> (lists: [MailingList], folders: [String]) {
        guard let db = ensureOpen() else { return ([], []) }
        var out: [MailingList] = []
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT id, name, keywords, folder FROM lists ORDER BY position, name",
                                 -1, &stmt, nil) == SQLITE_OK else { return ([], []) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let idText = sqlite3_column_text(stmt, 0),
               let id = UUID(uuidString: String(cString: idText)),
               let name = sqlite3_column_text(stmt, 1) {
                let keywords = sqlite3_column_text(stmt, 2)
                    .map { MailingList.parseKeywords(String(cString: $0)) } ?? []
                let folder = sqlite3_column_text(stmt, 3).map { String(cString: $0) }
                out.append(MailingList(id: id, name: String(cString: name), members: [],
                                       keywords: keywords, folder: folder))
            }
        }
        sqlite3_finalize(stmt); stmt = nil

        if sqlite3_prepare_v2(db, "SELECT list_id, address, name FROM members ORDER BY position",
                              -1, &stmt, nil) == SQLITE_OK {
            let byID = Dictionary(uniqueKeysWithValues: out.enumerated().map { ($0.element.id, $0.offset) })
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let idText = sqlite3_column_text(stmt, 0),
                      let id = UUID(uuidString: String(cString: idText)),
                      let index = byID[id],
                      let address = sqlite3_column_text(stmt, 1) else { continue }
                let name = sqlite3_column_text(stmt, 2).map { String(cString: $0) }
                out[index].members.append(EmailAddress(name: name, address: String(cString: address)))
            }
        }
        sqlite3_finalize(stmt); stmt = nil

        var folderNames: [String] = []
        if sqlite3_prepare_v2(db, "SELECT name FROM folders ORDER BY position",
                              -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let name = sqlite3_column_text(stmt, 0) { folderNames.append(String(cString: name)) }
            }
        }
        sqlite3_finalize(stmt)
        return (out, folderNames)
    }
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
