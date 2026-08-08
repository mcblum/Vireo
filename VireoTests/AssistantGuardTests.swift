import XCTest
@testable import Vireo

/// The assistant pipeline's correctness guards (see AssistantGuards.swift +
/// LLMActivityLog): user decisions are inviolable, one classification per
/// message (not per file), drafts/own mail stay out of the pipeline, and the
/// persisted verdict store is the durable watermark. Pure seams — no notmuch,
/// no model, no AppState harness.
@MainActor
final class AssistantGuardTests: XCTestCase {

    // MARK: - llm tag write selector (user decisions inviolable, notmuch side)

    func test_automaticTagWriteIsGuardedByUserTag() {
        XCTAssertEqual(AppState.llmTagSelector(messageID: "m@x", userDecided: false),
                       "id:\"m@x\" and not tag:llm-user")
    }

    func test_userTagWriteIsUnconditional() {
        XCTAssertEqual(AppState.llmTagSelector(messageID: "m@x", userDecided: true), "id:\"m@x\"")
    }

    // MARK: - One classification per message (Gmail keeps 2+ files per message)

    func test_orderedPairs_followsCanonicalIDOrder() {
        let pairs = [(id: "b@x", file: "/f/b"), (id: "a@x", file: "/f/a")]
        let out = AppState.orderedPairs(ids: ["a@x", "b@x"], pairs: pairs)
        XCTAssertEqual(out.map(\.id), ["a@x", "b@x"])
        XCTAssertEqual(out.map(\.file), ["/f/a", "/f/b"])
    }

    func test_orderedPairs_oneFilePerMessage() {
        // Duplicate files for one id (INBOX + All Mail; a re-saved draft) → first wins.
        let pairs = [(id: "a@x", file: "/gmail/INBOX/cur/1"),
                     (id: "a@x", file: "/gmail/[Gmail]/All Mail/cur/1")]
        let out = AppState.orderedPairs(ids: ["a@x"], pairs: pairs)
        XCTAssertEqual(out.count, 1)
        XCTAssertEqual(out.first?.file, "/gmail/INBOX/cur/1")
    }

    func test_orderedPairs_dropsIDsWithoutFiles() {
        let out = AppState.orderedPairs(ids: ["gone@x", "a@x"], pairs: [(id: "a@x", file: "/f/a")])
        XCTAssertEqual(out.map(\.id), ["a@x"])
    }

    // MARK: - Persisted-verdict watermark (survives a maildir tag wipe)

    func test_persistedVerdict_realVerdictsSkipTheModel() {
        XCTAssertEqual(AppState.persistedVerdict(verdict("spam")), true)
        XCTAssertEqual(AppState.persistedVerdict(verdict("ham")), false)
        XCTAssertEqual(AppState.persistedVerdict(verdict("trusted")), false)
    }

    func test_persistedVerdict_nonVerdictsStillClassify() {
        XCTAssertNil(AppState.persistedVerdict(nil))                    // never reviewed
        XCTAssertNil(AppState.persistedVerdict(verdict("error")))      // failed review — retryable
        XCTAssertNil(AppState.persistedVerdict(verdict("abstain")))    // model declined — fresh look after a wipe
        XCTAssertNil(AppState.persistedVerdict(verdict("summary")))    // summary-only, never reviewed
    }

    func test_persistedVerdict_honorsUserDecisions() {
        // A user decision persists as a real verdict → healed, never re-classified.
        let log = LLMActivityLog()
        log.setUserDecision(messageID: "m@x", spam: false)
        XCTAssertEqual(AppState.persistedVerdict(log.byMessage["m@x"]), false)
    }

    // MARK: - Draft / authored-mail exclusion (ruled: no classification, no
    // spam processing, no summaries for drafts or mail the user AUTHORED —
    // evidenced by state/location, NEVER by From-address: the user's infra
    // sends inbound mail from his own addresses and must still be scanned)

    func test_exclusionClause_alwaysExcludesDraftAndSentTags() {
        XCTAssertEqual(AppState.assistantExclusionClause(draftsPaths: [], sentPaths: []),
                       " and not tag:draft and not tag:sent")
    }

