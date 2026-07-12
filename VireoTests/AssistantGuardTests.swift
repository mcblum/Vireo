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
        XCTAssertNil(AppState.persistedVerdict(verdict("summary")))    // summary-only, never reviewed
    }

    func test_persistedVerdict_honorsUserDecisions() {
        // A user decision persists as a real verdict → healed, never re-classified.
        let log = LLMActivityLog()
        log.setUserDecision(messageID: "m@x", spam: false)
        XCTAssertEqual(AppState.persistedVerdict(log.byMessage["m@x"]), false)
    }

    // MARK: - Draft / own-mail exclusion (ruled: no classification, no
    // spam processing, no summaries for drafts or the user's own mail)

    func test_exclusionClause_alwaysExcludesDraftTag() {
        XCTAssertEqual(AppState.assistantExclusionClause(ownAddresses: [], draftsPaths: []),
                       " and not tag:draft")
    }

    func test_exclusionClause_excludesOwnAddressesAndDraftsFolders() {
        let clause = AppState.assistantExclusionClause(
            ownAddresses: ["matt@mattblum.com", "m@gmail.com"],
            draftsPaths: ["work/Drafts", "gmail/[Gmail]/Drafts"])
        XCTAssertEqual(clause,
                       " and not (from:matt@mattblum.com or from:m@gmail.com)"
                       + " and not tag:draft"
                       + " and not (folder:\"work/Drafts\" or folder:\"gmail/[Gmail]/Drafts\")")
    }

    func test_exclusionClause_skipsEmptyAddresses() {
        XCTAssertEqual(AppState.assistantExclusionClause(ownAddresses: [""], draftsPaths: []),
                       " and not tag:draft")
    }

    func test_excluded_draftIsAlwaysExcluded() {
        XCTAssertTrue(AppState.assistantExcluded(isDraft: true, senderAddress: "other@x.com",
                                                 ownAddresses: []))
    }

    func test_excluded_ownMailIsExcludedCaseInsensitively() {
        XCTAssertTrue(AppState.assistantExcluded(isDraft: false, senderAddress: "Matt@MattBlum.com",
                                                 ownAddresses: ["matt@mattblum.com"]))
    }

    func test_excluded_incomingMailIsNot() {
        XCTAssertFalse(AppState.assistantExcluded(isDraft: false, senderAddress: "nytdirect@nytimes.com",
                                                  ownAddresses: ["matt@mattblum.com"]))
        XCTAssertFalse(AppState.assistantExcluded(isDraft: false, senderAddress: nil,
                                                  ownAddresses: ["matt@mattblum.com"]))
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

    func test_userDecisionSurvivesReload() {
        let first = LLMActivityLog()
        first.setUserDecision(messageID: "m@x", spam: false)
        let reloaded = LLMActivityLog()   // re-reads llm-verdicts.json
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
/// inviolable" contract. Pinning 0.0.38's split deliberately:
///
///  - a workflow decision TRAINS classifiers like a click (WORKFLOWS.md §4 —
///    the user authored the rule); only the app's own `.automatic` verdicts
///    skip (training on them is a feedback loop);
///  - but a workflow markSpam does NOT ride the `llm-user` guard — the spam
///    tag write in `applySpamLabel` is unconditional, so a workflow CAN
///    re-spam a message the user explicitly marked "not spam" (the guard only
///    binds AUTOMATIC assistant verdicts, `llmTagSelector`), and since
///    `source != .user` it never stamps `llm-user`/reconciles the assistant —
///    the activity log keeps saying "ham (user)" about mail now in Spam.
///
/// Whether workflows should honor user spam decisions is an open product
/// ruling; until it's made, this pins what ships so a change is conscious.
@MainActor
final class SpamDecisionSourceTests: XCTestCase {

    func test_workflowDecisionsTrainClassifiers_automaticOnesDont() {
        XCTAssertTrue(MailEventSource.user.trainsClassifiers)
        XCTAssertTrue(MailEventSource.workflow(name: "w", runID: UUID()).trainsClassifiers,
                      "a workflow's robot click trains bogofilter like the user's own")
        XCTAssertFalse(MailEventSource.automatic.trainsClassifiers,
                       "the app's own verdicts never train — feedback loop")
    }

    func test_llmUserGuard_bindsOnlyAutomaticVerdicts() {
        // The inviolability mechanism is the `and not tag:llm-user` suffix on
        // AUTOMATIC llm-tag writes — nothing in the workflow spam path builds
        // its selector through this, which is exactly why a workflow markSpam
        // wins over a user ham decision today (see the class doc).
        XCTAssertTrue(AppState.llmTagSelector(messageID: "m@x", userDecided: false)
            .hasSuffix("and not tag:llm-user"))
        XCTAssertFalse(AppState.llmTagSelector(messageID: "m@x", userDecided: true)
            .contains("llm-user"))
    }
}
