import Foundation

/// The reload pipeline (#29 — moved verbatim from `MessageListView`): the full re-query,
/// the incremental new-mail splice, the triage reconcile, and the reply/wake bump they
/// share. Driven by the view's `.task(id: state.reloadKey)` (MailTicker, #13).
extension ThreadListModel {

    // The list is a WINDOW of the newest threads, not the whole mailbox. A no-limit
    // `notmuch search` on a large store returned 70k+ threads in ~7.6s — and re-ran on
    // every triage — which dominated the app's sluggishness. We cap the list and let
    // `notmuch` search cover everything older. `firstPageLimit` paints instantly; the
    // background load fills out to `listLimit`. (Nobody scrolls tens of thousands of rows.)
    static let firstPageLimit = 400
    /// Default newest-N window for the list, configurable in Settings (0 = no cap). The
    /// full mailbox is always reachable via search; "Load all" in the footer lifts the cap
    /// for the current view when you want the complete timeline in context. Same key and
    /// default as the `@AppStorage("pmListLimit")` the view held; read per reload, as before.
    static var listLimitSetting: Int { AppDefaults.store.object(forKey: "pmListLimit") as? Int ?? 2000 }
    /// How far back the bump looks: newest N sent threads (~weeks of mail). One
    /// cheap capped summary query per reload; older replies just don't bump.
    static let sentBumpLimit = 400
    /// Above this many changed threads, one full re-query (a single table rebuild)
    /// beats N scoped re-fetches — notably during the initial big download.
    static let spliceLimit = 50

    // MARK: Gmail-style reply bump

    /// Order threads by date per the current sort preference (client-side, since the
    /// whole result set is loaded — so a sort toggle never re-fetches/re-decodes 54k).
    func sortedByDate(_ list: [ThreadSummary]) -> [ThreadSummary] {
        ReplyBump.sorted(list, newestFirst: state?.sortNewestFirst ?? true)
    }

    /// The sort toggle: re-order what's loaded (client-side) and recompute.
    func resort() { threads = sortedByDate(threads); recompute() }

    /// notmuch dates a thread by its newest message MATCHING the query. Your own
    /// replies aren't tagged `inbox` (inbox = physically in an INBOX folder, so a
    /// cross-client archive still mirrors), which left a replied-to thread sorted
    /// at its newest *received* message — below notifications that arrived after
    /// you replied. Lift such threads to your reply's time, like Gmail does.
    func bumped(_ t: ThreadSummary) -> ThreadSummary {
        // Two bump sources, same overlay: your own reply lifts a thread by its
        // sent date; a fired snooze/reminder lifts it by the wake time — but
        // only while it's still unread-since-wake (reading it lets the thread
        // settle back to its real chronological spot; dates are never changed).
        ReplyBump.bumped(t, sentDates: sentThreadDates, wakeDates: wakeDates)
    }

    /// Splice one re-fetched row in at `i`: bump it, and MOVE it if its date
    /// changed (a reply landing in a thread re-dates it; an in-place replace
    /// left it at its old position until the next full reload).
    func replaceRow(at i: Int, with updated: ThreadSummary) {
        threads = ReplyBump.replacing(threads, at: i, with: bumped(updated),
                                      newestFirst: state?.sortNewestFirst ?? true)
    }

    /// The standard result pipeline: reply/wake-bump each thread, then sort.
    func prepared(_ list: [ThreadSummary]) -> [ThreadSummary] {
        sortedByDate(sentThreadDates.isEmpty && wakeDates.isEmpty ? list : list.map(bumped))
    }

