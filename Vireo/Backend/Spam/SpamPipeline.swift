import Foundation

/// The deterministic spam pipeline + post-index passes, extracted from
/// AppState (decomposition cut #5). Three jobs, run after every reindex:
///
///   1. Inbox hygiene — `inbox` is pinned to mean "physically in an INBOX
///      folder"; without the strip, Sent/Trash/Spam-folder mail pollutes it.
///   2. Server-spam mirror — mail the server filed into Spam/Junk is tagged
///      `spam` and dropped from the inbox, honoring that decision.
///   3. bogofilter (opt-in) — classify genuinely NEW inbox arrivals, after a
///      one-time cold-start bootstrap from the user's own mail.
///
/// FILING POSTURE (owner ruling 2026-08-07, 0.0.63): a heuristic layer (rules,
/// bogofilter) may only SUSPECT, never file — its verdict adds the
/// `suspected-spam` marker and the message STAYS in the inbox, visibly
/// flagged, until the user (or the server) decides. Only the server's own
/// filing (the mirror above) and user-derived decisions — an explicit mark,
/// a sender rule the user created (the definitive blocklist), the assistant's
/// opt-in full-auto mode, a workflow — ever put mail in the Spam view. This
/// is what keeps Vireo's Spam view a truthful reflection of the server's
/// ("legit mail in Vireo's Spam that Gmail has never heard of" — twice-
/// reported beta bug class, fixed by construction here).
///
/// Plus the `is:human` sender screen (header heuristics + the correspondent
/// set) and the classifier pipeline itself (`SpamFilter`: allowlist →
/// blocklist → rules → bogofilter). The LLM is deliberately NOT in the
/// pipeline — it's the assistant layer (AssistantEngine), run once per
/// message on the `llm-reviewed` watermark.
@MainActor
final class SpamPipeline {

    struct Hooks {
        var accounts: @MainActor () -> [Account]
        /// The Settings toggle (stays on AppState — it's a bound @Published).
        var spamFilteringEnabled: @MainActor () -> Bool
        /// The list-footer "Screening senders…" indicator (SyncActivity).
        var backgroundWork: @MainActor (String?) -> Void
        var bumpInboxVersion: @MainActor () -> Void
        var refreshUnreadCounts: @MainActor () -> Void
        var refreshMail: @MainActor () -> Void
        /// Hand server side effects to the op queue (L2) — the reply rescue's
        /// move back to INBOX rides the same `.rescueSpam` intents as Not Spam.
        var enqueueIntents: @MainActor ([MailIntent]) async -> Void = { _ in }
    }

    private let notmuch: NotmuchClient
    private let senderRules: SenderRuleStore
    private let senderOverrides: SenderOverrideStore
    private let folders: FolderStore
    private let hooks: Hooks

    init(notmuch: NotmuchClient, senderRules: SenderRuleStore,
         senderOverrides: SenderOverrideStore, folders: FolderStore, hooks: Hooks) {
        self.notmuch = notmuch
        self.senderRules = senderRules
        self.senderOverrides = senderOverrides
        self.folders = folders
        self.hooks = hooks
    }

    // MARK: - The classifier pipeline

    private(set) var spamFilter = SpamFilter()
    private var replyRescue: ReplyRescue { ReplyRescue(notmuch: notmuch) }

    /// One-time bootstrap done? (persisted — retrain resets it).
    private var spamBootstrapped: Bool {
        get { AppDefaults.store.bool(forKey: "spamBootstrapped") }
        set { AppDefaults.store.set(newValue, forKey: "spamBootstrapped") }
    }
    private var isRetagging = false   // re-entrancy guard for the post-index pass
    private var isScreening = false   // re-entrancy guard for the human/automated screen

    /// Rebuild the spam pipeline: always bogofilter, plus the deterministic
    /// layers. Called at launch and whenever sender rules change.
    /// The auto-filter pipeline is DETERMINISTIC and fast: allowlist/blocklist
    /// (the user's sender rules) → Layer 0 rules (no training) → Layer 1
    /// bogofilter (learns from your corrections). First confident SPAM wins.
    func rebuildFilter() {
        let own = Set(hooks.accounts().map { $0.address.lowercased() })
        let classifiers: [SpamClassifier] = [
            AllowlistClassifier(trusted: senderRules.all),
            BlocklistClassifier(spamRuled: senderRules.allSpam),
            RulesClassifier(ownAddresses: own),
            BogofilterClassifier(),
        ]
        spamFilter = SpamFilter(classifiers: classifiers)
    }