    func test_exclusionClause_excludesDraftsAndSentFolders() {
        let clause = AppState.assistantExclusionClause(
            draftsPaths: ["work/Drafts", "gmail/[Gmail]/Drafts"],
            sentPaths: ["work/Sent", "gmail/[Gmail]/Sent Mail"])
        XCTAssertEqual(clause,
                       " and not tag:draft and not tag:sent"
                       + " and not (folder:\"work/Drafts\" or folder:\"gmail/[Gmail]/Drafts\""
                       + " or folder:\"work/Sent\" or folder:\"gmail/[Gmail]/Sent Mail\")")
    }

    func test_exclusionClause_neverMatchesOnFromAddress() {
        // THE Synology bug: the clause must contain no from: term — inbound
        // infra mail sent from the user's own account addresses gets scanned.
        let clause = AppState.assistantExclusionClause(draftsPaths: ["work/Drafts"],
                                                       sentPaths: ["work/Sent"])
        XCTAssertFalse(clause.contains("from:"))
    }

    func test_authored_draftTagOrFlagIsExcluded() {
        XCTAssertTrue(AppState.isAuthoredMail(tags: ["draft"], files: [],
                                              draftsPaths: [], sentPaths: []))
        XCTAssertTrue(AppState.isAuthoredMail(tags: [], files: ["/mail/work/INBOX/cur/1:2,DS"],
                                              draftsPaths: [], sentPaths: []))
    }

    func test_authored_sentTagOrSentFolderCopyIsExcluded() {
        MbsyncConfig.maildirRootOverride = "/mail"
        XCTAssertTrue(AppState.isAuthoredMail(tags: ["sent"], files: [],
                                              draftsPaths: [], sentPaths: []))
        // Gmail sent message: first file is the All Mail copy — the Sent-folder
        // copy elsewhere in the list is the authored evidence.
        XCTAssertTrue(AppState.isAuthoredMail(
            tags: [],
            files: ["/mail/gmail/[Gmail]/All Mail/cur/1:2,S",
                    "/mail/gmail/[Gmail]/Sent Mail/cur/1:2,S"],
            draftsPaths: ["gmail/[Gmail]/Drafts"],
            sentPaths: ["gmail/[Gmail]/Sent Mail"]))
    }

    func test_authored_draftsFolderCopyIsExcluded() {
        MbsyncConfig.maildirRootOverride = "/mail"
        XCTAssertTrue(AppState.isAuthoredMail(tags: [], files: ["/mail/work/Drafts/cur/1:2,S"],
                                              draftsPaths: ["work/Drafts"], sentPaths: ["work/Sent"]))
    }

    func test_authored_inboundMailFromOwnAddressIsNOTExcluded() {
        // THE Synology regression: an inbound infra alert (NAS/HA/cron sending
        // as one of the user's own addresses) lives only in INBOX, carries no
        // draft/sent state — it MUST be scanned and summarizable, whatever its
        // From says. (From isn't even an input: location/state is the rule.)
        MbsyncConfig.maildirRootOverride = "/mail"
        XCTAssertFalse(AppState.isAuthoredMail(
            tags: ["inbox", "known", "screened", "spam-checked"],
            files: ["/mail/national/INBOX/cur/1783.31337:2,S"],
            draftsPaths: ["national/Drafts"], sentPaths: ["national/Sent"]))
    }

    func test_authored_ordinaryInboundMailIsNotExcluded() {
        MbsyncConfig.maildirRootOverride = "/mail"
        XCTAssertFalse(AppState.isAuthoredMail(tags: ["inbox", "unread"],
                                               files: ["/mail/gmail/INBOX/cur/2:2,"],
                                               draftsPaths: ["gmail/[Gmail]/Drafts"],
                                               sentPaths: ["gmail/[Gmail]/Sent Mail"]))
    }

    // MARK: - LLMActivityLog: user decisions inviolable (store side)

    private var tempSupport: URL!

    override func setUp() {
        super.setUp()
        tempSupport = FileManager.default.temporaryDirectory
            .appendingPathComponent("assistant-guards-\(UUID().uuidString)")
        BundledTools.supportDirectoryOverride = tempSupport
    }