    /// Load the sent-activity map when this view can use it (any query scoped to
    /// the inbox — see `ReplyBump.applies`: the plain inbox renders `tag:inbox`,
    /// but All Accounts/group Inboxes render `folder:"<acct>/INBOX"` unions, and
    /// the old `tag:inbox`-only guard silently disabled the bump there — the
    /// maintainer's default view; field case 2026-10-02).
    /// The LANE is the caller's: the full reload awaits this on its critical
    /// path (a user is waiting — interactive), the new-mail splice is a
    /// background tick (background).
    func refreshSentDates(for query: String, lane: NotmuchClient.Lane) async {
        guard let state else { return }
        guard ReplyBump.applies(toQuery: query) else {
            if !sentThreadDates.isEmpty { sentThreadDates = [:] }
            return
        }
        let clause = state.sentFolderClause()
        guard !clause.isEmpty else { return }
        // A failed/cancelled query keeps the last-known map: an empty map would
        // un-bump every row the next splice/reconcile touches.
        guard let sent = try? await state.notmuch.search(.freeText("(\(clause))"),
                                                         limit: Self.sentBumpLimit,
                                                         lane: lane) else { return }
        sentThreadDates = Dictionary(sent.map { ($0.threadID, $0.date) },
                                     uniquingKeysWith: max)
    }

    // MARK: Reload