    /// Re-run the one-time cold-start training from the user's current mail (e.g.
    /// after the Spam folder has accumulated more examples). The next index pass
    /// re-bootstraps and re-checks the inbox.
    func retrain() {
        spamBootstrapped = false
        Task {
            // Clear the "checked" markers FIRST, then sync (which re-bootstraps), so
            // the order is deterministic rather than racing the two notmuch writes.
            try? await notmuch.tag(remove: ["spam-checked"], matching: "tag:spam-checked")
            hooks.refreshMail()
        }
    }

    // MARK: - The post-index pass

    /// The correctness + classification pass after each reindex. Re-entrancy-guarded
    /// so overlapping index passes (the periodic one mid-sync + the final one) don't
    /// double-run it.
    /// The hygiene strip's target set, counted BEFORE the write so a quiet sync
    /// can tell the list to re-query when hygiene actually changed something.
    /// Names spam/deleted to lift notmuch's exclusion — a server-trashed file
    /// with a stale `inbox` tag is exactly what this pass exists to catch.
    /// Pure so the exclusion-lifting is unit-testable.
    nonisolated static func staleInboxQuery(inboxClause: String) -> String {
        "tag:inbox and not (\(inboxClause)) and (tag:spam or not tag:spam) and (tag:deleted or not tag:deleted)"
    }

    /// Marks a not-spam rescue VIREO still owes the server: the message is
    /// cleared here but its file is still in a junk folder. The mirror of
    /// `spam-routing`. Without it, "in a junk folder and not tagged spam" means
    /// another client (or the server) put it there, and the mirror files it.
    nonisolated static let rescueRoutingTag = "rescue-routing"

    /// Junk-folder messages to file as spam: everything there except rescues in
    /// flight and what is already filed and checked. Naming `tag:spam` lifts
    /// notmuch's default exclusion. Pure so the tests can pin it.
    nonisolated static func externalJunkQuery(junkClause: String) -> String {
        "(\(junkClause)) and not tag:\(rescueRoutingTag) and not (tag:spam and tag:spam-checked)"
    }

    /// The tag plan for a junk-folder message: filed, out of the inbox, and any
    /// open "is this spam?" question closed (the other client answered it).
    nonisolated static let externalJunkTagPlan =
        (add: ["spam", "spam-checked"], remove: ["inbox", "suspected-spam", ReplyRescue.serverSpamTag])