    override func tearDown() {
        BundledTools.supportDirectoryOverride = nil
        MbsyncConfig.maildirRootOverride = nil
        if let tempSupport { try? FileManager.default.removeItem(at: tempSupport) }
        super.tearDown()
    }

    private func verdict(_ v: String, mid: String = "m@x", summary: String? = nil) -> LLMActivity {
        LLMActivity(date: Date(), from: "a@b.com", subject: "s", messageID: mid,
                    model: "test", verdict: v, confidence: 0.9, category: nil,
                    reason: nil, latencyMs: 1, applied: false, summary: summary)
    }

    func test_modelCannotReflagUserHamAsSpam() {
        let log = LLMActivityLog()
        log.record(verdict("spam"))
        log.setUserDecision(messageID: "m@x", spam: false)   // user: NOT spam
        log.record(verdict("spam"))                          // model tries again
        XCTAssertEqual(log.byMessage["m@x"]?.verdict, "ham")
        XCTAssertEqual(log.byMessage["m@x"]?.userDecided, true)
    }

    func test_modelCannotUnflagUserSpam() {
        let log = LLMActivityLog()
        log.record(verdict("ham"))
        log.setUserDecision(messageID: "m@x", spam: true)    // user: IS spam
        log.record(verdict("ham"))                           // model disagrees later
        XCTAssertEqual(log.byMessage["m@x"]?.verdict, "spam")
        XCTAssertEqual(log.byMessage["m@x"]?.userDecided, true)
    }

    func test_userDecisionUpsertsWhenNeverReviewed() {
        // The store is the durable watermark (tags die with a maildir wipe), so a
        // user decision must be persisted even for mail the assistant never saw.
        let log = LLMActivityLog()
        log.setUserDecision(messageID: "fresh@x", spam: false)
        XCTAssertEqual(log.byMessage["fresh@x"]?.verdict, "ham")
        XCTAssertEqual(log.byMessage["fresh@x"]?.userDecided, true)
        XCTAssertEqual(log.byMessage["fresh@x"]?.resolved, true)
    }

    func test_userDecisionSurvivesReload() async {
        let first = LLMActivityLog()
        first.setUserDecision(messageID: "m@x", spam: false)
        await first.flushPendingWrites()             // row write commits (0.0.64 SQLite store)
        let reloaded = LLMActivityLog()              // re-reads the row store
        await reloaded.ready()                       // prewarm is async since 0.0.64
        XCTAssertEqual(reloaded.byMessage["m@x"]?.verdict, "ham")
        XCTAssertEqual(reloaded.byMessage["m@x"]?.userDecided, true)
    }

    func test_summaryIsAdoptedOntoUserDecidedEntry() {
        // A later automatic pass may still contribute a summary — additive only;
        // the verdict stays the user's.
        let log = LLMActivityLog()
        log.record(verdict("spam"))
        log.setUserDecision(messageID: "m@x", spam: false)
        log.record(verdict("spam", summary: "Weekly recipes newsletter"))
        XCTAssertEqual(log.byMessage["m@x"]?.verdict, "ham")
        XCTAssertEqual(log.byMessage["m@x"]?.summary, "Weekly recipes newsletter")
    }

    private func trusted(mid: String = "m@x", summary: String?, kind: String?) -> LLMActivity {
        LLMActivity(date: Date(), from: "a@b.com", subject: "s", messageID: mid,
                    model: "test", verdict: "trusted", confidence: nil, category: nil,
                    reason: "trusted sender", latencyMs: 1, applied: false,
                    summary: summary, kind: kind)
    }