    func reload() async {
        guard let state else { return }
        // notmuch search is millisecond-fast; the whole mailbox loads at once and the
        // fixed-row-height List virtualizes it. Show a skeleton only when the query
        // itself changes (folder switch / search), never on a sync/mark-read refresh.
        let query = state.effectiveQuery.string
        let queryChanged = query != loadedQuery
        // List window. A fresh folder/search starts capped again; "Load all" lifts it.
        if queryChanged { loadAll = false }
        let listLimitSetting = Self.listLimitSetting
        let useAll = (!queryChanged && loadAll) || listLimitSetting <= 0
        let limit: Int? = useAll ? nil : listLimitSetting
        // Debounce same-query refreshes. Each triage (delete/archive/move/spam) bumps
        // inboxVersion → a re-query; deleting several in a row would otherwise run a full
        // re-search per click. The optimistic hide already updated the view, so coalesce
        // the bursts: a newer bump cancels this task (.task(id:)) before the search runs.
        // A query change (folder switch / search) is never debounced — it's immediate.
        if !queryChanged {
            try? await Task.sleep(nanoseconds: 250_000_000)
            if Task.isCancelled { return }
        }
        let signpost = Signposts.begin("list reload")
        defer { Signposts.end(signpost) }
        // Triage-only refresh (no new mail, no folder/search change): reconcile just the
        // threads triage touched — re-fetch each and splice — instead of re-querying the
        // whole mailbox. This is what makes triage O(touched) and "Load all" cheap.
        // Untracked changes leave `dirty` empty, so they fall through to the full re-query.
        // Triage FIRST, unconditionally — the user is waiting on it. Even when new
        // mail also arrived, the touched threads reconcile before the splice's
        // probe queries run (probes-before-triage made delete feel ~1s sluggish
        // under post-delete sync contention — the 2026-07-07 regression).
        if !queryChanged, !dirty.isEmpty {
            await reconcileDirty()
            if state.mailArrived == lastMailArrived { return }   // pure triage — done
        }
        // New-mail tick with a known DB revision: splice only the threads whose
        // messages actually changed since the last commit (a lastmod window)
        // instead of re-querying + rebuilding the whole list — this is what makes
        // an 8s index tick during a long download O(changed), not O(mailbox).
        // Falls back to the full path when the window is unknown (first load, DB
        // swap) or big (initial sync), where one re-query beats many splices.
        if !queryChanged, state.mailArrived != lastMailArrived,
           await spliceChangedThreads(query: query) == true {
            return
        }
        lastMailArrived = state.mailArrived
        dirty = []   // a full re-query supersedes any pending scoped work
        // Reply-bump data first — it's a fast capped query, and preparing rows
        // below needs it (a bump-less first paint would visibly re-order rows a
        // beat later when the full results land). INTERACTIVE lane, because
        // this await sits on the reload's critical path — the user is waiting
        // on the list. On the background lane it parked behind every
        // interactive call AND the assistant's long re-classification passes,
        // so each typing-pause reload queued behind the slowest background
        // query before painting anything (the 2026-07-12 "typing feels slow /
        // search never commits" priority inversion).
        await refreshSentDates(for: query, lane: .interactive)
        if Task.isCancelled { return }
        // Cache folder/account views (not per-keystroke searches) for instant switch-back.
        let cacheable = state.searchText.isEmpty
        if queryChanged {
            if cacheable, let cached = threadsByQuery[query] {
                threads = prepared(cached); recompute(); setLoading(false)   // show last-known, refresh below
            } else {
                // First visit, no cache. Render a fast first page NOW instead of blocking on
                // the full whole-mailbox search; the complete list loads just below.
                let t0 = Date()
                let page = prepared((try? await state.notmuch.search(state.effectiveQuery, limit: Self.firstPageLimit, includeSnoozed: state.isExplicitSearch)) ?? [])
                if Task.isCancelled { return }
                DebugLog.info("reload: first page \(page.count) rows in \(Int(Date().timeIntervalSince(t0) * 1000))ms")
                if page.isEmpty { threads = []; recompute(); setLoading(true) }   // nothing yet → skeleton
                else { threads = page; recompute(); setLoading(false) }
            }
        }
        // Revision probe BEFORE the authoritative search (but after the fast first
        // paint, so keystroke searches don't pay for it): changes landing between
        // this probe and the commit fall inside the NEXT splice window — re-splicing
        // already-seen truth is a no-op, missing a window would strand a row.
        let revisionAtLoad = (try? await state.notmuch.databaseRevision()) ?? nil
        let tFull = Date()
        let fresh = prepared((try? await state.notmuch.search(state.effectiveQuery, limit: limit, includeSnoozed: state.isExplicitSearch)) ?? [])
        DebugLog.info("reload: list \(fresh.count) rows (limit=\(limit.map(String.init) ?? "all")) in \(Int(Date().timeIntervalSince(tFull) * 1000))ms (queryChanged=\(queryChanged))")
        // A newer query (a keystroke in the search field) or a sync bump may have
        // superseded us while the search ran. `.task(id:)` cancels us, but the await
        // above can still resolve afterward — committing here would overwrite the newer
        // results (e.g. the slow full-inbox query landing on top of fast search results,
        // leaving the inbox showing while the search box stays populated). Bail instead.
        if Task.isCancelled { return }
        // Same results as already shown (a version bump that changed nothing):
        // committing anyway would force a FULL table rebuild for a visually
        // identical list — most of the redraw flashing during background churn.
        // The result is still authoritative as of the probe, so advance the
        // splice window — and settle the cap flag (an uncapped "Load all" whose
        // results match the capped window must still stop the footer spinner) —
        // before bailing.
        if !queryChanged, fresh == threads {
            setCapped(limit.map { fresh.count >= $0 } ?? false)
            indexRevision = revisionAtLoad
            return
        }
        threads = fresh
        // The window is capped iff this full search actually hit the limit (more exist).
        // Recorded here so later triage shrinking `threads` doesn't wrongly flip it.
        setCapped(limit.map { fresh.count >= $0 } ?? false)
        // Keep optimistic hides ONLY for rows still present in the fresh results — i.e.
        // a delete/move whose tag hasn't committed yet. Clearing them all made a
        // multi-delete flicker (each message's reload cleared the veil before the
        // others were tagged, so they popped back in, then vanished again). On a query
        // change the veil is irrelevant, so drop it entirely.
        if queryChanged { optimisticallyHidden = [] }
        else { optimisticallyHidden = optimisticallyHidden.intersection(Set(fresh.map(\.id))) }
        // Optimistic reads: notmuch is now authoritative. Drop ids it confirms read (or
        // that left the view), keeping only rows STILL unread in the fresh data — i.e. a
        // read whose tag hasn't committed yet — so the dot never flickers back.
        // Guarded: assigning an unchanged set still publishes app-wide.
        if queryChanged {
            if !state.optimisticallyRead.isEmpty { state.optimisticallyRead = [] }
            // Flag overlay too: committed reloads are authoritative.
            if !state.optimisticFlagState.isEmpty { state.optimisticFlagState = [:] }
        } else {
            let pruned = state.optimisticallyRead.intersection(Set(fresh.filter(\.isUnread).map(\.id)))
            if pruned != state.optimisticallyRead { state.optimisticallyRead = pruned }
            // Flag overlay: drop entries the fresh truth now agrees with —
            // keep only writes still in flight (same rule as the read dots).
            let freshFlagged = Dictionary(fresh.map { ($0.topMessageID, $0.isFlagged) },
                                          uniquingKeysWith: { a, _ in a })
            let prunedFlags = state.optimisticFlagState.filter { id, on in freshFlagged[id] != on }
            if prunedFlags != state.optimisticFlagState { state.optimisticFlagState = prunedFlags }
        }
        recompute()
        refreshVerdictsForNewRows()   // new thread set → badges for the new rows (separate from recompute)
        // Re-fetch open threads' sub-message previews off the COMMITTED reload,
        // not just the new-mail tick: that tick can fire from a mid-sync index
        // pass, before a reply's file is in the index — the refetch then returns
        // the same stale list and nothing re-triggers when the row itself
        // catches up (seen live: a thread row showing "20" over children stuck
        // at 19). Whatever query produced these rows also sees their new mail.
        refreshExpandedPreviews()
        if cacheable { threadsByQuery[query] = fresh }
        loadedQuery = query
        indexRevision = revisionAtLoad   // arm the incremental splice from this commit
        setLoading(false)
        state.dismissLaunchOverlayWhenReady()   // first full list commit → launch splash can go
        // On a query change (notably clearing the search), keep the selected thread
        // selected and scroll it into view so the user sees where it sits in the timeline.
        if queryChanged { revealSelectedThread() }
        state.prefetchThreads(Array(fresh.prefix(50)))   // warm the reader cache for the top only
        #if DEV_NO_WEBKIT
        DebugLog.log("list: \(threads.count) threads for query=\(query)")
        #endif
    }