    /// Returns whether the user-visible passes (inbox hygiene, server-spam
    /// mirror) had anything to correct — the caller re-queries the list on a
    /// quiet sync only when they did.
    @discardableResult
    func retagAfterIndex() async -> Bool {
        guard !isRetagging else { return false }
        isRetagging = true
        defer { isRetagging = false }

        let inboxClause = folders.inboxFolderClause()
        guard !inboxClause.isEmpty else { return false }
        // Safety: only run the hygiene strip if the INBOX maildirs actually exist on
        // disk. A bogus clause matching nothing would make `tag:inbox and not (…)`
        // match EVERYTHING and nuke every inbox tag. (A filesystem check, not a
        // notmuch count, so spam/deleted exclusions can't skew it.)
        let fm = FileManager.default   // main-actor I/O: one stat per account (a handful), once per index pass
        let inboxDirsExist = hooks.accounts().contains {
            fm.fileExists(atPath: "\(MbsyncConfig.maildirRoot)/\($0.maildir)/INBOX/cur")
        }
        guard inboxDirsExist else { DebugLog.log("spam: no INBOX maildir on disk — skipping retag"); return false }
        // 1. Inbox hygiene: `inbox` only for mail physically in an INBOX folder.
        //    Counted first (did a server-side move leave a stale tag?), and the
        //    write is LOGGED on failure, not swallowed: a lost single-writer race
        //    here once left a phone-deleted message showing in the inbox for half
        //    an hour with zero diagnostic trace (field find 2026-07-22).
        let staleInbox = (try? await notmuch.count(.freeText(Self.staleInboxQuery(inboxClause: inboxClause)),
                                                   includeSnoozed: true, lane: .background)) ?? 0
        do { try await notmuch.tag(remove: ["inbox"], matching: "tag:inbox and not (\(inboxClause))", lane: .background) }
        catch { DebugLog.log("spam: inbox hygiene tag write FAILED (\(staleInbox) stale): \(error)") }
        // 1.5 Reply rescue (owner ruling 2026-10-02): a junk-folder arrival that
        //     replies to mail the USER SENT is never hidden as spam. Runs BEFORE
        //     the mirror: it stamps `spam-checked`, which the mirror skips, so the
        //     message lands in the inbox marked "server flagged" instead of being
        //     filed. The physical move back to INBOX rides the op queue (and the
        //     not-spam reconcile backstops a failed move). See ReplyRescue.
        var rescued = 0
        let junkPaths = folders.junkFolderPaths()
        let rescuedFiles = await replyRescue.rescueServerFiled(junkPaths: junkPaths,
                                                              sentPaths: folders.sentFolderPaths())
        if !rescuedFiles.isEmpty {
            rescued = rescuedFiles.count
            await hooks.enqueueIntents(TriageEngine.intents(from: rescuedFiles, kind: .rescueSpam))
        }
        // 2. Mirror the server's spam decision. A junk-folder message is spam
        //    unless VIREO still owes the server its rescue (`rescue-routing`, set
        //    by every Not Spam and by the reply rescue, spent in 2.1 once the file
        //    is out of the junk folder). `spam-checked` must NOT gate this: every
        //    classified inbox message carries it, so gating on it ignored mail
        //    junked in another client, and the not-spam reconcile then moved that
        //    mail back to INBOX (field report 2026-11-11).
        var mirrored = 0
        let junk = junkPaths
        if !junk.isEmpty {
            let q = junk.map { "folder:\"\($0)\"" }.joined(separator: " or ")
            let external = Self.externalJunkQuery(junkClause: q)
            mirrored = (try? await notmuch.count(.freeText("\(external) and (tag:deleted or not tag:deleted)"),
                                                 includeSnoozed: true, lane: .background)) ?? 0
            do {
                try await notmuch.tag(add: Self.externalJunkTagPlan.add, remove: Self.externalJunkTagPlan.remove,
                                      matching: external, lane: .background)
            } catch { DebugLog.log("spam: server-spam mirror tag write FAILED (\(mirrored) pending): \(error)") }
            // 2.1 A rescue whose file has left the junk folder is done.
            try? await notmuch.tag(remove: [Self.rescueRoutingTag],
                                   matching: "tag:\(Self.rescueRoutingTag) and not (\(q)) and (tag:spam or not tag:spam)",
                                   lane: .background)
            // A junk-folder copy means any Vireo-owed spam move LANDED — clear the
            // routing marker. From here on, this message reappearing in an INBOX
            // folder means the server (another client's "Not spam") put it there,
            // and the reconcile honors that instead of re-filing. `tag:spam` is
            // named to lift notmuch's default exclusion.
            try? await notmuch.tag(remove: ["spam-routing"],
                                   matching: "(\(q)) and tag:spam and tag:spam-routing", lane: .background)
        }
        // 2.4 A completed restore self-cleans: `restore-pending` only means anything
        //     while the file still sits in a trash folder. Everywhere else it's done.
        let trashPaths = folders.trashFolderPaths()
        if !trashPaths.isEmpty {
            let tq = trashPaths.map { "folder:\"\($0)\"" }.joined(separator: " or ")
            try? await notmuch.tag(remove: ["restore-pending"],
                                   matching: "tag:restore-pending and not (\(tq))", lane: .background)
        }
        // 2.5 Tag mail that carries attachments so the list paperclip + the Attachments
        //     filter work. `multipart/mixed` is the standard attachment container; notmuch's
        //     mimetype index makes this one fast DB op (no per-message parsing / backfill).
        try? await notmuch.tag(add: ["attachment"], matching: "mimetype:multipart/mixed and not tag:attachment", lane: .background)
        // 2.6 Tag mail carrying a calendar part so the list's event glyph works off
        //     the tag data-bus (row summaries only see tags, never content). Same
        //     shape as the attachment clause: the mimetype index makes it one fast,
        //     idempotent DB op over ALL history — the clause IS its own backfill,
        //     no budgeted screening-style pass needed.
        try? await notmuch.tag(add: ["event"], matching: Self.eventTagClause, lane: .background)
        let corrected = staleInbox > 0 || mirrored > 0 || rescued > 0
        // 3. Learned classifier on new inbox arrivals.
        guard hooks.spamFilteringEnabled() else { return corrected }
        if !spamBootstrapped { await bootstrap(inboxClause: inboxClause) }
        guard spamBootstrapped else { return corrected }   // don't classify on an untrained filter
        await classifyNewInbox(inboxClause: inboxClause)
        return corrected
        // NOTE: the LLM assistant catch-up is deliberately NOT awaited here. It's the slow
        // step (model calls), and blocking on it made newly-synced mail take ages to
        // appear. indexNewMail() kicks it off in the background AFTER it surfaces the mail
        // (bumps inboxVersion); verdict badges then fill in when the model responds.
    }