    func test_trustedReReviewMergesOntoUserHam() {
        // The Not-Spam rescue flow (field find 2026-08-06): the user rescues a
        // flagged message, then the trusted re-review lands its summary + kind.
        // The old guard discarded that wholesale — the row wore the STALE SPAM
        // REASON forever, with no flock glyph. A trusted result AGREES with the
        // user's ham call, so it must merge: fresh summary/kind/reason adopted,
        // verdict and userDecided untouched.
        let log = LLMActivityLog()
        log.record(LLMActivity(date: Date(), from: "a@b.com", subject: "s",
                               messageID: "m@x", model: "test", verdict: "spam",
                               confidence: 0.9, category: nil,
                               reason: "unsolicited promo blast", latencyMs: 1,
                               applied: false))
        log.setUserDecision(messageID: "m@x", spam: false)      // the rescue
        log.record(trusted(summary: "Getaway ideas for Spring Green",
                           kind: "notification"))                // the re-review
        let e = log.byMessage["m@x"]
        XCTAssertEqual(e?.verdict, "ham", "the user's call is untouched")
        XCTAssertEqual(e?.userDecided, true)
        XCTAssertEqual(e?.summary, "Getaway ideas for Spring Green")
        XCTAssertEqual(e?.kind, "notification", "the flock glyph's source")
        XCTAssertEqual(e?.reason, "trusted sender", "the stale spam reason is gone")
    }

    func test_rescuedWithoutKind_selectsOnlyDroppedRescues() {
        // The launch heal's roster: user-ham entries with no kind = rescues whose
        // trusted re-review was dropped by the 0.0.59/0.0.60 races. Everything
        // else — completed re-reviews, user-spam calls, automatic hams — stays out.
        let log = LLMActivityLog()
        log.record(verdict("spam", mid: "drop@x"))
        log.setUserDecision(messageID: "drop@x", spam: false)      // rescue, review dropped
        log.record(verdict("spam", mid: "done@x"))
        log.setUserDecision(messageID: "done@x", spam: false)
        log.record(trusted(mid: "done@x", summary: "s", kind: "newsletter"))  // completed
        log.record(verdict("ham", mid: "spam@x"))
        log.setUserDecision(messageID: "spam@x", spam: true)       // user said SPAM
        log.record(verdict("ham", mid: "auto@x"))                  // automatic, not a rescue
        XCTAssertEqual(log.rescuedWithoutKind(), ["drop@x"])
    }

    func test_trustedReReviewNeverFollowsUserSpam_orOverridesUserFlock() {
        let log = LLMActivityLog()
        // User said SPAM: a trusted entry contradicts — discarded wholesale.
        log.record(verdict("ham", mid: "s@x"))
        log.setUserDecision(messageID: "s@x", spam: true)
        log.record(trusted(mid: "s@x", summary: "nope", kind: "newsletter"))
        XCTAssertEqual(log.byMessage["s@x"]?.verdict, "spam")
        XCTAssertNil(log.byMessage["s@x"]?.kind)

        // User chose the Flock: the merge adopts summary but keeps their kind.
        log.record(verdict("spam", mid: "k@x"))
        log.setUserDecision(messageID: "k@x", spam: false)
        log.setUserKind(messageID: "k@x", slug: "personal")
        log.record(trusted(mid: "k@x", summary: "fresh", kind: "newsletter"))
        XCTAssertEqual(log.byMessage["k@x"]?.kind, "personal",
                       "a user-chosen Flock outranks the re-review")
        XCTAssertEqual(log.byMessage["k@x"]?.kindUserDecided, true)
        XCTAssertEqual(log.byMessage["k@x"]?.summary, "fresh")
    }

    func test_normalReviewStillReplaces() {
        // Without a user decision, a re-review replaces the entry as before.
        let log = LLMActivityLog()
        log.record(verdict("ham"))
        log.record(verdict("spam"))
        XCTAssertEqual(log.byMessage["m@x"]?.verdict, "spam")
    }
}

/// Who a spam decision's SOURCE lets react (MailEventSource) — the seam where
/// a workflow `markSpam` action meets the assistant's "user decisions are
/// inviolable" contract. RULED 2026-07-12: the user's explicit not-spam
/// decision outranks a workflow rule —
///
///  - a workflow decision still TRAINS classifiers like a click (WORKFLOWS.md
///    §4 — the user authored the rule); only the app's own `.automatic`
///    verdicts skip (training on them is a feedback loop);
///  - but a workflow markSpam SKIPS any message carrying the user's explicit
///    not-spam decision, checked against BOTH the live `llm-user`/`llm-ham`
///    tags and the durable llm-verdicts.json record (either blocks — a tag
///    wipe or a lost store must not reopen the hole), leaving the receipt
///    below and training nothing (markSpam is never called for a skip, so no
///    spamDecision event ever publishes).
///
/// The guard lives at markSpam EXECUTION (`executeWorkflow`'s action case +
/// `workflowMarkSpamBlocked`), not per-origin — live arrival, scheduled
/// sweeps, reminder wakes, retroactive apply, and manual runs all inherit it.
/// The reverse direction needs no guard: there is no workflow un-spam action.
@MainActor
final class SpamDecisionSourceTests: XCTestCase {

