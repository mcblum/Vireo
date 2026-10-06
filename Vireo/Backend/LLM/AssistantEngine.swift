import Foundation
import SwiftUI

/// The assistant's LLM orchestration, extracted from AppState (decomposition
/// cut #2). Owns the assistant's UI state (busy flags, per-row retry spinners,
/// the model-picker list) and every model-driving pass: the post-sync
/// catch-up, the on-demand preview/summarize paths, single-message retry, the
/// sender-rule gate, verdict tag persistence, and the correction bookkeeping.
///
/// AppState-free by construction: mail-side knowledge (folder clauses, the
/// authored-mail exclusion, triage verbs, the list-refresh bump) is injected
/// as `Hooks`; the shared stores (notmuch, the activity log, sender rules)
/// come in at init. Views observe the engine directly
/// (`.environmentObject(state.assistant)`) — a busy-flag flip re-renders the
/// assistant panel, not every AppState observer.
///
/// Method and property NAMES are kept from their AppState era (`llmBusy`,
/// `previewLLM`, `catchUpAssistant`, …) so call sites only re-target.
@MainActor
final class AssistantEngine: ObservableObject {

    // MARK: - Observed state

    /// A preview/catch-up classification pass is running.
    @Published var llmPreviewing = false
    /// A summarize pass is running.
    @Published var llmSummarizing = false
    /// One busy gate for every pass — they contend for the same model box.
    var llmBusy: Bool { llmPreviewing || llmSummarizing }
    /// Message-IDs whose errored verdict is being re-run right now — drives a per-row
    /// "retrying" spinner so the Retry button can't be mashed repeatedly.
    @Published var retryingMessageIDs: Set<String> = []
    /// The server's installed models, for the Settings/panel pickers.
    @Published var availableModels: [String] = []

    /// Message-IDs with a summary call in flight (spinner state; lives on the
    /// activity log so only the rows showing it re-render).
    var messageIDsBeingSummarized: Set<String> { llmActivity.summarizing }

    // MARK: - Wiring

    /// Mail-side knowledge the engine needs from the app. All main-actor.
    struct Hooks {
        /// The live assistant config (AppState persists it via its didSet).
        var llm: @MainActor () -> LLMConfig
        var setLLM: @MainActor (LLMConfig) -> Void
        /// Whether the list is showing an explicit search (summarize scope).
        var isExplicitSearch: @MainActor () -> Bool
        /// File a message as spam (the triage verb — events, undo, routing).
        var markSpam: @MainActor (_ messageID: String, _ reason: String?, _ source: MailEventSource) -> Void
        /// Ask the message list to re-query (new llm-* tags became visible).
        var bumpInboxVersion: @MainActor () -> Void
    }

    private let notmuch: NotmuchClient
    private let llmActivity: LLMActivityLog
    private let senderRules: SenderRuleStore
    private let senderKinds: SenderKindStore
    private let folders: FolderStore
    private let hooks: Hooks
    /// See catchUpAssistant: errored mail re-queues once per launch.
    private var requeuedErrorsThisLaunch = false
    /// See healDroppedRescues: dropped Not-Spam re-reviews heal once per launch.
    private var healedRescuesThisLaunch = false
    /// See healStoredResultsIfNeeded: one heal run at a time.
    private var healingStoredResults = false
    /// See catchUpAssistant: the spam-detection-off skip logs once per launch.
    private var loggedSpamDetectionOff = false
    /// See catchUpAssistant: the empty-window state logs once per launch.
    private var loggedEmptyWindow = false
    /// Test seam: lets the E2E suite simulate "next launch" without a relaunch.
    func resetErrorRequeueForTesting() { requeuedErrorsThisLaunch = false }
    private var llm: LLMConfig { hooks.llm() }

    /// Learned corrections live in SQLite (`CorrectionStore`), not config —
    /// they're user feedback, and growing lists bloated every config write.
    private let corrections: CorrectionStore
    /// Drives the Settings row ("N learned corrections"). Refreshed by the
    /// migration, every record/clear, and `refreshCorrectionCount()`.
    @Published private(set) var learnedCorrectionCount = 0
    private var correctionsMigrated = false

    init(notmuch: NotmuchClient, llmActivity: LLMActivityLog,
         senderRules: SenderRuleStore, senderKinds: SenderKindStore,
         folders: FolderStore, hooks: Hooks,
         corrections: CorrectionStore = CorrectionStore()) {
        self.notmuch = notmuch
        self.llmActivity = llmActivity
        self.senderRules = senderRules
        self.senderKinds = senderKinds
        self.folders = folders
        self.hooks = hooks
        self.corrections = corrections
    }

    /// One-time move of config.json's correction arrays into the store —
    /// zeroed in config only AFTER the import lands, so a crash in between
    /// re-imports (deduped) rather than losing rulings. Lazy: runs before
    /// the first read/write, never at engine construction (AppState may
    /// still be initializing then).
    private func migrateCorrectionsIfNeeded() {
        guard !correctionsMigrated else { return }
        correctionsMigrated = true
        let config = llm
        if !config.corrections.isEmpty || !config.structuredCorrections.isEmpty {
            corrections.importLegacy(free: config.corrections,
                                     structured: config.structuredCorrections)
            var updated = config
            updated.corrections = []
            updated.structuredCorrections = []
            hooks.setLLM(updated)
            DebugLog.info("llm: migrated \(config.corrections.count + config.structuredCorrections.count) correction(s) from config.json into \(CorrectionStore.filename)")
        }
        learnedCorrectionCount = corrections.count
    }

    /// Settings calls this on pane appearance so the corrections row reflects
    /// the store without waiting for a scan.
    func refreshCorrectionCount() {
        migrateCorrectionsIfNeeded()
        learnedCorrectionCount = corrections.count
    }

    /// Excludes drafts AND the user's AUTHORED mail from every pass (ruled) —
    /// evidenced by state/location (draft/sent tags + Drafts/Sent-role folder
    /// copies), NEVER by From-address (the Synology lesson). Query + per-file
    /// forms, built from the folder store's role paths.
    private func exclusionClause() -> String {
        AppState.assistantExclusionClause(draftsPaths: folders.draftsFolderPaths(),
                                          sentPaths: folders.sentFolderPaths())
    }

    /// The exact notmuch selector the catch-up pass reviews: recent (30-day)
    /// inbox mail the assistant hasn't seen. nil when no inbox-role folders
    /// resolve (which also skips the pass). Shared with the troubleshooting
    /// bundle so a diagnosis probes the very query the engine runs.
    func catchUpWindowSelector(now: Date = Date()) -> String? {
        catchUpWindowClauses(now: now)?.last?.selector
    }