    /// One-time cold-start: train bogofilter from the user's own mail — spam from
    /// everything tagged `spam` (mirrored from the server's Spam folder just above),
    /// ham from a sample of the inbox — then mark the existing inbox "checked" so
    /// only genuinely new mail is classified afterwards.
    ///
    /// Spam is queried by `tag:spam` (NOT a folder: clause) on purpose: notmuch's
    /// `search.exclude_tags` includes `spam`, so a folder query would silently
    /// return nothing once the mirror has tagged it — explicitly naming the tag
    /// overrides the exclusion. Skips marking-bootstrapped if no spam was found yet,
    /// so a too-early run (Spam folder not synced) retries next pass.
    private func bootstrap(inboxClause: String) async {
        let spamFiles = (try? await notmuch.files(matching: "tag:spam", lane: .background)) ?? []
        // Ham excludes suspected mail: it's unvetted — training it as ham would
        // teach bogofilter that its own (and the rules') suspects are clean.
        let hamFiles = (try? await notmuch.files(
            matching: "(\(inboxClause)) and not tag:spam and not tag:suspected-spam", lane: .background)) ?? []
        guard !hamFiles.isEmpty else { return }   // nothing indexed yet — wait
        await spamFilter.train(files: Array(spamFiles.prefix(5000)), asSpam: true)
        await spamFilter.train(files: Array(hamFiles.prefix(3000)), asSpam: false)
        try? await notmuch.tag(add: ["spam-checked"], matching: "tag:inbox", lane: .background)   // don't reclassify history
        spamBootstrapped = true
        DebugLog.log("spam: bootstrapped (\(min(spamFiles.count, 5000)) spam, \(min(hamFiles.count, 3000)) ham)")
    }

    /// The tag plan for one spam verdict on new inbox mail (the 0.0.63 filing
    /// posture, pure pin — SuspectedSpamTests): only a DEFINITIVE verdict (the
    /// user's own sender rule replaying via the blocklist) may FILE — tag spam,
    /// owe the server the move, leave the inbox. A heuristic guess (rules,
    /// bogofilter) only MARKS: `suspected-spam` + the checked watermark, and
    /// the message stays in the inbox until the user or the server decides.
    nonisolated static func classificationTagPlan(definitive: Bool) -> (add: [String], remove: [String]) {
        definitive ? (add: ["spam", "spam-checked", "spam-routing"], remove: ["inbox"])
                   : (add: ["suspected-spam", "spam-checked"], remove: [])
    }