    /// Incremental new-mail path: resolve which threads changed since the last
    /// committed revision (lastmod window) and splice exactly those rows in/out.
    /// Returns nil to demand a full re-query (unknown/stale revision, probe
    /// failure, oversized window); true when the tick is fully handled. All the
    /// splice work is idempotent re-fetch-of-truth, so a cancelled pass simply
    /// leaves the window unadvanced and the superseding reload re-covers it.
    private func spliceChangedThreads(query: String) async -> Bool? {
        guard let state else { return nil }
        guard let last = indexRevision,
              let now = (try? await state.notmuch.databaseRevision()) ?? nil,
              now.uuid == last.uuid else { return nil }
        guard now.revision > last.revision else {   // quiet tick — nothing to do
            lastMailArrived = state.mailArrived
            return true
        }
        guard let changed = try? await state.notmuch.changedThreadIDs(
                  from: last.revision + 1, to: now.revision, limit: Self.spliceLimit + 1),
              changed.count <= Self.spliceLimit else { return nil }
        if Task.isCancelled { return true }   // a newer reload owns the retry

        // Threads still pending in `dirty` are the user's own triage, reconciled
        // (with the veil/read-overlay bookkeeping) by reload() BEFORE this runs —
        // don't fight the veil by re-splicing them here.
        let handled = Set(dirty.map(\.threadID))
        let pending = changed.filter { !handled.contains($0) }
        guard !pending.isEmpty else {
            indexRevision = now
            lastMailArrived = state.mailArrived
            return true
        }

        // Reply-bump data, same as the full path — a fresh reply must lift its
        // thread when the Sent copy is what changed. One cheap capped query,
        // paid only when there is actually something to splice. Background
        // lane: the splice is a new-mail tick, not something a user awaits.
        await refreshSentDates(for: query, lane: .background)

        let base = state.effectiveQuery
        var touched = 0
        let t0 = Date()
        for tid in pending {
            if Task.isCancelled { return true }
            let fresh = (try? await state.notmuch.search(base.and(.thread(tid)), limit: 1, lane: .background)) ?? []
            if let i = threads.firstIndex(where: { $0.threadID == tid }) {
                if let updated = fresh.first {
                    if bumped(updated) != threads[i] { replaceRow(at: i, with: updated); touched += 1 }
                } else {
                    threads.remove(at: i); touched += 1        // left this view
                }
            } else if let updated = fresh.first {
                threads = sortedByDate(threads + [bumped(updated)])   // new arrival
                touched += 1
            }
        }
        indexRevision = now
        lastMailArrived = state.mailArrived
        if touched > 0 {
            recompute()
            refreshVerdictsForNewRows()
            refreshExpandedPreviews()
        }
        DebugLog.info("splice: \(changed.count) changed thread(s), \(touched) row change(s) in \(Int(Date().timeIntervalSince(t0) * 1000))ms (rev \(last.revision + 1)..\(now.revision))")
        return true
    }