    /// The catch-up window as labeled CUMULATIVE selectors — each entry ANDs one
    /// more clause onto the last. The troubleshooting bundle counts every step,
    /// so a zero-matching window names the clause that zeroed it (2026-07-16
    /// bundle hunt: the full selector counted 0 against visibly-unbadged inbox
    /// mail, and nothing in the bundle could say which clause was responsible).
    func catchUpWindowClauses(now: Date = Date()) -> [(label: String, selector: String)]? {
        let inboxClause = folders.inboxFolderClause()
        guard !inboxClause.isEmpty else { return nil }
        let since = Int(now.addingTimeInterval(-30 * 24 * 3600).timeIntervalSince1970)
        var selector = "tag:inbox"
        var steps: [(String, String)] = [("tag:inbox", selector)]
        for (label, clause) in [
            ("+ inbox folders", " and (\(inboxClause))"),
            ("+ not llm-reviewed", " and not tag:llm-reviewed"),
            ("+ not llm-error", " and not tag:llm-error"),
            ("+ last 30 days", " and date:@\(since).."),
            ("+ drafts/sent exclusions", exclusionClause()),
        ] {
            selector += clause
            steps.append((label, selector))
        }
        return steps
    }
    private func excludedFiles(_ files: [String]) -> Bool {
        AppState.isAuthoredMail(tags: [], files: files,
                                draftsPaths: folders.draftsFolderPaths(),
                                sentPaths: folders.sentFolderPaths())
    }

    /// A separate client for summaries when a distinct summary model is configured;
    /// nil means summaries ride along in the spam call on the main model (the free path).
    private var summaryClient: (any LLMChatting)? {
        guard llm.summaries, llm.backend == .api, llm.summariesUseSeparateModel else { return nil }
        return llm.makeSummaryClient()
    }

    /// The standard classifier for a pass. Every construction site had drifted
    /// its own copy of this init; one builder keeps them aligned.
    private func classifier(mode: AssistantMode, summaries: Bool? = nil) -> LLMClassifier {
        migrateCorrectionsIfNeeded()
        return LLMClassifier(client: llm.makeClient(),
                      log: llmActivity, mode: mode,
                      corrections: corrections.freeTexts(), structuredCorrections: corrections.all(),
                      summaries: summaries ?? llm.summaries,
                      summaryStyle: llm.summaryStyle, spamGuidance: llm.spamGuidance,
                      scanCharLimit: llm.scanCharLimit,
                      summaryClient: summaryClient,
                      onVerdict: { [weak self] mid, spam in
                          await self?.applyLLMTags(messageID: mid, spam: spam)
                      },
                      onAbstain: { [weak self] mid in
                          await self?.markReviewedWithoutVerdict(messageID: mid)
                      },
                      onKind: { [weak self] mid, slug in
                          await self?.applyKindTag(messageID: mid, slug: slug)
                      },
                      senderKinds: senderKinds.snapshot())
    }

    // MARK: - The sender-rule gate

    /// If `file`'s sender carries a user ruling, bypass the model — the gate the
    /// 0.0.39 spam learning added. A HAM ruling (or derived trust) takes the
    /// trusted path: `trusted` activity entry, metadata-only model call when
    /// summaries are on, `llm-reviewed` tag. A SPAM ruling replays the user's
    /// prior decision: activity entry, spam tags, and the message FILES to Spam
    /// even in confirm-first — it's the user's own decision, not the model's
    /// (same logic that makes `llm-user` inviolable). Preview mode never acts.
    /// Returns true when the caller should skip classification.
    private func skipIfRuled(_ file: String, _ classifier: LLMClassifier,
                             threadContext: String? = nil) async -> Bool {
        guard let addr = MailSender.address(file: file) else { return false }
        if let rule = senderRules.rule(for: addr), rule.isSpam {
            await classifier.reviewRuledSpam(file: file, reason: rule.reason)
            if let mid = MaildirMessage.messageID(fromFile: file) {
                await applyLLMTags(messageID: mid, spam: true)
                // Source .automatic: replaying a rule must not re-train
                // classifiers or write another rule (feedback loop).
                if classifier.mode != .previewOnly {
                    hooks.markSpam(mid, rule.reason, .automatic)
                }
            }
            return true
        }
        guard senderRules.contains(addr) else { return false }
        await classifier.reviewTrusted(file: file, threadContext: threadContext)
        if let mid = MaildirMessage.messageID(fromFile: file) { await applyLLMTags(messageID: mid, spam: false) }
        return true
    }

    /// Earlier-thread context for the LLM prompts: the newest couple of OTHER
    /// messages in the file's thread, compactly rendered. nil when the message
    /// stands alone (the overwhelmingly common case — one notmuch lookup).
    private func threadContext(forFile file: String) async -> String? {
        guard let mid = MaildirMessage.messageID(fromFile: file) else { return nil }
        return await LLMClassifier.threadContext(messageID: mid, notmuch: notmuch)
    }

    // MARK: - Verdict persistence + healing

    /// Persist an LLM decision to the DB as notmuch tags — the permanent record.
    /// `llm-reviewed` marks that the assistant has seen it; `llm-spam`/`llm-ham`
    /// is its verdict. These never auto-clear (only the explicit reset removes them).
    /// `userDecided: false` (every automatic verdict) is guarded by `not tag:llm-user`
    /// so it can NEVER overwrite a user decision; `userDecided: true` writes
    /// unconditionally and stamps `llm-user` — the user's word is ground truth.
    func applyLLMTags(messageID mid: String, spam: Bool, userDecided: Bool = false) async {
        await Self.applyLLMTags(notmuch: notmuch, messageID: mid, spam: spam, userDecided: userDecided)
    }

    /// The verdict-tag write itself — one L1 write on the background lane.
    /// Static so every verdict, from any pass, lands through this one write.
    nonisolated static func applyLLMTags(notmuch: NotmuchClient, messageID mid: String,
                                         spam: Bool, userDecided: Bool = false) async {
        var add = ["llm-reviewed", spam ? "llm-spam" : "llm-ham"]
        if userDecided { add.append("llm-user") }
        try? await notmuch.tag(add: add, remove: [spam ? "llm-ham" : "llm-spam"],
                               matching: AppState.llmTagSelector(messageID: mid, userDecided: userDecided),
                               lane: .background)
    }

    /// Persist a message's mail-KIND as its `kind/<slug>` notmuch tag — the durable,
    /// queryable signal behind the Flocks. Mutually exclusive: a message has at most
    /// one kind, so every other `kind/*` tag is cleared in the same write. `slug` is
    /// already a validated MailKind raw value (the classifier never reports `.other`).
    func applyKindTag(messageID mid: String, slug: String) async {
        let others = MailKind.allCases.map(\.tag).filter { $0 != "kind/\(slug)" }
        // Automatic path: never clobber a hand-chosen Flock (`kind-user`), and never
        // write a kind onto spam/trashed mail — a ham→spam re-review would otherwise
        // leave a stale `kind/*` behind (invisible in flocks, but wrong).
        try? await notmuch.tag(add: ["kind/\(slug)"], remove: others,
                               matching: NotmuchClient.idTerm(mid)
                                   + " and not tag:kind-user and not tag:spam and not tag:deleted",
                               lane: .background)
    }