    /// Run the classifier stack over inbox messages not yet checked. A definitive
    /// (user-ruled sender) verdict files; a heuristic verdict only marks the
    /// message `suspected-spam` (see `classificationTagPlan`). Ham clears any
    /// stale suspicion (a retrain re-check can exonerate). Bounded per pass —
    /// new arrivals are few once bootstrapped.
    private func classifyNewInbox(inboxClause: String) async {
        let selector = "tag:inbox and not tag:spam-checked and (\(inboxClause))"
        let files = (try? await notmuch.files(matching: selector, lane: .background)) ?? []
        var filedIDs: [String] = []       // definitive: the user ruled this sender spam
        var suspectedIDs: [String] = []   // heuristic guess: mark, never file
        var hamIDs: [String] = []
        var definitive: [(path: String, mid: String)] = []
        for path in files.prefix(500) {
            guard let mid = MaildirMessage.messageID(fromFile: path) else { continue }
            if let verdict = await spamFilter.classify(file: path), verdict.isSpam {
                if verdict.definitive { definitive.append((path, mid)) } else { suspectedIDs.append(mid) }
                DebugLog.log("spam: \(verdict.definitive ? "flagged" : "suspected") \(mid) (\(verdict.source) \(verdict.score))")
            } else {
                hamIDs.append(mid)
            }
        }
        // A reply to mail the user SENT is never filed, even by a definitive
        // verdict (owner ruling 2026-10-02 — see ReplyRescue): it stays in the
        // inbox, marked, for the user to answer.
        if !definitive.isEmpty {
            let replies = Set(await replyRescue.repliesToSent(definitive.map(\.path),
                                                             sentPaths: folders.sentFolderPaths()))
            for d in definitive {
                if replies.contains(d.path) { suspectedIDs.append(d.mid) } else { filedIDs.append(d.mid) }
            }
        }
        // Batched: one `notmuch tag` per ~200 ids instead of one per message (≈500
        // subprocesses → a handful). Chunked to stay under the command-line length limit.
        for (ids, plan) in [(filedIDs, Self.classificationTagPlan(definitive: true)),
                            (suspectedIDs, Self.classificationTagPlan(definitive: false)),
                            (hamIDs, (add: ["spam-checked"], remove: ["suspected-spam"]))] {
            for start in stride(from: 0, to: ids.count, by: 200) {
                let sel = AppState.idSelector(Array(ids[start..<min(start + 200, ids.count)]))
                // Filed: `spam-routing` = the reconcile owes the server this move — the
                // marker is what tells a pending filing from an external "Not spam" rescue.
                try? await notmuch.tag(add: plan.add, remove: plan.remove, matching: sel, lane: .background)
            }
        }
    }

    // MARK: - The is:human sender screen

    /// The header-heuristic screen behind `is:human` (see `SenderScreener`).
    /// Three verdict buckets per message: `automated` (bulk machinery headers),
    /// `known` (human-shaped AND the sender is a real correspondent — emailed /
    /// Contacts / trusted), or neither (a stranger: cold mail + uncaught junk).
    /// Incremental via the `screened` watermark, newest-first chunked backfill,
    /// header reads off the main actor, tag writes batched.
    ///
    /// Two reset triggers: a rules-version bump re-screens EVERYTHING; a change
    /// in the correspondent set re-screens only the strangers (new correspondents
    /// get promoted to `known`; automated verdicts can't change with the set).
    /// The screener's candidate selector (pure pin): unscreened mail,
    /// excluding anything LOCATED in a trash/junk folder. Externally-trashed
    /// mail (another client's delete) carries no `deleted`/`spam` tags, so
    /// notmuch's tag-based exclusions can't hide it — screening it anyway
    /// handed it `screened`/`known` and floated dead spam into the Human nest
    /// (field find 2026-08-03). Excluded here, such mail simply never gains
    /// the watermark; the loop converges because the query can't see it.
    nonisolated static func screenCandidateSelector(trashPaths: [String],
                                                    junkPaths: [String]) -> String {
        let paths = trashPaths + junkPaths
        guard !paths.isEmpty else { return "not tag:screened" }
        let clause = paths.map { "folder:\"\($0)\"" }.joined(separator: " or ")
        return "not tag:screened and not (\(clause))"
    }