    private func entry(_ verdict: String, userDecided: Bool? = nil) -> LLMActivity {
        LLMActivity(date: Date(), from: "a@b.com", subject: "s", messageID: "m@x",
                    model: "test", verdict: verdict, confidence: nil, category: nil,
                    reason: nil, latencyMs: nil, applied: true, userDecided: userDecided)
    }

    func test_workflowDecisionsTrainClassifiers_automaticOnesDont() {
        XCTAssertTrue(MailEventSource.user.trainsClassifiers)
        XCTAssertTrue(MailEventSource.workflow(name: "w", runID: UUID()).trainsClassifiers,
                      "a workflow's robot click trains bogofilter like the user's own — for the messages the guard lets through")
        XCTAssertFalse(MailEventSource.automatic.trainsClassifiers,
                       "the app's own verdicts never train — feedback loop")
    }

    func test_llmUserGuard_stillBindsOnlyAutomaticVerdicts() {
        // The `and not tag:llm-user` suffix guards AUTOMATIC llm-tag writes;
        // the workflow spam path never rode it and still doesn't — its own
        // guard is `userMarkedNotSpam` below (ruled 2026-07-12). This pins
        // that the tag-write mechanism stays scoped to assistant verdicts.
        XCTAssertTrue(AppState.llmTagSelector(messageID: "m@x", userDecided: false)
            .hasSuffix("and not tag:llm-user"))
        XCTAssertFalse(AppState.llmTagSelector(messageID: "m@x", userDecided: true)
            .contains("llm-user"))
    }

    func test_workflowMarkSpam_blockedByUserHam_storeRecordAlone() {
        // The durable llm-verdicts.json record blocks by itself — a notmuch
        // tag wipe (maildir re-download, 2026-07-10) must not reopen the hole.
        XCTAssertTrue(AppState.userMarkedNotSpam(entry: entry("ham", userDecided: true),
                                                 hasUserHamTag: false))
    }

    func test_workflowMarkSpam_blockedByUserHam_tagAlone() {
        // The live `llm-user`+`llm-ham` tags block by themselves — a lost or
        // never-synced verdict store must not reopen the hole either.
        XCTAssertTrue(AppState.userMarkedNotSpam(entry: nil, hasUserHamTag: true))
    }

    func test_workflowMarkSpam_proceedsWithoutAUserNotSpamDecision() {
        // Never reviewed → the workflow's markSpam applies.
        XCTAssertFalse(AppState.userMarkedNotSpam(entry: nil, hasUserHamTag: false))
        // The user said SPAM → the workflow's markSpam is redundant, not blocked.
        XCTAssertFalse(AppState.userMarkedNotSpam(entry: entry("spam", userDecided: true),
                                                  hasUserHamTag: false))
        // The assistant's own ham verdict is NOT a user decision — only the
        // user's explicit click outranks the rule.
        XCTAssertFalse(AppState.userMarkedNotSpam(entry: entry("ham"),
                                                  hasUserHamTag: false))
        XCTAssertFalse(AppState.userMarkedNotSpam(entry: entry("trusted"),
                                                  hasUserHamTag: false))
    }

    func test_userNotSpamTagProbe_demandsTheUserHamPair() {
        // Both tags, ANDed: `llm-user` alone could be a user SPAM decision,
        // `llm-ham` alone is the assistant's own verdict.
        XCTAssertEqual(AppState.userNotSpamTagSelector(messageID: "m@x"),
                       "id:\"m@x\" and tag:llm-user and tag:llm-ham")
    }

    func test_skippedMarkSpamReceipt_namesTheReason() {
        // The exact activity-log line the ruling specifies.
        XCTAssertEqual(AppState.workflowMarkSpamSkippedReceipt,
                       "markSpam: skipped — user marked not spam")
    }
}