    /// The user's explicit Flock choice — ground truth. Interactive lane (a gesture),
    /// mutually exclusive, and stamped `kind-user` so no automatic pass overwrites it.
    /// Also records the choice in the durable store (so it survives a maildir re-download).
    func userSetKind(messageID mid: String, kind: MailKind) async {
        let others = MailKind.allCases.map(\.tag).filter { $0 != kind.tag }
        try? await notmuch.tag(add: [kind.tag, "kind-user"], remove: others,
                               matching: NotmuchClient.idTerm(mid))   // interactive lane (default)
        llmActivity.setUserKind(messageID: mid, slug: kind.rawValue)
    }

    /// Watermark an ABSTAINED message (the model declined its content — a
    /// guardrail trip, an unsupported language) as seen WITHOUT a verdict:
    /// `llm-reviewed` only. No `llm-spam`/`llm-ham` — an abstention is not a
    /// decision and nothing downstream may read one into it — and no
    /// `llm-error`: retrying deterministically re-trips the same refusal, so
    /// the error-requeue machinery must not burn a model call on it every
    /// launch. The deterministic layers (rules/bogofilter) still screen the
    /// message through their own `spam-checked` watermark in SpamPipeline.
    func markReviewedWithoutVerdict(messageID mid: String) async {
        try? await notmuch.tag(add: ["llm-reviewed"], matching: NotmuchClient.idTerm(mid),
                               lane: .background)
    }

    /// Self-heal after a tag wipe: any id whose verdict survives in the persisted
    /// store (llm-verdicts.json) was already reviewed — re-apply its `llm-*` tags
    /// from the store, batched, with NO model calls, and drop it from the pass.
    /// Returns the ids that genuinely need a model review. Reviewed state lives
    /// as notmuch tags and a maildir re-download erases them (the 2026-07-10
    /// event re-classified weeks of already-corrected mail); the store is the
    /// durable watermark the tags failed to be.
    private func healPersistedVerdicts(_ ids: [String]) async -> [String] {
        struct Bucket: Hashable { let spam: Bool; let user: Bool }
        var virgin: [String] = []
        var buckets: [Bucket: [String]] = [:]
        for mid in ids {
            let entry = llmActivity.byMessage[mid]
            guard let spam = AppState.persistedVerdict(entry) else { virgin.append(mid); continue }
            buckets[Bucket(spam: spam, user: entry?.userDecided == true), default: []].append(mid)
        }
        var healed = 0
        for (bucket, mids) in buckets {
            var add = ["llm-reviewed", bucket.spam ? "llm-spam" : "llm-ham"]
            if bucket.user { add.append("llm-user") }
            for start in stride(from: 0, to: mids.count, by: 200) {
                var sel = AppState.idSelector(Array(mids[start..<min(start + 200, mids.count)]))
                if !bucket.user { sel += " and not tag:llm-user" }   // never clobber a live user tag
                try? await notmuch.tag(add: add, remove: [bucket.spam ? "llm-ham" : "llm-spam"],
                                       matching: sel, lane: .background)
            }
            healed += mids.count
        }
        if healed > 0 {
            DebugLog.log("assistant: healed \(healed) already-reviewed message(s) from the verdict store — no model calls")
        }
        // Re-apply Flock tags too: a maildir re-download erases `kind/*` like it does
        // `llm-*`. Bucket by kind and batch — no model calls. Legacy entries (pre-kind
        // field) fold their old free-text category through the normalizer.
        await reapplyKindTags(ids)
        return virgin
    }

    /// Batch-apply the `kind/<slug>` tag for each id whose stored verdict implies a
    /// nestable kind — shared by heal (after a tag wipe) and the one-time backlog
    /// backfill. No model calls; mutually exclusive per message.
    func reapplyKindTags(_ ids: [String]) async {
        var auto: [String: [String]] = [:]     // model / legacy kinds
        var user: [String: [String]] = [:]     // user-chosen (re-stamped kind-user)
        for mid in ids {
            guard let entry = llmActivity.byMessage[mid],
                  let slug = Self.persistedKindSlug(entry) else { continue }
            if entry.kindUserDecided == true { user[slug, default: []].append(mid) }
            else { auto[slug, default: []].append(mid) }
        }
        for (slug, mids) in user { await applyKindBucket(slug, mids, userDecided: true) }
        for (slug, mids) in auto { await applyKindBucket(slug, mids, userDecided: false) }
    }

    /// Batch-tag one kind slug over `mids` (200/write). Automatic writes never clobber a
    /// `kind-user` message; user-decided writes re-stamp `kind-user` unconditionally.
    private func applyKindBucket(_ slug: String, _ mids: [String], userDecided: Bool) async {
        let others = MailKind.allCases.map(\.tag).filter { $0 != "kind/\(slug)" }
        let add = userDecided ? ["kind/\(slug)", "kind-user"] : ["kind/\(slug)"]
        for start in stride(from: 0, to: mids.count, by: 200) {
            var sel = AppState.idSelector(Array(mids[start..<min(start + 200, mids.count)]))
                + " and not tag:spam and not tag:deleted"   // a kind never belongs on spam/trashed mail
            if !userDecided { sel += " and not tag:kind-user" }
            try? await notmuch.tag(add: add, remove: others, matching: sel, lane: .background)
        }
    }

    /// The nestable kind slug an activity entry should carry, or nil — from the
    /// stored `kind`, else folded from the legacy free-text `category` (non-spam only).
    static func persistedKindSlug(_ entry: LLMActivity?) -> String? {
        guard let entry, entry.verdict != "spam" else { return nil }
        if let k = entry.kind, let kind = MailKind(rawValue: k), kind.nestable { return kind.rawValue }
        if let cat = entry.category, let kind = MailKind.normalize(cat), kind.nestable { return kind.rawValue }
        return nil
    }

    /// One-time backlog migration (runs once per install): the pre-taxonomy verdict
    /// store holds a mail-kind only as legacy free-text `category`. Fold each non-spam
    /// entry into a canonical MailKind, write its `kind/<slug>` tag, and stamp the slug
    /// back onto the store — lighting up the Flocks for existing mail with zero model
    /// calls. Idempotent; guarded by a UserDefaults flag.
    func backfillKindTagsIfNeeded() async {
        let key = "flocksKindBackfillV1"
        guard !AppDefaults.store.bool(forKey: key) else { return }
        let ids = Array(llmActivity.byMessage.keys)
        if !ids.isEmpty {
            await reapplyKindTags(ids)
            let slugByMessage = ids.reduce(into: [String: String]()) { map, mid in
                if let slug = Self.persistedKindSlug(llmActivity.byMessage[mid]) { map[mid] = slug }
            }
            llmActivity.stampKinds(slugByMessage)
            hooks.bumpInboxVersion()
            DebugLog.log("assistant: backfilled Flock (kind/*) tags for \(slugByMessage.count) of \(ids.count) stored verdict(s) — no model calls")
        }
        AppDefaults.store.set(true, forKey: key)
    }