    func screenSenders() async {
        guard !isScreening else { return }
        // The known-check needs the correspondent set; against an unprimed store
        // it would tag the whole mailbox "stranger". Contacts load right after
        // launch — just wait for the next pass.
        guard senderRules.derivedPrimed else { return }
        isScreening = true
        defer { isScreening = false }
        let knownSenders = senderRules.all
        let overrides = senderOverrides.snapshot
        // Rule changes re-screen everything: drop the watermark (one query-based
        // tag op) and stamp the new version BEFORE the pass, so a crash mid-pass
        // just resumes instead of resetting again.
        let versionKey = "screenerRulesVersion"
        if AppDefaults.store.integer(forKey: versionKey) != SenderScreener.rulesVersion {
            DebugLog.log("screen: rules v\(SenderScreener.rulesVersion) — rescreening index")
            try? await notmuch.tag(remove: ["screened", "automated", "known"], matching: "tag:screened", lane: .background)
            AppDefaults.store.set(SenderScreener.rulesVersion, forKey: versionKey)
        }
        // New correspondents promote their old mail: when the set changes,
        // un-watermark so their mail re-screens against it. DELTA-BASED since
        // 0.0.64: the previous set is snapshotted to disk, so a change
        // un-screens ONLY the changed senders' mail (tens of messages) instead
        // of EVERY stranger (~10k messages, tens of seconds of notmuch traffic
        // — the pre-64 behavior, which fired within 6h of almost every launch
        // because the first contacts top-up always changes the set, and was a
        // main ingredient of "the app feels bad after relaunch": thousands of
        // background batch tag writes holding the Xapian write lock under the
        // user's interactive reads). Deltas are cheap enough to run UNGATED,
        // so promotion is immediate now, not 6-hourly. The bulk path survives
        // as the fallback (no snapshot yet — the first 0.0.64 pass — or an
        // oversized delta like a contacts re-prime), still behind the 6h gate,
        // and still only advancing the stored hash when it actually ran so a
        // gated change retries after the window.
        let knownHashKey = "screenerKnownSetHash"
        let rescreenAtKey = "screenerStrangerRescreenAt"
        let knownHash = AppState.stableHash(of: knownSenders)
        if AppDefaults.store.string(forKey: knownHashKey) != knownHash {
            let previous = await loadKnownSenderSnapshot()
            switch Self.strangerRescreenPlan(previous: previous, current: knownSenders) {
            case .none:
                // Same set, different hash can't happen (the hash is stable) —
                // but a stale hash against an unchanged snapshot just settles.
                AppDefaults.store.set(knownHash, forKey: knownHashKey)
            case .delta(let added, let removed):
                // Newly-known senders: their stranger mail re-screens (and will
                // now classify as known). No-longer-known senders: their
                // known-tagged mail re-screens (and will demote). Chunked so a
                // single tag call never carries an unbounded from-clause.
                for chunk in stride(from: 0, to: added.count, by: 20).map({ Array(added[$0..<min($0 + 20, added.count)]) }) {
                    try? await notmuch.tag(remove: ["screened"],
                                           matching: "tag:screened and not tag:automated and not tag:known and \(Self.senderClause(chunk))",
                                           lane: .background)
                }
                for chunk in stride(from: 0, to: removed.count, by: 20).map({ Array(removed[$0..<min($0 + 20, removed.count)]) }) {
                    try? await notmuch.tag(remove: ["screened", "known"],
                                           matching: "tag:screened and tag:known and not tag:automated and \(Self.senderClause(chunk))",
                                           lane: .background)
                }
                DebugLog.log("screen: known-set delta — promoted \(added.count) added, demoted \(removed.count) removed sender(s)")
                AppDefaults.store.set(knownHash, forKey: knownHashKey)
                saveKnownSenderSnapshot(knownSenders)
            case .full:
                if AppState.shouldRescreenStrangers(last: AppDefaults.store.object(forKey: rescreenAtKey) as? Date) {
                    DebugLog.log("screen: known-set changed with no usable delta — bulk stranger rescreen")
                    await Self.clearStrangerScreening(notmuch: notmuch)
                    AppDefaults.store.set(knownHash, forKey: knownHashKey)
                    AppDefaults.store.set(Date(), forKey: rescreenAtKey)
                    saveKnownSenderSnapshot(knownSenders)
                }
            }
        }
        let chunk = 1000
        var total = 0
        var chunksDone = 0
        var indicatorShown = false
        defer { hooks.backgroundWork(nil) }
        while true {
            if total >= chunk, !indicatorShown {
                indicatorShown = true   // set once — a repeated set would churn the footer's observers
                hooks.backgroundWork("Screening senders…")
            }
            // Identity comes from notmuch itself, NOT the raw Message-ID header:
            // for malformed headers notmuch keys the message under its own
            // synthetic id, so tagging a header-parsed id silently no-ops and the
            // message re-screens forever (~420 msgs on Matt's index did exactly
            // that). Canonical ids always round-trip through `tag`, so every
            // message screened here gains the watermark and the loop converges.
            let candidates = Self.screenCandidateSelector(trashPaths: folders.trashFolderPaths(),
                                                          junkPaths: folders.junkFolderPaths())
            let ids = (try? await notmuch.messageIDs(matching: candidates, limit: chunk, lane: .background)) ?? []
            guard !ids.isEmpty else { break }
            let pairs = (try? await notmuch.firstFiles(forMessageIDs: ids, lane: .background)) ?? []
            // A full chunk yielding no (id, file) pairs (show failure) would loop
            // forever on the same selector — bail and retry next sync.
            guard !pairs.isEmpty else { break }
            // Header reads happen OFF the main actor — the first-run backfill walks
            // the whole maildir and would otherwise stutter the UI for minutes.
            let (automatedIDs, knownIDs, strangerIDs) = await Task.detached(priority: .utility) {
                var automated: [String] = []
                var known: [String] = []
                var stranger: [String] = []
                for (mid, path) in pairs {
                    let verdict = SenderScreener.screen(file: path)
                    // The user's per-sender verdict beats the heuristics: forced
                    // automated whatever the headers, or forced person (which also
                    // counts as known — the point is that is:human surfaces them).
                    switch verdict.sender.flatMap({ overrides[$0] }) {
                    case .automated: automated.append(mid); continue
                    case .person:    known.append(mid); continue
                    case nil:        break
                    }
                    if verdict.automatedReason != nil {
                        automated.append(mid)
                    } else if let sender = verdict.sender, knownSenders.contains(sender) {
                        known.append(mid)
                    } else {
                        stranger.append(mid)
                    }
                }
                return (automated, known, stranger)
            }.value
            // 50-id batches (was 200, 0.0.64): each batch is one `notmuch tag`
            // subprocess holding the Xapian WRITE lock start-to-finish — the
            // InteractiveGate parks new background calls while a user gesture
            // is in flight, but an interactive write issued mid-batch still
            // waits out the batch (the 300–700ms "interactive tag took"
            // warnings during backfills). Smaller batches shorten that worst
            // case ~4× for ~1s more spawn overhead across a full 5k pass.
            for (tags, ids) in [(["automated", "screened"], automatedIDs),
                                (["known", "screened"], knownIDs),
                                (["screened"], strangerIDs)] {
                for start in stride(from: 0, to: ids.count, by: 50) {
                    let sel = AppState.idSelector(Array(ids[start..<min(start + 50, ids.count)]))
                    try? await notmuch.tag(add: tags, matching: sel, lane: .background)
                }
            }
            total += automatedIDs.count + knownIDs.count + strangerIDs.count
            chunksDone += 1
            guard Self.shouldContinueScreening(chunksDone: chunksDone,
                                               lastChunkCount: ids.count, chunkSize: chunk) else {
                // A full last chunk means work remains: the per-pass budget is
                // spent, not the backlog — the watermark resumes it next sync.
                if ids.count >= chunk {
                    DebugLog.log("screen: pass budget reached (\(total) messages) — resuming next sync")
                }
                break
            }
        }
        if total > 0 { DebugLog.log("screen: pass done (\(total) messages)") }
    }