    /// Reconcile ONLY the threads triage touched: re-fetch each within the current query
    /// and splice the authoritative result into `threads` — replace it (its count / flags /
    /// unread changed) or remove it (it left this view). notmuch is single-writer, so this
    /// runs after the triage's tag commits (the reload it triggers fires post-write). On
    /// cancellation it leaves `dirty` intact so the next reload retries — re-fetch is
    /// idempotent, so re-splicing the same truth is a no-op.
    private func reconcileDirty() async {
        guard let state else { return }
        var seen = Set<String>()
        let targets = dirty.filter { seen.insert($0.threadID).inserted }   // unique threads
        let base = state.effectiveQuery
        var resolved = Set<String>()   // threadIDs fully settled → drop from dirty
        var unveil = Set<String>()     // thread ids confirmed gone → lift their veil
        var clearRead = Set<String>()  // thread ids notmuch confirms read → drop the read overlay
        let t0 = Date()
        for t in targets {
            if Task.isCancelled { break }   // dirty intact → next reload retries
            let fresh = (try? await state.notmuch.search(base.and(.thread(t.threadID)), limit: 1)) ?? []
            if let i = threads.firstIndex(where: { $0.threadID == t.threadID }) {
                if let updated = fresh.first {
                    replaceRow(at: i, with: updated)                      // still here → new count/flags/unread/date
                    if !updated.isUnread { clearRead.insert(t.id) }       // read committed → drop overlay
                    // A pending HIDE (trash/archive/move) that STILL matches the query means
                    // its tag hasn't committed yet — keep it veiled so it doesn't flicker
                    // back, and keep it dirty so a later reconcile removes it once the tag
                    // lands. A non-hidden change (flag/unread) is settled.
                    if !optimisticallyHidden.contains(t.id) { resolved.insert(t.threadID) }
                } else {
                    threads.remove(at: i)                                 // confirmed gone from this view
                    unveil.insert(t.id); clearRead.insert(t.id); resolved.insert(t.threadID)
                }
            } else {
                if let updated = fresh.first { threads = sortedByDate(threads + [bumped(updated)]) }   // re-entered (rare)
                unveil.insert(t.id); clearRead.insert(t.id); resolved.insert(t.threadID)
            }
        }
        if !clearRead.isEmpty { state.optimisticallyRead.subtract(clearRead) }   // read overlay reconciles per-row
        dirty.removeAll { resolved.contains($0.threadID) }
        if !unveil.isEmpty { optimisticallyHidden.subtract(unveil) }   // one mutation → one recompute via didSet
        else { recompute() }                                            // no veil change → reflect any thread updates
        DebugLog.info("reconcile: \(targets.count) thread(s), \(resolved.count) resolved in \(Int(Date().timeIntervalSince(t0) * 1000))ms")
    }
}