    /// Explicit, deliberate reset: forget every assistant decision — remove the
    /// `llm-*` tags from the DB AND wipe the reason store. Nothing else clears them.
    func resetAssistantDecisions() {
        Task {
            try? await notmuch.tag(remove: ["llm-reviewed", "llm-spam", "llm-ham", "llm-user"], matching: "tag:llm-reviewed")
            try? await notmuch.tag(remove: ["llm-error"], matching: "tag:llm-error")   // let errored mail re-process
            // Strip every Flock tag (incl. the user-choice marker) — the reset forgets
            // all assistant decisions. Sender→kind RULES persist (like sender spam rules).
            let kindTags = MailKind.allCases.map(\.tag) + ["kind-user"]
            try? await notmuch.tag(remove: kindTags, matching: kindTags.map { "tag:\($0)" }.joined(separator: " or "))
            llmActivity.reset()
            hooks.bumpInboxVersion()
        }
    }

    // MARK: - Corrections (prompt-based learning)

    /// Record a correction from the Assistant view: teach the model its verdict
    /// was wrong, optionally with the user's own reason. Fed into the system
    /// prompt (prompt-based learning), applied on the next classification.
    func correctAssistant(_ entry: LLMActivity, note: String? = nil) {
        // The verdict was wrong → record the opposite as the user's ruling.
        let userSaysSpam = entry.verdict != "spam"
        let sender = MailSender.extractAddress(entry.from) ?? entry.from.lowercased()
        guard !sender.isEmpty else { return }
        let subject = entry.subject.isEmpty ? "(no subject)" : entry.subject
        let why = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        let correction = AssistantCorrection(sender: sender,
                                             domain: MailSender.domain(of: sender) ?? "",
                                             isSpam: userSaysSpam, subject: subject,
                                             reason: (why?.isEmpty ?? true) ? nil : why,
                                             date: Date())
        migrateCorrectionsIfNeeded()
        // Replace-per-(sender, subject) and the 200-newest cap are enforced
        // by the store itself.
        corrections.record(correction)
        learnedCorrectionCount = corrections.count
    }

    func clearAssistantCorrections() {
        migrateCorrectionsIfNeeded()
        corrections.clear()
        learnedCorrectionCount = 0
    }

    /// Reconcile the assistant's record with a user spam/not-spam decision — the user is
    /// ground truth: flip the recorded verdict, teach the model when it had disagreed,
    /// and persist the llm-* tags so list badge, activity log, and DB all agree. Invoked
    /// by AppState's mail-event subscriber, never directly (so it runs no matter the trigger).
    func reconcileAssistant(messageIDs ids: [String], spam: Bool, reason: String?) {
        for mid in ids {
            if let entry = llmActivity.byMessage[mid],
               (entry.verdict == "spam") != spam,               // the model had it backwards
               AppState.teachableVerdict(entry.verdict) {       // only real decisions teach — never error/abstain
                correctAssistant(entry, note: reason)           // teach it (reads the ORIGINAL verdict)
            }
            llmActivity.setUserDecision(messageID: mid, spam: spam)
            // Deciding on a message the assistant never reviewed upserts a
            // placeholder entry with no from/subject — a blank row in the
            // activity list. Backfill the headers from the message file.
            if llmActivity.byMessage[mid]?.from.isEmpty ?? false {
                Task { await backfillActivityHeaders(messageID: mid) }
            }
            Task { await applyLLMTags(messageID: mid, spam: spam, userDecided: true) }
        }
    }

    /// Force a fresh review of specific messages on the TRUSTED path — the "Not Spam"
    /// rescue path. Mail already reviewed (as spam) is skipped by the auto-pass, so it
    /// never earns a Flock; `reviewTrusted` assigns a kind + a trusted verdict and
    /// NEVER spam-scans or auto-files, so a just-rescued message can't bounce back.
    /// Bounded to `ids`; the kind write's own guard skips anything still tagged
    /// spam/deleted, and a hand-chosen Flock (`kind-user`) is never clobbered.
    /// Re-review rescued (Not Spam) mail on the trusted path so it earns a Flock.
    /// Runs async after the rescue publishes — by which point the rescue MOVE may
    /// already have relocated the maildir file out of Spam. The message-id is the
    /// durable handle: use the event's captured pre-move path only while it's still
    /// on disk, and otherwise resolve where the file landed by id. Trusting the
    /// captured path alone silently no-oped every time the move won the race —
    /// `reviewTrusted`'s `extract` returned nil, so no model call, no Flock, no
    /// summary, nothing logged (field find 2026-08-06: a "Clear Health" rescue was
    /// never re-reviewed — its file had already moved to INBOX). An earlier fix
    /// (9675a0a) swapped id→file for the OPPOSITE race; the real answer is to try
    /// both, because mbsync and `notmuch new` run paired — once the file has
    /// physically moved, notmuch already knows its new path.
    func reviewMessages(ids: [String], files: [String]) async {
        guard llm.isConfigured, !ids.isEmpty else { return }
        let classifier = classifier(mode: .previewOnly, summaries: llm.summaries)
        // Captured paths keyed by id — a fast hint, trusted only while on disk.
        let hintByID = Dictionary(
            files.compactMap { f in MaildirMessage.messageID(fromFile: f).map { ($0, f) } },
            uniquingKeysWith: { first, _ in first })
        var seen = Set<String>()
        for mid in ids where seen.insert(mid).inserted {   // one review per message
            guard let file = await reviewFile(id: mid, hint: hintByID[mid]) else {
                // Never silent (the 0.0.59/0.0.60 drops were): the launch heal
                // (healDroppedRescues) re-runs anything that ends here.
                DebugLog.warn("not-spam re-review: no readable file for \(mid) after retries — flock/summary skipped; will heal next launch")
                continue
            }
            guard !excludedFiles([file]) else { continue }
            llmActivity.beginProcessing(mid)
            await classifier.reviewTrusted(file: file)
            llmActivity.endProcessing(mid)
        }
        hooks.bumpInboxVersion()
    }

    /// Once per launch: re-run the trusted re-review for user-rescued (Not Spam)
    /// mail that never earned a Flock. A COMPLETED re-review always records a
    /// kind on the activity entry (`.other` included), so `kind == nil` on a
    /// user-ham entry reliably means the re-review was dropped — the
    /// 0.0.59/0.0.60 rescue races left exactly this state in the field (Breck,
    /// Airbnb, …): stale spam-scan summary showing, no flock glyph. Bounded by
    /// `rescuedWithoutKind`'s cap; files resolve at rest, so no race here.
    func healDroppedRescues() {
        guard llm.isConfigured, !healedRescuesThisLaunch else { return }
        healedRescuesThisLaunch = true
        Task {
            // The launch heal reads the DURABLE store — wait for the 0.0.64
            // async prewarm, or an empty-because-loading read would silently
            // skip this launch's heal.
            await llmActivity.ready()
            let dropped = llmActivity.rescuedWithoutKind()
            guard !dropped.isEmpty else { return }
            DebugLog.log("assistant: healing \(dropped.count) rescued message(s) that never earned a Flock")
            await reviewMessages(ids: dropped, files: [])
        }
    }