    /// The event-tag selector (pure pin — CalendarInviteTests): any message with
    /// an iCalendar part — an inline text/calendar body part or an
    /// application/ics attachment — that isn't tagged yet. Matches the same
    /// part shapes `NotmuchClient.calendarPart(from:)` detects for the reader.
    nonisolated static let eventTagClause =
        "(mimetype:text/calendar or mimetype:application/ics) and not tag:event"

    /// Per-pass chunk budget for `screenSenders`: the first-run backfill screens
    /// at most `screenChunksPerPass × 1000` messages per sync pass — the
    /// assistant's bounded-pass pattern (see `AppState.assistantPassLimit`) — so
    /// screening a big archive is incremental across syncs instead of one
    /// minutes-long IO storm. Progress persists in the `screened` watermark
    /// tags exactly as before; the next sync tick picks up where this stopped.
    nonisolated static let screenChunksPerPass = 5

    /// Whether the screening loop should fetch another chunk this pass: more
    /// work may exist (the last chunk came back full) AND the per-pass budget
    /// isn't spent. Pure for tests.
    nonisolated static func shouldContinueScreening(chunksDone: Int, lastChunkCount: Int,
                                                    chunkSize: Int) -> Bool {
        lastChunkCount >= chunkSize && chunksDone < screenChunksPerPass
    }

    // MARK: - Known-set delta rescreen (0.0.64)

    /// How a known-correspondent-set change promotes/demotes old mail. Pure so
    /// tests pin it: no snapshot (first 0.0.64 run) or an oversized delta (a
    /// contacts re-prime) falls back to the bulk stranger rescreen; an
    /// unchanged set is a no-op; anything else names the exact senders.
    enum StrangerRescreen: Equatable {
        case none
        case delta(added: [String], removed: [String])
        case full
    }

