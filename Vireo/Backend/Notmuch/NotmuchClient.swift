import Foundation

/// Bridge to the `notmuch` CLI. Runs queries with `--format=json` and decodes
/// the results. All calls are async and run off the main thread (this is an
/// actor) — the UI never blocks on the index.
///
/// (Later we may link libnotmuch directly; the CLI is fine and fast for now.)
actor NotmuchClient {
    /// Resolved from the app bundle (Homebrew fallback in dev). See BundledTools.
    private var binary: String { BundledTools.path(for: "notmuch") }

    /// Which lane a call runs in. `.interactive` = a user is waiting on the
    /// result (reader show, list reload, triage reconcile) — takes right-of-way.
    /// `.background` = timers/sync/screening/probes — PARKS while any
    /// interactive call is in flight, so no background feature can ever sit in
    /// front of the UI. See DESIGN.md → "Interactive lane" (binding).
    enum Lane { case interactive, background }
    private let gate = InteractiveGate()

    /// `notmuch search` → thread summaries for the message list. Trashed mail
    /// (`tag:deleted`) is excluded everywhere, so a trashed thread disappears
    /// from every view without us touching the files on disk.
    /// Sort order for paged search — applied at the notmuch level so pages are
    /// globally ordered (client-side sorting can't order rows it hasn't loaded).
    enum SearchSort { case newestFirst, oldestFirst
        var flag: String { self == .newestFirst ? "newest-first" : "oldest-first" } }

    func search(_ query: NotmuchQuery, limit: Int? = nil, offset: Int? = nil,
                sort: SearchSort = .newestFirst,
                includeSnoozed: Bool = false,
                lane: Lane = .interactive) async throws -> [ThreadSummary] {
        var args = ["search", "--format=json", "--sort=\(sort.flag)"]
        if let offset, offset > 0 { args.append("--offset=\(offset)") }
        if let limit { args.append("--limit=\(limit)") }   // nil = no cap (whole mailbox)
        args.append(Self.excluding(query, includeSnoozed: includeSnoozed))
        let data = try await run(args, lane: lane)
        let threads = try decodeSearch(data)
        // Offset pages and oldest-first callers get notmuch's order verbatim.
        guard sort == .newestFirst, (offset ?? 0) == 0 else { return threads }
        return await datingUndated(threads, query: query, limit: limit,
                                   includeSnoozed: includeSnoozed, lane: lane)
    }

    /// Date mail that has no `Date:` header by its arrival, and pull such
    /// threads back into a capped window (see `UndatedMail`). The extra search
    /// runs only when the window is capped — an uncapped result already holds
    /// every matching thread — and never for a single-row fetch (`limit: 1`,
    /// the splice's per-thread re-read, which can't have cut anything off).
    private func datingUndated(_ threads: [ThreadSummary], query: NotmuchQuery, limit: Int?,
                               includeSnoozed: Bool, lane: Lane) async -> [ThreadSummary] {
        let capped = limit.map { $0 > 1 && threads.count >= $0 } ?? false
        var extras: [ThreadSummary] = []
        if capped {
            let undated = "(\(Self.excluding(query, includeSnoozed: includeSnoozed))) and \(UndatedMail.clause)"
            do {
                extras = try decodeSearch(try await run(["search", "--format=json", "--sort=newest-first", undated], lane: lane))
            } catch {
                DebugLog.warn("undated: search failed, capped window may miss undated mail: \(error)")
            }
        }
        let ids = (threads.filter { UndatedMail.isUndated($0.date) } + extras).map(\.topMessageID)
        guard !ids.isEmpty else { return threads }
        var arrivals: [String: Date] = [:]
        do {
            for pair in try await fileSets(forMessageIDs: ids, lane: lane, excludeHidden: false) {
                if let date = UndatedMail.arrivalDate(files: pair.files) { arrivals[pair.id] = date }
            }
        } catch {
            DebugLog.warn("undated: file lookup failed for \(ids.count) message(s): \(error)")
        }
        return UndatedMail.merging(window: threads, extras: extras, arrivals: arrivals, capped: capped)
    }

    /// Wrap a query with the standard exclusions: trashed mail is never shown;
    /// spam and snoozed mail are hidden EXCEPT when the query explicitly names
    /// their tag (the Spam / Snoozed views), so `tag:spam` / `tag:snoozed`
    /// still work there.
    ///
    /// `includeSnoozed` lifts the snoozed exclusion regardless of the query text —
    /// the Gmail model: snoozed mail is out of sight while BROWSING (inbox,
    /// folders, nests, badges), but a DELIBERATE search finds it. The caller is
    /// the one who knows the user's intent, so it's a flag, not query sniffing.
    /// Stamped by `notmuch new` (new.tags) on messages genuinely NEW to the
    /// store, consumed by the arrival tick (workflow windows + nest banners),
    /// stripped once the tick's consumers have run. Exists because "message
    /// received" was implemented as "lastmod moved" — and any mass retag
    /// (the v4 re-screen heal: 90k messages) then impersonated a mass
    /// arrival, firing notify pipelines over weeks-old mail (2026-08-04).
    nonisolated static let freshTag = "vireo::fresh"

    nonisolated static func excluding(_ query: NotmuchQuery, includeSnoozed: Bool = false) -> String {
        let base = query.string
        // Naming a tag EXACTLY opts the view into it (same contract as notmuch's
        // own exclude_tags): the Spam smart mailbox names tag:spam, and a
        // Spam/Trash FOLDER view names both via folderContents — its contents
        // are, by definition, the tagged messages this would otherwise strip.
        var q = "(\(base))"
        let mentionsDeleted = base.range(of: "tag:deleted(?![\\w-])", options: .regularExpression) != nil
        if !mentionsDeleted { q += " and not tag:deleted" }
        // Only treat an EXACT `tag:spam` (not `tag:spam-checked`) as the Spam view
        // opting into spam; otherwise hide it.
        let mentionsSpam = base.range(of: "tag:spam(?![\\w-])", options: .regularExpression) != nil
        if !mentionsSpam { q += " and not tag:spam" }
        // Snoozed mail is out of sight everywhere but the Snoozed mailbox until
        // its wake restores it.
        let mentionsSnoozed = base.range(of: "tag:snoozed(?![\\w-])", options: .regularExpression) != nil
        if !mentionsSnoozed && !includeSnoozed { q += " and not tag:snoozed" }
        // Fallen (BACKUPS.md §2.2): a vault-only message is tagged
        // `vireo::fallen` and must vanish from All Mail/badges/counts
        // everywhere EXCEPT the Fallen nest's own query, which names the
        // tag explicitly — same opt-in contract as spam/deleted/snoozed above.
        let mentionsFallen = base.range(of: "tag:vireo::fallen(?![\\w-])", options: .regularExpression) != nil
        if !mentionsFallen { q += " and not tag:vireo::fallen" }
        // Legacy Fallen tag (0.0.52 shipped it as `vireo::purgatory`): keep it
        // excluded too, so mail in a not-yet-migrated store can't flash into
        // the inbox between launch and the first reconcile's retag pass
        // (FallenEngine.migrateLegacyTag). Safe to remove once no pre-0.0.53
        // stores remain in the wild.
        if base.range(of: "tag:vireo::purgatory(?![\\w-])", options: .regularExpression) == nil {
            q += " and not tag:vireo::purgatory"
        }
        return q
    }

    /// A safe `id:` query term for a BARE message-id. notmuch/Xapian needs ids
    /// with special characters (embedded quotes, etc.) wrapped in double quotes
    /// with any internal quote doubled — e.g. `a."b"@c` → `id:"a.""b""@c"`.
    /// Quoting a plain id is harmless, so we always quote. This is the inverse of
    /// what `decodeSearch` unwraps, and the ONE place an id becomes a query — so a
    /// bare message-id (from `show`'s JSON, a maildir header, a verdict key) always
    /// round-trips correctly regardless of its characters.
    nonisolated static func idTerm(_ messageID: String) -> String {
        "id:\"\(messageID.replacingOccurrences(of: "\"", with: "\"\""))\""
    }

    /// A `files`/`show` selector for one message that finds it regardless of trash
    /// or spam status. A bare `id:` term is still subject to notmuch's default
    /// `deleted`/`spam` exclusion (`files()` "is also subject to this" — see
    /// HANDOFF.md), so this names both tags in an always-true clause, the same
    /// trick `strandedTrashSelector` uses for the spam direction: naming a tag
    /// lifts its exclusion without narrowing the match. Used by "View Raw Source",
    /// which must work on a trashed or spam message, not just what's visible.
    nonisolated static func unexcludedSelector(forMessageID messageID: String) -> String {
        "(\(idTerm(messageID))) and (tag:deleted or not tag:deleted) and (tag:spam or not tag:spam)"
    }

    /// Apply tag changes to every message matching `query` (a `thread:…` or
    /// `id:…` selector). This is Vireo's one write path into the index —
    /// read/unread, flag, archive, and trash are all just tag edits:
    /// `notmuch tag +flagged -unread -- <query>`.
    ///
    /// Serialized through the write gate (so it queues behind the sync's
    /// `notmuch new` instead of instantly failing on the single-writer lock) and
    /// retried on residual lock errors from writers outside the app. A silently
    /// dropped tag write IS a lost user action — this must not fail quietly.
    func tag(add: [String] = [], remove: [String] = [], matching query: String,
             lane: Lane = .interactive) async throws {
        guard !add.isEmpty || !remove.isEmpty else { return }
        let ops = add.map { "+\($0)" } + remove.map { "-\($0)" }
        // Background writes park BEFORE taking the write gate, so a screening /
        // retag tag-storm yields to a user mid-triage. Once the gate is HELD the
        // run must not park again: parking while holding the mutex would make
        // the user's own tag writes queue behind a background one for as long
        // as interactive reads keep arriving.
        //
        // …but it must not RUN as interactive either (it did until 0.0.86):
        // that marks the interactive gate busy, so every background READ parks
        // behind the write. A 22-second bulk stranger rescreen at launch held
        // the new-mail splice's row fetches for its whole run — the sidebar's
        // (interactive) counts showed new mail ~20s before the list did
        // (field log 2026-10-05). So a held background write keeps its lane
        // and simply skips the park (`heldWriteRun`).
        if case .background = lane { await gate.waitUntilInteractiveIdle() }
        let held = Self.heldWriteRun(for: lane)
        try await NotmuchWriteGate.shared.withLock {
            var attempt = 0
            while true {
                do {
                    _ = try await self.run(["tag"] + ops + ["--", query], lane: held.lane, parks: held.parks)
                    return
                } catch let error as NotmuchError where Self.isLockError(error) && attempt < 6 {
                    attempt += 1
                    DebugLog.log("notmuch tag: write lock busy, retry \(attempt)")
                    try? await Task.sleep(nanoseconds: UInt64(attempt) * 300_000_000)   // 0.3s…1.8s, ~6s total
                }
            }
        }
    }

    /// How a tag write runs once it holds the write gate: in its caller's lane
    /// (a background write must not mark the interactive gate busy and park
    /// every background read), and never parking (it holds the mutex).
    nonisolated static func heldWriteRun(for lane: Lane) -> (lane: Lane, parks: Bool) {
        (lane, false)
    }

    /// notmuch's single-writer lock error ("Unable to acquire database write
    /// lock" / "database is locked", wording varies by version).
    private static func isLockError(_ error: NotmuchError) -> Bool {
        guard case .nonZeroExit(_, _, let stderr) = error else { return false }
        return stderr.lowercased().contains("lock")
    }

    /// notmuch couldn't open a file it has indexed — its stored path is stale (a Maildir
    /// flag change or a Sent-append renamed the file and `notmuch new` hasn't reconciled).
    private static func isMissingFileError(_ error: NotmuchError) -> Bool {
        guard case .nonZeroExit(_, _, let stderr) = error else { return false }
        let s = stderr.lowercased()
        return s.contains("error opening") || s.contains("no such file") || s.contains("failed to open")
    }

    /// Whatever the process wrote to stdout before failing (valid partial JSON, for `show`).
    private static func stdout(of error: NotmuchError) -> Data {
        guard case .nonZeroExit(_, let out, _) = error else { return Data() }
        return out
    }

    /// Clear `unread` across the WHOLE thread containing `messageID` (opening a thread
    /// marks all of it read). One tag write via the `thread:{…}` subquery — no separate
    /// search/count pass (the reader already cleared the dot optimistically, so there's
    /// nothing to gate on). Idempotent: re-marking an already-read thread is a no-op.
    func markThreadRead(messageID: String) async throws {
        try await tag(remove: ["unread"], matching: "thread:{\(Self.idTerm(messageID))}")
    }

    /// What `count` tallies: individual messages, or THREADS containing a
    /// match. Unread badges count threads — the list shows conversations, so a
    /// badge saying 49 over 12 visible rows (one sender's 5 unread receipts =
    /// 5) read as a bug.
    enum CountOutput: String { case messages, threads }

    /// `notmuch count` → number of (non-trashed) matches for a query. Fast
    /// (just a number), used for the list footer's total and every unread badge.
    func count(_ query: NotmuchQuery, output: CountOutput = .messages,
               includeSnoozed: Bool = false, lane: Lane = .interactive) async throws -> Int {
        // Cancellable: counts back live UI (suggestion rows, badges) whose tasks
        // are cancelled on every keystroke — without terminate-on-cancel, each
        // abandoned pass left a notmuch process churning the index to compute a
        // number nobody would read (typing after `from:` stacked dozens).
        let data = try await run(["count", "--output=\(output.rawValue)",
                                  Self.excluding(query, includeSnoozed: includeSnoozed)],
                                 cancellable: true, lane: lane)
        return Int(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
    }

    /// `notmuch address` → deduped correspondents for the contacts index.
    /// A whole-store pass costs tens of seconds on a big index — periodic
    /// indexing callers (the contact scans) MUST pass `lane: .background`, or
    /// the InteractiveGate stays busy for the whole pass and every background-
    /// lane read (e.g. the list reload's sent-dates query) parks behind it —
    /// the 2026-07-12 "rows missing summaries/badges for ~2 min at launch" stall.
    func addresses(_ query: NotmuchQuery = .anyOf([]),
                   lane: Lane = .interactive) async throws -> [EmailAddress] {
        let q = query.string.isEmpty ? "*" : query.string
        let data = try await run(["address", "--format=json",
                                  "--output=sender", "--output=recipients", q],
                                 lane: lane)
        return try decodeAddresses(data)
    }

    /// Every tag in the database — feeds the search autocomplete's tag suggestions.
    /// Milliseconds even on a big index (Xapian keeps the tag list directly).
    func allTags() async throws -> [String] {
        let data = try await run(["search", "--output=tags", "--format=json", "*"])
        return try JSONDecoder().decode([String].self, from: data)
    }

    /// The recipients of mail matching `query` — scoped to mail *you* sent, this is the
    /// set of people you actually correspond with, used to rank To: autocomplete.
    ///
    /// An EMPTY query returns [] — never "*". The old fallback widened an
    /// unprimed sentQuery (accounts not loaded yet at a launch-time contact
    /// scan) to the WHOLE STORE, marking every To/Cc address in the mailbox
    /// "someone you've emailed" (~20k), which poisoned derived trust, the spam
    /// filter, and the is:human screening in one stroke (field find
    /// 2026-08-03: 19,944 of 29,121 cached contacts stamped seenCount 100).
    func recipients(of query: NotmuchQuery,
                    lane: Lane = .interactive) async throws -> [EmailAddress] {
        guard !query.string.isEmpty else { return [] }
        let data = try await run(["address", "--format=json", "--output=recipients", query.string],
                                 lane: lane)
        return try decodeAddresses(data)
    }

    /// How many of the messages matching `query` each recipient is on, keyed
    /// by lowercased address. Scoped to mail you sent this is "how often you
    /// write to them" — what orders To: autocomplete among your
    /// correspondents. Same empty-query rule as `recipients(of:)`.
    func recipientCounts(of query: NotmuchQuery,
                         lane: Lane = .interactive) async throws -> [String: Int] {
        guard !query.string.isEmpty else { return [:] }
        let data = try await run(["address", "--format=json", "--output=recipients",
                                  "--output=count", query.string], lane: lane)
        return try Self.recipientCounts(fromAddressJSON: data)
    }

    /// notmuch counts each distinct name/address pairing on its own row; a
    /// person is the sum over their address.
    static func recipientCounts(fromAddressJSON data: Data) throws -> [String: Int] {
        struct Row: Decodable { let address: String; let count: Int? }
        return try JSONDecoder().decode([Row].self, from: data)
            .reduce(into: [:]) { $0[$1.address.lowercased(), default: 0] += max($1.count ?? 1, 1) }
    }

    /// Raw RFC822 for a single message (used by the "Original" reader path).
    func raw(messageID: String) async throws -> Data {
        try await run(["show", "--format=raw", Self.idTerm(messageID)])
    }

    /// The database's lastmod state (`notmuch count --lastmod`): `uuid` names this
    /// incarnation of the index (revisions only compare within one), `revision` is
    /// the last committed change. Powers the list's incremental new-mail splice.
    struct DatabaseRevision: Equatable {
        let uuid: String
        let revision: Int
    }

    /// nil when the output doesn't parse (ancient notmuch, empty DB error).
    /// Always background: this is a splice probe, never user-awaited.
    func databaseRevision() async throws -> DatabaseRevision? {
        Self.parseLastmod(String(decoding: try await run(["count", "--lastmod"], lane: .background), as: UTF8.self))
    }

    /// "<count>\t<uuid>\t<lastmod>" → the DB revision. Pure for tests.
    static func parseLastmod(_ output: String) -> DatabaseRevision? {
        let parts = output.split(whereSeparator: { $0 == "\t" || $0 == " " || $0.isNewline })
        guard parts.count >= 3, let rev = Int(parts[2]) else { return nil }
        return DatabaseRevision(uuid: String(parts[1]), revision: rev)
    }

    /// Thread ids with a message change inside the revision window — INCLUDING
    /// excluded (spam/deleted) messages, so a thread that just left a view is
    /// still reported and the splice can remove its row. Ask for limit+1 and
    /// treat a full result as "window too big → do a full re-query instead".
    func changedThreadIDs(from: Int, limit: Int) async throws -> [String] {
        let data = try await run(["search", "--output=threads", "--format=text",
                                  "--exclude=false", "--limit=\(limit)",
                                  Self.changedSinceTerm(from: from)], lane: .background)
        return Self.parseThreadIDs(String(decoding: data, as: UTF8.self))
    }

    /// Open-ended on purpose. A message's lastmod is its LATEST revision, so a
    /// bounded `from..to` stops matching a message the moment anything retags it
    /// past `to` — and the screen, workflow and assistant passes retag a new
    /// arrival right after the tick that announces it. Bounded by the revision
    /// probe, the arrival fell out of its own window, the window advanced, and its
    /// row waited for the NEXT arrival's tick (field case 2026-11-06). A change past
    /// the probe is simply seen twice; re-fetching a row is idempotent.
    private nonisolated static func changedSinceTerm(from: Int) -> String { "lastmod:\(from).." }

    /// Thread ids whose mail lives in one folder — the cheap half of the label
    /// index (0.0.74). `--output=threads --format=text` is the lightest thing
    /// notmuch can answer: Xapian term lookup, no JSON, no per-message work.
    ///
    /// `--exclude=false` on purpose: a labelled message that is ALSO in Spam or
    /// Trash still carries the label, and the list row should say so rather
    /// than silently losing its pill because of a tag the view never mentions.
    func threadIDs(matching selector: String, lane: Lane = .background) async throws -> [String] {
        let data = try await run(["search", "--output=threads", "--format=text",
                                  "--exclude=false", selector], lane: lane)
        return Self.parseThreadIDs(String(decoding: data, as: UTF8.self))
    }

    /// Message-ids with a change inside the revision window — INCLUDING
    /// excluded (spam/deleted/fallen) messages, at MESSAGE granularity
    /// (`changedThreadIDs` above is thread-level). This is the Fallen
    /// reconcile's candidate sweep (BACKUPS-IMPL.md Stage 2 log): `Expunge
    /// Near` removing a message's last non-vault file rewrites that message's
    /// file list in the index, which bumps its lastmod exactly like a tag
    /// write does — so this is the cheap, correct way to find "what changed
    /// since last pass" without scanning every id in the store.
    func changedMessageIDs(from: Int, to: Int, lane: Lane = .background) async throws -> [String] {
        let data = try await run(["search", "--output=messages", "--format=json",
                                  "--exclude=false", "lastmod:\(from)..\(to)"], lane: lane)
        return try JSONDecoder().decode([String].self, from: data)
    }

    /// Message-ids matching `selector`, with `search.exclude_tags` LIFTED — the
    /// config excludes `deleted`/`spam`, so any query whose whole point is to
    /// enumerate condemned mail (the Fallen reconcile's Trash/Spam snapshot)
    /// must opt out or silently see a partial folder.
    /// `limit` caps one page (a chunked bulk write walks the set page by page).
    func unexcludedMessageIDs(matching selector: String, limit: Int? = nil,
                              lane: Lane = .background) async throws -> [String] {
        var args = ["search", "--output=messages", "--format=json", "--exclude=false"]
        if let limit { args.append("--limit=\(limit)") }
        let data = try await run(args + [selector], lane: lane)
        return try JSONDecoder().decode([String].self, from: data)
    }

    /// "thread:<id>" lines → bare ids. Pure for tests.
    static func parseThreadIDs(_ output: String) -> [String] {
        output.split(whereSeparator: \.isNewline).compactMap { line in
            let s = String(line)
            guard s.hasPrefix("thread:") else { return nil }
            return String(s.dropFirst("thread:".count))
        }
    }

    /// Maildir file paths for messages matching a selector — used to find each
    /// message's IMAP folder + UID (encoded in the filename) for IMAP moves.
    func files(matching selector: String, limit: Int? = nil,
               lane: Lane = .interactive) async throws -> [String] {
        var args = ["search", "--output=files", "--format=text"]
        if let limit { args += ["--sort=newest-first", "--limit=\(limit)"] }
        args.append(selector)
        let data = try await run(args, lane: lane)
        return String(decoding: data, as: UTF8.self)
            .split(whereSeparator: \.isNewline)
            .map(String.init)
            .filter { !$0.isEmpty }
    }

    /// Canonical notmuch message-ids matching a selector, newest first. These are
    /// the ids the index actually keys on — when a file's Message-ID header is
    /// missing or malformed, notmuch substitutes its own (synthetic) id, so an id
    /// parsed from the raw header can silently no-op in `tag`. Ids from here
    /// always round-trip.
    func messageIDs(matching selector: String, limit: Int? = nil,
                    lane: Lane = .interactive) async throws -> [String] {
        var args = ["search", "--output=messages", "--format=json", "--sort=newest-first"]
        if let limit { args.append("--limit=\(limit)") }
        args.append(selector)
        let data = try await run(args, lane: lane)
        return try JSONDecoder().decode([String].self, from: data)
    }

    /// One backing maildir file per message, keyed by the CANONICAL id — the
    /// pairing `--output=files` can't provide (it emits paths with no ids).
    /// `--body=false` keeps this cheap: headers only, no body parse.
    func firstFiles(forMessageIDs ids: [String],
                    lane: Lane = .interactive) async throws -> [(id: String, file: String)] {
        try await fileSets(forMessageIDs: ids, lane: lane).compactMap { pair in
            pair.files.first.map { (id: pair.id, file: $0) }
        }
    }

    /// EVERY backing file per message, keyed by the canonical id — the all-files
    /// companion to `firstFiles`, and what `firstFiles` is built on. The
    /// Fallen restore needs the full set rather than the first: a message can
    /// hold a vault file AND a live one at once, and "is any of these outside the
    /// Vault root" is exactly the question that decides whether it still needs
    /// restoring (`FallenEngine.restoreChunk`). One subprocess per 200 ids,
    /// not one per message — the difference between a minute and an afternoon on
    /// a DR-scale restore.
    func fileSets(forMessageIDs ids: [String],
                  lane: Lane = .interactive,
                  excludeHidden: Bool = true) async throws -> [(id: String, files: [String])] {
        var pairs: [(id: String, files: [String])] = []
        for start in stride(from: 0, to: ids.count, by: 200) {
            let batch = ids[start..<min(start + 200, ids.count)]
            let sel = "(" + batch.map { Self.idTerm($0) }.joined(separator: " or ") + ")"
            // excludeHidden: false lifts search.exclude_tags — REQUIRED when the
            // caller's population lives behind them (deleted/spam-tagged vault
            // mail: with excludes on, `show` omits those messages entirely and
            // the caller misreads them as zero-file — the 0.0.55 retention-
            // sweep review find).
            var args = ["show", "--format=json", "--body=false", "--entire-thread=false"]
            if !excludeHidden { args.append("--exclude=false") }
            let data = try await run(args + [sel], lane: lane)
            let forest = try JSONSerialization.jsonObject(with: data)
            for msg in Self.allMessages(forest) {
                guard let id = msg["id"] as? String else { continue }
                let files = Self.filenames(msg["filename"])
                guard !files.isEmpty else { continue }
                pairs.append((id: id, files: files))
            }
        }
        return pairs
    }

    /// Decoded bytes of one attachment part (`--part=N --format=raw` yields the
    /// part already base64/qp-decoded).
    func attachmentData(messageID id: String, partID: Int) async throws -> Data {
        try await run(["show", "--format=raw", "--part=\(partID)", Self.idTerm(id)])
    }

    /// `notmuch show` → one fully-parsed message (structured headers + best body)
    /// for the reader. `--include-html` inlines the HTML part's content.
    func show(messageID: String, lane: Lane = .interactive) async throws -> ParsedMessage {
        let data = try await run(["show", "--format=json", "--include-html",
                                  "--entire-thread=false", Self.idTerm(messageID)], lane: lane)
        let parsed = try parseShow(data, fallbackID: messageID)
        return await enrich(parsed, lane: lane)
    }

    // MARK: - Header enrichment (Cc backfill + List-Unsubscribe)

    /// notmuch's JSON `show` omits `Cc` and the `List-Unsubscribe` headers. One raw
    /// header fetch per message (cached) backfills Cc (for reply-all / the metadata
    /// bar) AND parses the unsubscribe headers (for the Unsubscribe button).
    ///
    /// The fetch is a bounded head-read of the message's own maildir file (the
    /// parsed message carries `filenames`) — the old `show --format=raw --part=0`
    /// subprocess PER MESSAGE made every thread open an N+1 (a 30-message thread
    /// spawned ~31 processes). The subprocess survives only as the stale-index
    /// fallback: when no listed file exists on disk (a flag-rename moved it),
    /// notmuch's DB still knows the live name.
    private var headerCache: [String: [String: String]] = [:]
    /// Insertion order for the cache cap below (oldest first).
    private var headerCacheOrder: [String] = []
    /// Per-session cap: header maps are tiny, but an unbounded dictionary grows
    /// for the life of the process. On overflow the oldest ~25% are dropped.
    private static let headerCacheLimit = 2048
    /// The RFC822 header block virtually always fits well under this.
    private static let headerReadLimit = 64 * 1024

    private func enrich(_ m: ParsedMessage, lane: Lane) async -> ParsedMessage {
        guard let headers = await rawHeaders(messageID: m.id, filenames: m.filenames, lane: lane) else { return m }
        return Self.applying(headers: headers, to: m)
    }

    /// Backfill Cc (when `show`'s JSON gave none), the envelope recipient
    /// (`Delivered-To` — reply-from-identity matching needs it; the header
    /// block keeps the FIRST occurrence, which is the final delivery hop), and
    /// attach the unsubscribe headers from a raw header map. Pure for tests.
    static func applying(headers: [String: String], to m: ParsedMessage) -> ParsedMessage {
        var out = m
        if out.cc.isEmpty {
            let cc = EmailAddress.parseList(headers["cc"])
            if !cc.isEmpty { out = out.with(cc: cc) }
        }
        // No `Date:` header → notmuch says 1970; show when it arrived instead.
        if UndatedMail.isUndated(out.date), let arrival = UndatedMail.arrivalDate(headers: headers) {
            out.date = arrival
        }
        out.deliveredTo = EmailAddress.parseList(headers["delivered-to"])
        out.unsubscribe = UnsubscribeInfo(listUnsubscribe: headers["list-unsubscribe"],
                                          post: headers["list-unsubscribe-post"])
        return out
    }

    private func rawHeaders(messageID: String, filenames: [String], lane: Lane) async -> [String: String]? {
        if let cached = headerCache[messageID] { return cached }
        // Direct head-read of the first backing file that still exists — the same
        // raw RFC822 head `show --format=raw` returned, no subprocess.
        if let path = filenames.first(where: { FileManager.default.fileExists(atPath: $0) }),
           let head = MaildirMessage.headData(atPath: path, limit: Self.headerReadLimit) {
            let headers = Self.headerBlock(head)
            cacheHeaders(headers, for: messageID)
            return headers
        }
        // Stale-index fallback: no file on disk (or unreadable) — notmuch may
        // still resolve the message's live file.
        guard let data = try? await run(["show", "--format=raw", "--part=0", Self.idTerm(messageID)], lane: lane) else { return nil }
        let headers = Self.headerBlock(data)
        cacheHeaders(headers, for: messageID)
        return headers
    }

    /// Insert into `headerCache` under the size cap: past the limit, evict the
    /// oldest ~25% (simplest correct eviction for a per-session cache).
    private func cacheHeaders(_ headers: [String: String], for messageID: String) {
        if headerCache[messageID] == nil { headerCacheOrder.append(messageID) }
        headerCache[messageID] = headers
        guard headerCache.count > Self.headerCacheLimit else { return }
        let evictCount = Self.headerCacheLimit / 4
        for key in headerCacheOrder.prefix(evictCount) { headerCache[key] = nil }
        headerCacheOrder.removeFirst(min(evictCount, headerCacheOrder.count))
    }

    /// Parse a raw RFC822 header block (up to the first blank line) into a
    /// lowercased-key map, unfolding continuation lines. First value wins.
    static func headerBlock(_ data: Data) -> [String: String] {
        let text = String(decoding: data, as: UTF8.self)
        let head: Substring
        if let r = text.range(of: "\r\n\r\n") { head = text[..<r.lowerBound] }
        else if let r = text.range(of: "\n\n") { head = text[..<r.lowerBound] }
        else { head = Substring(text) }

        var lines: [String] = []
        for rawLine in head.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.hasSuffix("\r") ? String(rawLine.dropLast()) : String(rawLine)
            if let f = line.first, (f == " " || f == "\t"), !lines.isEmpty {
                lines[lines.count - 1] += " " + line.trimmingCharacters(in: .whitespaces)
            } else {
                lines.append(line)
            }
        }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if headers[key] == nil { headers[key] = value }
        }
        return headers
    }

    /// In-memory cache of parsed threads, keyed by the message id used to open
    /// them. Bodies are immutable, so a thread only goes stale when sync brings
    /// new mail — `clearThreadCache()` wipes it on every refresh. This is what
    /// makes re-opening (and prefetched) messages render instantly.
    private var threadCache: [String: [ParsedMessage]] = [:]

    /// Every message in the thread containing `messageID`, oldest → newest, for
    /// the conversation view. `--entire-thread=true` pulls the whole reply chain.
    /// Served from `threadCache` on a hit (no child process at all).
    /// `lane` threads through to the subprocess calls: the reader's own open is
    /// `.interactive` (default); the prefetch warmer passes `.background`.
    func showThread(messageID: String, lane: Lane = .interactive) async throws -> [ParsedMessage] {
        if let cached = threadCache[messageID] { return cached }
        do {
            // Bare id first (the common case, cheapest query). A spam/trash
            // message is INVISIBLE to it — notmuch's exclude_tags apply to
            // `show` too — which blanked the reader on exactly the rows the
            // Spam/Trash folder views list (2026-07-14). An empty result
            // retries with the excluded tags named (the View Raw Source
            // trick), so the reader opens whatever the list shows.
            var messages = try await parseThread(run(Self.showArgs(Self.idTerm(messageID)), lane: lane),
                                                 fallbackID: messageID, lane: lane)
            if messages.isEmpty {
                messages = try await parseThread(
                    run(Self.showArgs(Self.unexcludedSelector(forMessageID: messageID)), lane: lane),
                    fallbackID: messageID, lane: lane)
            }
            threadCache[messageID] = messages          // cache only COMPLETE results
            return messages
        } catch let error as NotmuchError where Self.isMissingFileError(error) {
            // A message file was renamed/moved out from under the index (a Maildir flag
            // change or a Sent-append does this), so `notmuch show` exits non-zero — which
            // used to blank the whole thread. `show` still emitted JSON for the files it
            // COULD open: parse THAT as the partial thread and signal the caller to reconcile
            // (via the app's indexer) and retry. We deliberately do NOT run our own
            // `notmuch new` here — that consumes the sync's one-shot change detection and
            // would silently drop unrelated new mail. Not cached: a reconcile+reopen retries.
            let partial = (try? await parseThread(Self.stdout(of: error), fallbackID: messageID, lane: lane)) ?? []
            throw ShowError.staleIndex(partial: partial)
        }
    }

    /// The `notmuch show` invocation for a thread selector (JSON + HTML bodies +
    /// the whole reply chain).
    private static func showArgs(_ selector: String) -> [String] {
        ["show", "--format=json", "--include-html", "--entire-thread=true", selector]
    }

    /// Parse a `notmuch show --format=json` forest into enriched, date-sorted messages.
    private func parseThread(_ data: Data, fallbackID: String, lane: Lane) async throws -> [ParsedMessage] {
        let forest = try JSONSerialization.jsonObject(with: data)
        let all = Self.allMessages(forest).map { Self.parse(messageDict: $0, fallbackID: fallbackID) }
            .sorted { $0.date < $1.date }
        // Expunge-pending ghosts (every file T-flagged, e.g. a superseded draft copy) must
        // not render as thread messages — notmuch dedup would show the STALE file's content
        // as if it were live mail. Keep them only if they're all the thread has (a
        // directly-opened trashed message still needs a body).
        let live = all.filter { !$0.isTrashed }
        let parsed = live.isEmpty ? all : live
        var messages: [ParsedMessage] = []
        for m in parsed { messages.append(await enrich(m, lane: lane)) }   // backfill Cc + unsubscribe per message
        return messages
    }

    /// Warm the cache for a message without surfacing errors — used to prefetch
    /// the top of the list so the first click is instant. No-op on a cache hit.
    func prefetchThread(messageID: String) async {
        guard threadCache[messageID] == nil else { return }
        // Background per ARCHITECTURE.md rule 2 — no user gesture: prefetch fires
        // post-reload to warm ~20 threads and must never park a real click's read.
        _ = try? await showThread(messageID: messageID, lane: .background)
    }

    /// Drop all cached threads. Called after a sync, since new mail can add
    /// messages to an existing thread.
    func clearThreadCache() { threadCache.removeAll() }

    // MARK: - Decoding (shapes verified against notmuch 0.40 output)

    private struct RawThread: Decodable {
        let thread: String
        let timestamp: TimeInterval
        let date_relative: String
        let matched: Int
        let total: Int
        let authors: String
        let subject: String
        let query: [String?]    // ["id:<msgid>", null] — first is the matched message
        let tags: [String]
    }

    private func decodeSearch(_ data: Data) throws -> [ThreadSummary] {
        try JSONDecoder().decode([RawThread].self, from: data).compactMap { t in
            // query[0] is the matched-messages query — a SPACE-separated list of
            // "id:…" when several messages in the thread match. Take just the
            // first token, else the id is malformed (breaks open + mark-read).
            guard let matched = t.query.compactMap({ $0 }).first,
                  let firstToken = matched.split(separator: " ").first else { return nil }
            let token = firstToken.hasPrefix("id:") ? firstToken.dropFirst(3) : firstToken
            // notmuch query-quotes ids with special chars: `id:"a.""b""@c"` (wrapped
            // in quotes, internal quotes doubled). Unwrap to the BARE message-id so it
            // equals what `show` reports (msg["id"]) and what verdicts/tags are keyed
            // by — otherwise the inline badge and every id-keyed lookup silently miss.
            // `idTerm(_:)` re-quotes it on the way back into a query.
            let bareID: String
            if token.hasPrefix("\"") && token.hasSuffix("\"") && token.count >= 2 {
                bareID = token.dropFirst().dropLast().replacingOccurrences(of: "\"\"", with: "\"")
            } else {
                bareID = String(token)
            }
            return ThreadSummary(
                threadID: t.thread,
                topMessageID: bareID,
                // notmuch separates query-MATCHED from unmatched authors with "|"
                // ("Marsha Blum| Matt Blum" — e.g. your own reply in the thread).
                // A display string wants one comma-joined list; the distinction
                // means nothing to the row. (Same cleanup ReminderStore does for
                // banner text.)
                authors: ReminderStore.cleanSender(t.authors),
                subject: t.subject,
                date: Date(timeIntervalSince1970: t.timestamp),
                dateRelative: t.date_relative,
                tags: t.tags,
                matched: t.matched,
                total: t.total
            )
        }
    }

    private struct RawAddress: Decodable {
        let name: String?
        let address: String
    }

    private func decodeAddresses(_ data: Data) throws -> [EmailAddress] {
        try JSONDecoder().decode([RawAddress].self, from: data).map {
            EmailAddress(name: ($0.name?.isEmpty ?? true) ? nil : $0.name, address: $0.address)
        }
    }

    enum ShowError: Error {
        case noMessage
        /// `notmuch show` couldn't open a file (stale index path). `partial` is whatever it
        /// DID emit — the caller reconciles via the app's indexer and retries, and falls back
        /// to this partial if the file is truly gone. See ReaderView.load / AppState.reconcileIndex.
        case staleIndex(partial: [ParsedMessage])
    }

    /// `notmuch show --format=json` is a nested forest of `[message, [replies]]`
    /// tuples mixing dicts and arrays — irregular enough that a manual walk is
    /// clearer and sturdier than Codable.
    private func parseShow(_ data: Data, fallbackID: String) throws -> ParsedMessage {
        let forest = try JSONSerialization.jsonObject(with: data)
        guard let msg = Self.firstMessage(forest) else { throw ShowError.noMessage }
        return Self.parse(messageDict: msg, fallbackID: fallbackID)
    }

    /// Build a `ParsedMessage` from one notmuch message dict.
    private static func parse(messageDict msg: [String: Any], fallbackID: String) -> ParsedMessage {
        let headers = msg["headers"] as? [String: Any] ?? [:]
        let (body, isHTML) = bestBody(msg["body"] as? [Any] ?? []) ?? ("", false)
        let ts = msg["timestamp"] as? TimeInterval ?? 0
        var parsed = ParsedMessage(
            id: msg["id"] as? String ?? fallbackID,
            from: EmailAddress.parse(headers["From"] as? String ?? ""),
            to: EmailAddress.parseList(headers["To"] as? String),
            cc: EmailAddress.parseList(headers["Cc"] as? String),
            subject: headers["Subject"] as? String ?? "",
            date: Date(timeIntervalSince1970: ts),
            tags: msg["tags"] as? [String] ?? [],
            body: body,
            isHTML: isHTML,
            attachments: attachments(from: msg["body"] as? [Any] ?? []),
            inlineParts: inlineParts(from: msg["body"] as? [Any] ?? []),
            filenames: filenames(msg["filename"])
        )
        parsed.calendarPart = calendarPart(from: msg["body"] as? [Any] ?? [])
        parsed.orphanImageParts = orphanImageParts(from: msg["body"] as? [Any] ?? [])
        parsed.embeddedMessageParts = embeddedMessageParts(from: msg["body"] as? [Any] ?? [])
        return parsed
    }

    /// `message/rfc822` parts (and `.eml`-named leaves) — forwards attached as
    /// whole messages, which the reader renders inline as forward cards
    /// (0.0.70 E5). Never descends INTO an rfc822 part: its contents belong to
    /// the embedded message. Internal as a pure test pin.
    static func embeddedMessageParts(from parts: [Any]) -> [ParsedMessage.EmbeddedMessagePart] {
        var result: [ParsedMessage.EmbeddedMessagePart] = []
        func walk(_ ps: [Any]) {
            for case let p as [String: Any] in ps {
                let ct = (p["content-type"] as? String ?? "").lowercased()
                let filename = (p["filename"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                if ct == "message/rfc822"
                    || (filename?.lowercased().hasSuffix(".eml") ?? false) {
                    if let partID = p["id"] as? Int {
                        result.append(ParsedMessage.EmbeddedMessagePart(partID: partID,
                                                                        filename: filename))
                    }
                    continue
                }
                if let sub = p["content"] as? [Any] { walk(sub) }   // multipart container
            }
        }
        walk(parts)
        return result
    }

    /// The message's calendar part (an invite): the first leaf whose
    /// content-type is `text/calendar`/`application/ics`, or whose filename
    /// ends in `.ics`. Inline ICS text rides along when notmuch emitted it in
    /// the show JSON (it does for text/* leaves); binary `application/ics`
    /// parts leave `inline` nil and are fetched by part id on demand.
    /// Internal (not private) as a pure test pin.
    static func calendarPart(from parts: [Any]) -> ParsedMessage.CalendarPart? {
        for case let p as [String: Any] in parts {
            if let sub = p["content"] as? [Any] {                    // multipart container
                if let found = calendarPart(from: sub) { return found }
                continue
            }
            let ct = (p["content-type"] as? String ?? "").lowercased()
            let filename = p["filename"] as? String
            let isCalendar = ct == "text/calendar" || ct == "application/ics"
                || (filename?.lowercased().hasSuffix(".ics") ?? false)
            guard isCalendar, let partID = p["id"] as? Int else { continue }
            return ParsedMessage.CalendarPart(partID: partID,
                                              inline: p["content"] as? String,
                                              filename: filename)
        }
        return nil
    }

    /// A message's backing maildir path(s). notmuch emits a list (one per file of
    /// a deduped Message-ID); older formats emitted a bare string — accept both.
    private static func filenames(_ raw: Any?) -> [String] {
        if let list = raw as? [String] { return list }
        if let one = raw as? String { return [one] }
        return []
    }

    /// Collect downloadable attachments: leaf parts that carry a `filename`.
    /// Inline parts (rendered in the body via `cid:`) are skipped.
    /// Internal (not private) as a pure test pin — the 2026-08-03 field bug
    /// lived in this filter.
    static func attachments(from parts: [Any]) -> [Attachment] {
        var result: [Attachment] = []
        func walk(_ ps: [Any]) {
            for case let p as [String: Any] in ps {
                let ct = (p["content-type"] as? String ?? "").lowercased()
                if ct == "message/rfc822" {
                    // Forward-as-attachment: chip the .eml itself (save/open),
                    // never descend — the inner message's parts belong to IT,
                    // not the carrier. notmuch nests the embedded message as
                    // this part's `content`, which the plain walk would
                    // otherwise dive into and lose the chip.
                    if let partID = p["id"] as? Int {
                        let filename = (p["filename"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                        result.append(Attachment(partID: partID,
                                                 filename: filename ?? "forwarded-message.eml",
                                                 mimeType: "message/rfc822",
                                                 byteSize: p["content-length"] as? Int))
                    }
                    continue
                }
                if let sub = p["content"] as? [Any] {
                    walk(sub)                                    // multipart container
                } else if let filename = p["filename"] as? String, !filename.isEmpty,
                          let partID = p["id"] as? Int,
                          // Exclude only parts a body can actually render via
                          // cid: — the ones with a Content-ID. Filtering on
                          // `disposition != inline` instead dropped iPhone
                          // photo attachments (inline disposition, NO cid)
                          // from chips AND forwards while nothing rendered
                          // them either (field find 2026-08-03).
                          (p["content-disposition"] as? String ?? "").lowercased() != "inline"
                            || (p["content-id"] as? String ?? "").isEmpty {
                    result.append(Attachment(
                        partID: partID,
                        filename: filename,
                        mimeType: (p["content-type"] as? String) ?? "application/octet-stream",
                        byteSize: p["content-length"] as? Int))
                }
            }
        }
        walk(parts)
        return result
    }

    /// Image leaves with NO Content-ID — unreferencable by any body, invisible
    /// before 0.0.57 (see ParsedMessage.orphanImageParts). Keyed under a
    /// synthetic id the reader's cid: handler serves. Internal as a test pin.
    static func orphanImageParts(from parts: [Any]) -> [ParsedMessage.InlinePart] {
        var result: [ParsedMessage.InlinePart] = []
        func walk(_ ps: [Any]) {
            for case let p as [String: Any] in ps {
                if let sub = p["content"] as? [Any] {
                    walk(sub)                                    // multipart container
                } else if let partID = p["id"] as? Int,
                          (p["content-id"] as? String ?? "").isEmpty,
                          let ct = p["content-type"] as? String,
                          ct.lowercased().hasPrefix("image/") {
                    result.append(ParsedMessage.InlinePart(
                        partID: partID,
                        contentID: "vireo-orphan-\(partID)",
                        mimeType: ct))
                }
            }
        }
        walk(parts)
        return result
    }

    /// Collect inline parts: leaves carrying a Content-ID (what an HTML body's
    /// `cid:` references point at). notmuch may emit the id with or without
    /// angle brackets — store it bare, the way `cid:` URLs spell it.
    private static func inlineParts(from parts: [Any]) -> [ParsedMessage.InlinePart] {
        var result: [ParsedMessage.InlinePart] = []
        func walk(_ ps: [Any]) {
            for case let p as [String: Any] in ps {
                if let sub = p["content"] as? [Any] {
                    walk(sub)                                    // multipart container
                } else if let rawCID = p["content-id"] as? String,
                          let partID = p["id"] as? Int {
                    // Brackets AND whitespace: a folded Content-ID header
                    // unfolds with interior spaces the old bracket-only trim
                    // kept, so the stored key never matched any reference
                    // (2026-08-03 image audit, case #3).
                    let cid = rawCID.trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
                        .filter { !$0.isWhitespace }
                    guard !cid.isEmpty else { continue }
                    result.append(ParsedMessage.InlinePart(
                        partID: partID,
                        contentID: cid,
                        mimeType: (p["content-type"] as? String) ?? "application/octet-stream"))
                }
            }
        }
        walk(parts)
        return result
    }

    /// Depth-first find of the first message dict (the one carrying `headers`).
    private static func firstMessage(_ node: Any) -> [String: Any]? {
        if let d = node as? [String: Any], d["headers"] != nil { return d }
        if let arr = node as? [Any] {
            for el in arr { if let m = firstMessage(el) { return m } }
        }
        return nil
    }

    /// All message dicts in the show forest. A message dict carries `headers`;
    /// its `body` parts don't, so we never descend into a message we've matched.
    private static func allMessages(_ node: Any) -> [[String: Any]] {
        if let d = node as? [String: Any] {
            return d["headers"] != nil ? [d] : []
        }
        if let arr = node as? [Any] {
            return arr.flatMap { allMessages($0) }
        }
        return []
    }

    /// Choose the display body: prefer text/html, fall back to the first
    /// text/plain. Walks nested multipart containers — but never INTO a
    /// `message/rfc822` attachment: an attached .eml is someone else's mail,
    /// and descending made its HTML the displayed body of the CARRIER message
    /// (2026-08-03 image audit, case #7). Internal as a pure test pin.
    static func bestBody(_ parts: [Any]) -> (String, Bool)? {
        var plain: String?
        func walk(_ ps: [Any]) -> String? {
            for case let p as [String: Any] in ps {
                let ct = (p["content-type"] as? String ?? "").lowercased()
                if ct == "message/rfc822" { continue }
                if let content = p["content"] as? String {
                    if ct == "text/html" { return content }
                    if ct == "text/plain", plain == nil { plain = content }
                } else if let sub = p["content"] as? [Any] {
                    if let html = walk(sub) { return html }
                }
            }
            return nil
        }
        if let html = walk(parts) { return (html, true) }
        if let plain { return (plain, false) }
        return nil
    }

    // MARK: - Process plumbing

    // `stdout` is carried even on a non-zero exit: `notmuch show` still emits valid JSON
    // for the messages it COULD open when one file in the thread is missing, and we render
    // that partial thread rather than blanking (see showThread).
    enum NotmuchError: Error { case nonZeroExit(code: Int32, stdout: Data, stderr: String) }

    /// Thread-safe Data holder so the two concurrent pipe readers can hand their
    /// result to the termination handler without an unsafe shared `var` capture.
    private final class DataBox: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        func set(_ d: Data) { lock.lock(); data = d; lock.unlock() }
        var value: Data { lock.lock(); defer { lock.unlock() }; return data }
    }

    /// Thread-safe Process holder so a Task cancellation can terminate the
    /// child. Handles the launch/cancel race both ways: cancel-then-launch
    /// terminates on `set`, launch-then-cancel terminates on `cancel`.
    private final class ProcBox: @unchecked Sendable {
        private let lock = NSLock()
        private var proc: Process?
        private var cancelled = false
        func set(_ p: Process) {   // called only after a successful run()
            lock.lock(); proc = p; let c = cancelled; lock.unlock()
            if c { p.terminate() }
        }
        func cancel() {
            lock.lock(); let p = proc; cancelled = true; lock.unlock()
            if let p, p.isRunning { p.terminate() }
        }
    }

    /// `parks: false` is only for a background call that already holds the
    /// write gate (see `tag`) — everything else parks.
    private func run(_ args: [String], cancellable: Bool = false,
                     lane: Lane = .interactive, parks: Bool = true) async throws -> Data {
        switch lane {
        case .background:
            if parks { await gate.waitUntilInteractiveIdle() }
            return try await Self.exec(binary, args, env: BundledTools.childEnvironment, cancellable: cancellable)
        case .interactive:
            await gate.beginInteractive()
            let t0 = Date()
            defer {
                // Field tripwire: an interactive call this slow means something is
                // contending with the UI — the log names the subcommand so the next
                // regression identifies its culprit instead of "it feels sluggish".
                let ms = Int(Date().timeIntervalSince(t0) * 1000)
                if ms > 300 { DebugLog.warn("notmuch: interactive \(args.first ?? "?") took \(ms)ms") }
            }
            do {
                let out = try await Self.exec(binary, args, env: BundledTools.childEnvironment, cancellable: cancellable)
                await gate.endInteractive()
                return out
            } catch {
                await gate.endInteractive()
                throw error
            }
        }
    }

    /// Run a child process, reading stdout/stderr concurrently so a full pipe
    /// buffer can never deadlock the child (notmuch output can be large).
    ///
    /// `cancellable` opts in to terminate-on-Task-cancellation — ONLY for
    /// idempotent reads (count): a cancelled Swift task otherwise just detaches
    /// and the child runs to completion, so keystroke-cancelled UI work piles
    /// up notmuch processes behind the user. Writes must never opt in.
    private static func exec(_ launchPath: String, _ args: [String],
                             env: [String: String], cancellable: Bool = false) async throws -> Data {
        defer { SyncLiveness.pulse() }   // a notmuch call came back: a sync pass waiting on it is alive
        if cancellable {
            try Task.checkCancellation()
            let box = ProcBox()
            return try await withTaskCancellationHandler {
                try await exec(launchPath, args, env: env, procBox: box)
            } onCancel: {
                box.cancel()
            }
        }
        return try await exec(launchPath, args, env: env, procBox: nil)
    }

    private static func exec(_ launchPath: String, _ args: [String],
                             env: [String: String], procBox: ProcBox?) async throws -> Data {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
            // Spawn off the main thread. A `nonisolated async` func runs its
            // synchronous prefix on the *caller's* executor, and the caller here
            // is the main actor — so `proc.run()` (a fork/exec) would block the
            // main thread and stall UI updates (e.g. the reader's loading veil)
            // until the spawn returns. Hop to a background queue first.
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: launchPath)
                proc.arguments = args
                proc.environment = env

                let outPipe = Pipe(), errPipe = Pipe()
                proc.standardOutput = outPipe
                proc.standardError = errPipe

                let outBox = DataBox(), errBox = DataBox()
                let group = DispatchGroup()
                let q = DispatchQueue(label: "notmuch.pipe", attributes: .concurrent)
                group.enter(); q.async { outBox.set(outPipe.fileHandleForReading.readDataToEndOfFile()); group.leave() }
                group.enter(); q.async { errBox.set(errPipe.fileHandleForReading.readDataToEndOfFile()); group.leave() }

                proc.terminationHandler = { p in
                    group.wait()
                    if p.terminationStatus != 0 {
                        cont.resume(throwing: NotmuchError.nonZeroExit(
                            code: p.terminationStatus,
                            stdout: outBox.value,
                            stderr: String(decoding: errBox.value, as: UTF8.self)))
                    } else {
                        cont.resume(returning: outBox.value)
                    }
                }

                do {
                    try proc.run()
                    procBox?.set(proc)   // now terminable by a Task cancellation
                } catch {
                    // Release the two readers above — see `Subprocess`.
                    Subprocess.closeWriteEnds(outPipe, errPipe)
                    cont.resume(throwing: error)
                }
            }
        }
    }
}