    /// The current maildir file for a message being re-reviewed. The rescue's
    /// LOCAL move can outrun both the captured `hint` AND notmuch's index —
    /// notmuch serves the stale pre-move path until the post-rescue reindex
    /// lands, about a dozen seconds later (0.0.60 field find: Breck's re-review
    /// resolved a dead path, extract failed, and the flock/summary silently
    /// never arrived — the third face of the same race). So resolution trusts
    /// nothing but the disk: use the hint only while it exists, accept a
    /// notmuch path only if it EXISTS, and otherwise wait out the reindex with
    /// a bounded retry. nil only when the message is truly gone.
    // main-actor I/O: one stat per candidate path (1–3), on a background assistant pass between awaits.
    func reviewFile(id: String, hint: String?, attempts: Int = 12,
                    retryDelay: Duration = .seconds(2.5)) async -> String? {
        for attempt in 0..<max(1, attempts) {
            if attempt > 0 { try? await Task.sleep(for: retryDelay) }
            if let hint, FileManager.default.fileExists(atPath: hint) { return hint }
            let paths = (try? await notmuch.files(matching: NotmuchClient.idTerm(id),
                                                  lane: .background)) ?? []
            if let live = paths.first(where: { FileManager.default.fileExists(atPath: $0) }) {
                return live
            }
        }
        return nil
    }

    /// Fill an activity entry's empty from/subject from the message file (the
    /// `setUserDecision` placeholder path — the 0.0.39 blank-row fix).
    private func backfillActivityHeaders(messageID mid: String) async {
        guard let file = (try? await notmuch.files(matching: NotmuchClient.idTerm(mid),
                                                   limit: 1, lane: .background))?.first,
              let msg = LLMClassifier.extract(file) else { return }
        llmActivity.fillHeaders(messageID: mid, from: msg.from, subject: msg.subject)
    }

    // MARK: - Passes

    /// Dry-run the assistant over the most recent inbox messages so the user can
    /// see what it WOULD do (logged to the Assistant view) without changing any
    /// mail. Always observe-only, regardless of the live setting.
    func previewLLM(count: Int = 20) async {
        let inboxClause = folders.inboxFolderClause()
        guard !inboxClause.isEmpty, llm.isConfigured, !llmBusy else { return }
        llmPreviewing = true
        defer { llmPreviewing = false }
        // Already-reviewed state lives in the DB (`tag:llm-reviewed`), so repeated
        // previews ADVANCE to the next unreviewed batch — and survive a log clear.
        // Canonical ids, one file per message (never per-copy re-classification),
        // and anything with a persisted verdict is healed, not re-reviewed.
        let ids = (try? await notmuch.messageIDs(
            matching: "tag:inbox and (\(inboxClause)) and not tag:llm-reviewed\(exclusionClause())",
            limit: count)) ?? []
        let pending = await healPersistedVerdicts(ids)
        guard !pending.isEmpty else { hooks.bumpInboxVersion(); return }
        let pairs = AppState.orderedPairs(ids: pending,
                                          pairs: (try? await notmuch.firstFiles(forMessageIDs: pending)) ?? [])
        // Claim the batch so the list can show what's waiting on this pass; the
        // defer covers every exit, so no row is left wearing a stale dot.
        llmActivity.enqueue(pairs.map(\.0))
        defer { llmActivity.clearQueue() }
        let classifier = classifier(mode: .previewOnly)
        for (mid, file) in pairs {
            llmActivity.beginProcessing(mid)
            defer { llmActivity.endProcessing(mid) }   // per ITERATION, including the continues below
            if excludedFiles([file]) { continue }           // drafts/authored mail: belt-and-braces
            if await skipIfRuled(file, classifier) { continue }   // ruled senders bypass the model
            _ = await classifier.classify(file: file)
        }
        hooks.bumpInboxVersion()   // surface the new llm-* tags in the list
    }

    /// On-demand "Summarize recent" — fills summaries onto the newest `count` inbox
    /// messages, INCLUDING ones the auto-passes already reviewed (which they otherwise
    /// skip via the `llm-reviewed` watermark). Already-reviewed mail just gets a cheap
    /// summary-only call attached to its entry; never-reviewed mail is reviewed in
    /// PREVIEW mode (verdict + summary logged, but nothing is auto-moved to Spam) so a
    /// summarize request can't surprise-file mail. Bounded and user-initiated.
    /// `scope` = summarize whatever the user is looking at (the list's
    /// effective query — a nest, Snoozed, a folder, a search) instead of the
    /// default inbox. Same standard exclusions as the list, so "this view"
    /// means exactly the rows on screen.
    func summarizeRecent(count: Int = 20, scope: NotmuchQuery? = nil) async {
        guard llm.isConfigured, llm.summaries, !llmBusy else { return }
        // Busy flag BEFORE the first await — the old post-await set left a window
        // where a second pass could slip past the guard and double-dispatch.
        llmSummarizing = true
        defer { llmSummarizing = false }
        let selector: String
        if let scope {
            selector = NotmuchClient.excluding(scope, includeSnoozed: hooks.isExplicitSearch())
        } else {
            let inboxClause = folders.inboxFolderClause()
            guard !inboxClause.isEmpty else { return }
            selector = "tag:inbox and (\(inboxClause))"
        }
        guard (try? await llm.makeSummaryClient().test()) != nil else {
            DebugLog.log("assistant: summarize-recent skipped — model unreachable")
            return
        }
        // Canonical ids + one file per message: Gmail's duplicate copies (INBOX +
        // All Mail) otherwise cost two calls each — and flipped verdicts.
        // Undecided suspects are excluded from the summarize pass too (0.0.63
        // posture: nothing summarizes until Spam?/Not Spam is answered). The
        // classify pass keeps seeing them — this clause is summary-only.
        let ids = (try? await notmuch.messageIDs(
            matching: "(\(selector)) and not tag:suspected-spam" + exclusionClause(),
            limit: count)) ?? []
        let pairs = AppState.orderedPairs(ids: ids,
                                          pairs: (try? await notmuch.firstFiles(forMessageIDs: ids)) ?? [])
        let classifier = classifier(mode: .previewOnly, summaries: true)
        // Claim the batch so the rows the user just asked about show they're on it.
        llmActivity.enqueue(pairs.map(\.0))
        defer { llmActivity.clearQueue() }
        // Explicit, bounded action → always (re)generate, so it also refreshes existing
        // summaries (e.g. after a prompt/model change). The auto-pass still skips
        // already-reviewed mail, so this is the only path that re-summarizes.
        for (mid, file) in pairs {
            llmActivity.beginProcessing(mid)
            defer { llmActivity.endProcessing(mid) }   // per ITERATION, including the continue below
            if excludedFiles([file]) { continue }   // drafts/authored mail: belt-and-braces
            if llmActivity.byMessage[mid] != nil {
                // Reviewed already (or user-decided) → refresh just the summary on
                // the existing entry. Per-message → no thread context (attribution bleed).
                if let summary = await classifier.summary(file: file, threadContext: nil) {
                    llmActivity.setSummary(messageID: mid, summary: summary)
                }
            } else {
                let context = await threadContext(forFile: file)
                if !(await skipIfRuled(file, classifier, threadContext: context)) {
                    // Never reviewed (and not ruled) → preview-review for verdict + summary.
                    _ = await classifier.classify(file: file, threadContext: context)
                }
            }
        }
        hooks.bumpInboxVersion()
    }