    nonisolated static func strangerRescreenPlan(previous: Set<String>?, current: Set<String>,
                                                 cap: Int = 100) -> StrangerRescreen {
        guard let previous else { return .full }
        let added = current.subtracting(previous)
        let removed = previous.subtracting(current)
        if added.isEmpty, removed.isEmpty { return .none }
        if added.count + removed.count > cap { return .full }
        return .delta(added: added.sorted(), removed: removed.sorted())
    }

    /// The `.full` rescreen: every screened stranger message loses `screened`
    /// so the next passes re-screen it — in pages of `chunk` ids, one short tag
    /// write each. As ONE `notmuch tag` over the whole selector it held the
    /// write lock for 22s on Matt's 90k-message index (2026-10-05), and the
    /// user's own archive/flag writes queue on that same lock. Unexcluded so
    /// spam/trashed mail clears too, exactly as the single write did (`tag`
    /// never applies the exclude_tags). Stops if a page fails to clear —
    /// re-reading the same page forever is the one way this loop could spin.
    nonisolated static func clearStrangerScreening(notmuch: NotmuchClient, chunk: Int = 500) async {
        let selector = "tag:screened and not tag:automated and not tag:known"
        var previous: [String] = []
        while true {
            let ids = (try? await notmuch.unexcludedMessageIDs(matching: selector, limit: chunk,
                                                               lane: .background)) ?? []
            guard !ids.isEmpty else { return }
            guard ids != previous else {
                DebugLog.log("screen: stranger rescreen page didn't clear — stopping (\(ids.count) id(s))")
                return
            }
            previous = ids
            do {
                let page = "(" + ids.map(NotmuchClient.idTerm).joined(separator: " or ") + ")"
                try await notmuch.tag(remove: ["screened"], matching: page, lane: .background)
            } catch {
                DebugLog.log("screen: stranger rescreen write failed — \(error.localizedDescription)")
                return
            }
        }
    }

    /// `(from:"a" or from:"b")` — exact-address clause, lowercased like every
    /// other sender query in this file (the `setSenderOverride` precedent).
    nonisolated static func senderClause(_ senders: [String]) -> String {
        "(" + senders.map { "from:\"\($0.lowercased())\"" }.joined(separator: " or ") + ")"
    }

    /// The previous known-sender set, persisted so set CHANGES can be diffed
    /// (`screener-known-senders.txt`, one address per line). nil until the
    /// first 0.0.64 delta/bulk pass writes it.
    private var knownSenderSnapshotURL: URL {
        BundledTools.supportDirectory.appendingPathComponent("screener-known-senders.txt")
    }

    /// Read + split off main (#21) — the set is every known sender, thousands
    /// of lines. Flushing the store writer first orders it after any save.
    private func loadKnownSenderSnapshot() async -> Set<String>? {
        let url = knownSenderSnapshotURL
        await StoreWriter.shared.flush()
        return await Task.detached(priority: .utility) { () -> Set<String>? in
            guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return nil }
            return Set(raw.split(separator: "\n").map(String.init))
        }.value
    }

    /// Sort + join + write on the store writer's queue (#21).
    private func saveKnownSenderSnapshot(_ set: Set<String>) {
        let url = knownSenderSnapshotURL
        StoreWriter.shared.perform {
            do {
                try set.sorted().joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
            } catch {
                DebugLog.warn("screener: known-sender snapshot not saved — \(error.localizedDescription)")
            }
        }
    }

    /// Record the user's screening verdict for a sender ("Treat sender as
    /// automated / as a person"; nil = back to heuristics), un-watermark that
    /// sender's mail, and re-screen so the tags catch up. The list bumps when
    /// the pass lands so an open `is:human` view updates in place.
    func setSenderOverride(_ verdict: SenderOverrideStore.Verdict?, for address: String) {
        guard senderOverrides.set(verdict, for: address) else { return }
        Task {
            // Drop the watermark for just this sender; re-verdicting mail whose
            // bucket doesn't change is idempotent, so `from:` over-matching
            // (it's a tokenized term, not an exact match) costs nothing.
            try? await notmuch.tag(remove: ["screened", "automated", "known"],
                                   matching: "from:\"\(address.lowercased())\"")
            await screenSenders()
            hooks.bumpInboxVersion()
            hooks.refreshUnreadCounts()
        }
    }
}