    /// Automatically review recent inbox mail the assistant hasn't seen yet — mail
    /// that landed while the Mac was asleep, or that a failed/skipped LLM pass left
    /// behind. The durable `llm-reviewed` tag is the watermark, so this resumes
    /// exactly where it left off and never re-reviews a message. Runs in the user's
    /// configured mode (Full auto files spam for real; Confirm-first queues it). It's
    /// bounded to recent mail and a small per-pass cap so it can't stampede the model
    /// on a huge backlog — successive syncs work through it. (Older history is left
    /// for the on-demand "Scan" button.) Called after each sync's classification pass.
    func catchUpAssistant() async {
        // The catch-up dedupes against the durable verdict store (already-
        // reviewed mail is re-tagged, never re-classified) — wait for the
        // 0.0.64 async prewarm so an empty-because-loading store can't send
        // weeks of reviewed mail back to the model.
        await llmActivity.ready()
        // One-time: fold pre-taxonomy verdicts into Flock (kind/*) tags before the
        // config guard, so the backlog migrates even on a sync where nothing new
        // needs classifying. Idempotent and self-guarding.
        await backfillKindTagsIfNeeded()
        // Every skip states its reason: "new mail never gets a badge" is
        // undiagnosable when the pass declines silently (field find 2026-07-15 —
        // summaries kept working via summarize-on-view, so the assistant LOOKED
        // alive while classification never ran). Config-state skips log once per
        // launch (they'd repeat every sync); transient ones log each time.
        guard llm.isConfigured else { return }
        // Heal dropped rescues before the spam-detection gate: the rescue
        // re-review is the TRUSTED path, wanted even when spam scanning is off.
        healDroppedRescues()
        guard llm.spamDetection else {
            if !loggedSpamDetectionOff {
                loggedSpamDetectionOff = true
                DebugLog.log("assistant: catch-up skipped — spam detection is OFF (Settings ▸ Assistant); new mail gets no verdicts")
            }
            return
        }
        guard !llmBusy else {
            DebugLog.log("assistant: catch-up skipped — another assistant pass is still running")
            return
        }
        // Busy flag BEFORE the first await — the old post-await set left a window
        // where a second entrant (previewLLM, another catch-up) could slip past
        // the guard and interleave with this pass.
        llmPreviewing = true
        defer { llmPreviewing = false }
        // ONE automatic second chance per launch for errored mail (0.0.39,
        // field finding): `llm-error` mostly marks TIMEOUT-class failures
        // against a busy model box, and the catch-up window excluding the tag
        // forever meant they never self-healed — two errors sat for days with
        // Retry as the only door. Clearing the tag once per launch re-queues
        // them through the normal bounded pass (backlog cap, 25/pass,
        // reachability probe), so a chronically unparseable message costs at
        // most one extra call per launch, while a bad-afternoon timeout heals
        // on the next restart. The per-row Retry button is unchanged.
        if !requeuedErrorsThisLaunch {
            requeuedErrorsThisLaunch = true
            try? await notmuch.tag(remove: ["llm-error"], matching: "tag:llm-error", lane: .background)
        }
        guard let window = catchUpWindowSelector() else {
            DebugLog.log("assistant: catch-up skipped — no inbox-role folders resolved")
            return
        }
        // Canonical message-ids, NOT files: Gmail keeps 2+ files per message
        // (INBOX + All Mail), and iterating files classified the same message once
        // per copy — a nondeterministic model then flipped its own verdict on the
        // second call, silently overwriting the first (and looking like it
        // "forgot" a correction). One id = one review.
        let unreviewed: [String]   // newest-first
        do {
            unreviewed = try await notmuch.messageIDs(matching: window, lane: .background)
        } catch {
            // A failing window query used to collapse to "empty" and exit without a
            // trace — indistinguishable from a clean zero (the 2026-07-16 bundle hunt).
            DebugLog.log("assistant: catch-up skipped — window query failed: \(error)")
            return
        }
        guard !unreviewed.isEmpty else {
            // Steady state on a caught-up store — log once per launch, not per sync.
            if !loggedEmptyWindow {
                loggedEmptyWindow = true
                DebugLog.log("assistant: catch-up window matched 0 unreviewed message(s) — nothing to classify (logged once per launch)")
            }
            return
        }
        loggedEmptyWindow = false   // work appeared — a later persistent 0 is news again
        // Self-heal from the persisted verdict store first (no model calls): mail
        // that was already reviewed but lost its tags (a maildir re-download wipes
        // every notmuch tag) is re-tagged from llm-verdicts.json, not re-classified.
        var pending = await healPersistedVerdicts(unreviewed)
        guard !pending.isEmpty else {
            DebugLog.log("assistant: catch-up — all \(unreviewed.count) unreviewed message(s) healed from the verdict store, no model calls")
            return
        }
        // Draw a HARD line on the backlog. Newest-first, so when the un-reviewed pile is
        // bigger than the cap (first enable, a reset, or a long sleep), only the most
        // recent `assistantBacklogCap` are ever sent to the model — everything older is
        // silently watermarked `llm-reviewed` (no model call, no verdict, no badge). This
        // is what stops the assistant from sweeping the whole history generating runaway
        // summaries/verdicts; ongoing new mail still flows through normally afterward.
        if pending.count > AppState.assistantBacklogCap {
            let excessIDs = Array(pending.dropFirst(AppState.assistantBacklogCap))
            for start in stride(from: 0, to: excessIDs.count, by: 200) {
                let sel = AppState.idSelector(Array(excessIDs[start..<min(start + 200, excessIDs.count)]))
                try? await notmuch.tag(add: ["llm-reviewed"], matching: sel, lane: .background)   // skip, don't scan
            }
            DebugLog.log("assistant: backlog capped — watermarked \(excessIDs.count) older message(s) without scanning")
            pending = Array(pending.prefix(AppState.assistantBacklogCap))
        }
        let scanIDs = Array(pending.prefix(AppState.assistantPassLimit))   // process the newest up-to-25 this pass
        // If the model is unreachable, skip the whole pass — don't hammer it (or
        // spam the log with errors) every sync. We retry cleanly on the next sync.
        guard (try? await llm.makeClient().test()) != nil else {
            DebugLog.log("assistant: catch-up skipped — model unreachable")
            return
        }
        let pairs = AppState.orderedPairs(ids: scanIDs,
                                          pairs: (try? await notmuch.firstFiles(forMessageIDs: scanIDs, lane: .background)) ?? [])
        // Claim the batch AFTER the reachability probe above — a pass that bails
        // before making a single call should never have shown a queue at all. The
        // defer covers the mid-pass `break` (model went away), which is exactly the
        // case where rows would otherwise keep a dot for a pass that stopped.
        llmActivity.enqueue(pairs.map(\.0))
        defer { llmActivity.clearQueue() }
        let classifier = classifier(mode: llm.mode)
        for (mid, capturedFile) in pairs {
            llmActivity.beginProcessing(mid)
            defer { llmActivity.endProcessing(mid) }   // per ITERATION, incl. the continues/break below
            // Re-resolve a path that died under us: reading a message renames its
            // maildir file (the seen-flag rename), and workflows/spam routing move
            // files too — the paths captured above can be seconds old by now.
            // Classifying the dead path bailed silently pre-call and earned a
            // bogus `llm-error` with no badge (2026-07-14 field find: it hit
            // exactly the mail the user clicks the moment it arrives).
            let file = await resolveReadableFile(messageID: mid, captured: capturedFile)
            if excludedFiles([file]) { continue }   // drafts/authored mail: belt-and-braces
            // A reply summarizes to nothing without its thread ("Re: dinner" —
            // what dinner?), so every call gets earlier-thread context when there is any.
            let context = await threadContext(forFile: file)
            if await skipIfRuled(file, classifier, threadContext: context) { continue }   // ruled = no scan
            let verdict = await classifier.classify(file: file, threadContext: context)
            // Full auto: a spam verdict is filed for real. Source .automatic so the
            // event listeners don't train on the model's own decision (feedback loop).
            if llm.mode == .fullAuto, let v = verdict, v.isSpam { hooks.markSpam(mid, nil, .automatic) }
            // A clean verdict tags `llm-reviewed` via onVerdict; an ABSTAIN (the
            // model declined the content) tags it via onAbstain — done either way,
            // and an abstain must never fall through to the llm-error path below
            // (a retry re-trips the same refusal; rules/bogofilter still screen it).
            let v = llmActivity.byMessage[mid]?.verdict
            if v == "spam" || v == "ham" || v == "abstain" { continue }
            // No verdict. Distinguish a TRANSIENT outage (the Ollama box dropped mid-pass —
            // exactly what once left a call hanging ~49 min) from a real per-message failure
            // the model can't parse. If the model just went unreachable, stop and leave these
            // un-reviewed so the next sync retries them; don't poison them with `llm-error`
            // (which the catch-up query excludes forever). Only a genuine parse failure on a
            // reachable model earns `llm-error`.
            if (try? await llm.makeClient().test()) == nil {
                DebugLog.log("assistant: catch-up halted — model unreachable mid-pass; leaving \(mid) for retry")
                break
            }
            try? await notmuch.tag(add: ["llm-error"], matching: NotmuchClient.idTerm(mid), lane: .background)
            recordErrorState(messageID: mid, file: file)
        }
        // No trailing inboxVersion bump: a filed spam already bumps via applySpamLabel
        // (per decision), and ham/error verdicts are badge-only — they reach the list
        // through the activity log's revision → rebuildVerdicts (visible rows only).
        // The old unconditional bump made every ham-only pass — the steady-state
        // common case — re-query the whole list for tag changes it can't even show.
    }

    // MARK: - One-time heals of stored results

    /// Re-check what earlier versions STORED against fixes that only guard new
    /// work: summaries that fail the 0.0.86 truth checks (`SummaryHealPass`),
    /// and spam votes cast on an undecoded base64 body (`Base64RejudgePass`).
    /// Called after each sync's catch-up; every pass is versioned, runs once per
    /// install, and is a cheap no-op afterwards.
    func healStoredResultsIfNeeded() async {
        guard !healingStoredResults else { return }
        healingStoredResults = true
        defer { healingStoredResults = false }
        await SummaryHealPass(notmuch: notmuch, log: llmActivity).runIfNeeded()
        await rejudgeBase64VerdictsIfNeeded()
    }

    /// The re-judge needs the model, so it waits for one: configured, spam
    /// detection on, nothing else holding the model box, and reachable. Any
    /// unmet condition leaves the pass unstamped for a later sync. The user's
    /// mode is kept for the record, but nothing is filed — a ham re-verdict
    /// only clears `llm-spam` through the verdict-tag write.
    private func rejudgeBase64VerdictsIfNeeded() async {
        guard !Base64RejudgePass.isDone, llm.isConfigured, llm.spamDetection, !llmBusy else { return }
        llmPreviewing = true   // the one busy gate, set before the first await
        defer { llmPreviewing = false }
        guard (try? await llm.makeClient().test()) != nil else { return }
        let rules = senderRules
        let result = await Base64RejudgePass(notmuch: notmuch, log: llmActivity).runIfNeeded(
            classifier: classifier(mode: llm.mode),
            skipSender: { rules.rule(for: $0) != nil || rules.contains($0) },
            isReachable: { (try? await self.llm.makeClient().test()) != nil })
        if let result, result.cleared > 0 { hooks.bumpInboxVersion() }
    }

    // MARK: - Single-message paths

    /// The reader's Summarize / Re-summarize: one summary call for the shown
    /// conversation's top message, with thread context, upserted into the
    /// activity log (creates a summary-only entry for pre-assistant mail).
    /// `messageIDsBeingSummarized` drives the button's spinner state.
    func resummarize(messageID id: String, from: String, subject: String) {
        guard llm.isConfigured, llm.summaries,
              !messageIDsBeingSummarized.contains(id) else { return }
        Task { await summarizeOne(messageID: id, from: from, subject: subject, withThreadContext: true) }
    }

    /// The shared single-summary core (reader button + expand backfill): one
    /// summary call with thread context, spinner state, activity-log upsert.
    /// Skips silently if this message's summary is already in flight.
    /// `withThreadContext`: true ONLY for the reader's conversation-level
    /// summary — a per-message row summary must describe one message, and
    /// thread context bleeds attribution on a small model.
    private func summarizeOne(messageID id: String, from: String, subject: String,
                              withThreadContext: Bool) async {
        guard !messageIDsBeingSummarized.contains(id) else { return }
        llmActivity.beginSummarizing(id)
        defer { llmActivity.endSummarizing(id) }
        // Background per ARCHITECTURE.md rule 2 — no user gesture: reached from
        // the auto expand-backfill (and the reader button, where the model call
        // dominates — a lane park is noise next to it).
        let allFiles = (try? await notmuch.files(matching: NotmuchClient.idTerm(id), lane: .background)) ?? []
        guard let file = allFiles.first else { return }
        // Drafts and the user's AUTHORED mail never reach the model (ruled) —
        // this is the path that once summarized a half-written draft reply.
        // ALL files are checked: the authored evidence (a Sent/Drafts-folder
        // copy) may not be the first file. Inbound mail from the user's own
        // addresses (his infra) is NOT excluded — it carries no such evidence.
        guard !excludedFiles(allFiles) else { return }
        let classifier = LLMClassifier(client: llm.makeClient(),
                                       log: llmActivity, summaries: true,
                                       summaryStyle: llm.summaryStyle, summaryClient: summaryClient)
        let context = withThreadContext ? await threadContext(forFile: file) : nil
        guard let summary = await classifier.summary(file: file, threadContext: context) else { return }
        llmActivity.setSummary(messageID: id, summary: summary,
                               from: from, subject: subject, model: llm.effectiveSummaryModel)
    }

    /// Summarize-on-expand: opening a thread's inline preview backfills
    /// summaries for sub-messages that have none — capped to the NEWEST few
    /// and run sequentially, so expanding a 19-message thread is a handful of
    /// paced calls, not a burst at the model box. Summary-only (no verdicts,
    /// nothing filed).
    func summarizeExpandedThread(_ messages: [ParsedMessage], cap: Int = 5) {
        guard llm.isConfigured, llm.summaries else { return }
        // Drafts and the user's AUTHORED messages in the thread are skipped
        // (ruled) — the backfill once summarized a draft reply mid-composition.
        // Authored = draft/sent tag, D flag, or a Drafts/Sent-folder copy;
        // a RECEIVED message from an own address (his infra) is summarizable.
        let paths = (drafts: folders.draftsFolderPaths(), sent: folders.sentFolderPaths())
        let want = messages
            .sorted { $0.date > $1.date }
            .filter { !AppState.isAuthoredMail(tags: $0.tags, files: $0.filenames,
                                               draftsPaths: paths.drafts, sentPaths: paths.sent) }
            // Undecided suspects are never summarized — the user answers
            // Spam?/Not Spam first (0.0.63 posture; Not Spam drops the tag).
            .filter { !$0.tags.contains("suspected-spam") }
            .filter { llmActivity.byMessage[$0.id]?.summary == nil }
            .prefix(cap)
        guard !want.isEmpty else { return }
        Task {
            // One reachability probe for the whole batch (the per-message path
            // would otherwise retry a down box N times).
            guard (try? await llm.makeSummaryClient().test()) != nil else { return }
            for m in want where llmActivity.byMessage[m.id]?.summary == nil {
                await summarizeOne(messageID: m.id, from: m.from.display, subject: m.subject,
                                   withThreadContext: false)
            }
        }
    }

    /// The message's current on-disk file: the captured path when it still exists,
    /// else a fresh notmuch lookup (notmuch performs the seen-flag rename itself,
    /// so its DB always knows the live name). Falls back to the captured path so
    /// downstream failures stay attributable to a concrete file.
    func resolveReadableFile(messageID mid: String, captured: String) async -> String {
        // main-actor I/O: a single stat of a known path.
        if FileManager.default.fileExists(atPath: captured) { return captured }
        guard let fresh = (try? await notmuch.firstFiles(forMessageIDs: [mid],
                                                         lane: .background))?.first?.file,
              fresh != captured else { return captured }
        DebugLog.log("assistant: file moved mid-pass for \(mid) — re-resolved")
        return fresh
    }

    /// A message the pass couldn't process must leave a durable, VISIBLE mark: the
    /// `llm-error` tag alone renders nothing (no activity entry → no badge), which
    /// made these failures look like "the assistant ignored obvious spam". Records
    /// an error entry (carrying forward any existing summary) unless the message
    /// already has one telling the story. Never outranks a user decision —
    /// `LLMActivityLog.record` enforces that. Internal (not private) for tests:
    /// the mid-pass file-move race can't be interleaved deterministically.
    func recordErrorState(messageID mid: String, file: String) {
        let existing = llmActivity.byMessage[mid]
        if existing?.verdict == "error" { return }   // already visible as an error
        let msg = LLMClassifier.extract(file)
        let reason = msg == nil ? "couldn't read the message file (moved during the scan?)"
                                : "the model returned no verdict"
        llmActivity.record(.init(date: Date(),
                                 from: msg?.from ?? existing?.from ?? "",
                                 subject: msg?.subject ?? existing?.subject ?? "",
                                 messageID: mid, model: llm.model, verdict: "error",
                                 confidence: nil, category: nil, reason: reason,
                                 latencyMs: nil, applied: false,
                                 summary: existing?.summary))
    }

    /// Re-run the assistant on a single errored message (e.g. after a transient outage
    /// left it `llm-error`). Clears the error state, re-classifies, and re-tags
    /// `llm-error` only if it fails again.
    func retryAssistant(_ entry: LLMActivity) {
        guard let mid = entry.messageID, llm.isConfigured else { return }
        guard !retryingMessageIDs.contains(mid) else { return }   // already retrying — ignore re-clicks
        retryingMessageIDs.insert(mid)
        Task {
            defer { retryingMessageIDs.remove(mid) }
            try? await notmuch.tag(remove: ["llm-error"], matching: NotmuchClient.idTerm(mid))
            guard let file = (try? await notmuch.files(matching: NotmuchClient.idTerm(mid), limit: 1))?.first else { return }
            let classifier = classifier(mode: llm.mode)
            // Same ruled-sender bypass as every pass — Retry must not be the one
            // door through which a ruled sender can reach the model again.
            if await skipIfRuled(file, classifier) { hooks.bumpInboxVersion(); return }
            let verdict = await classifier.classify(file: file)
            if llm.mode == .fullAuto, let v = verdict, v.isSpam { hooks.markSpam(mid, nil, .automatic) }
            // An abstain is a terminal outcome, not a failure: no llm-error (the
            // same content re-trips the same refusal — the Rescan chip stays
            // available, but nothing auto-requeues it).
            let v = llmActivity.byMessage[mid]?.verdict
            if v != "spam" && v != "ham" && v != "abstain" {
                try? await notmuch.tag(add: ["llm-error"], matching: NotmuchClient.idTerm(mid))
            }
            hooks.bumpInboxVersion()
        }
    }

    // MARK: - Settings probes

    /// Connection + model check for the Assistant settings screen.
    func testLLM() async -> String {
        do {
            let count = try await llm.makeClient().test()
            if llm.backend == .appleIntelligence {
                return "Apple Intelligence is available — the assistant runs on-device."
            }
            return "Connected — “\(llm.model)” is available (\(count) models installed)."
        } catch {
            return "Failed: \(error.localizedDescription)"
        }
    }

    /// Fetch the server's model list into `availableModels` for the picker.
    func syncLLMModels() async -> String {
        do {
            let models = try await LLMClient(baseURL: llm.baseURL, model: llm.model).availableModels()
            availableModels = models
            return models.isEmpty ? "No models found on the server." : "Found \(models.count) models."
        } catch {
            return "Failed: \(error.localizedDescription)"
        }
    }
}
