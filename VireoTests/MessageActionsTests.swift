import XCTest
@testable import Vireo

/// The message-action oracle (field find 2026-07-16): one place decides every
/// state-dependent label/verb, fed with LIVE state at menu-open time. The bugs
/// it pins: the reader body menu said "Mark as Read" on the message being read
/// (frozen load-time snapshot), and the shared sub-row menu offered
/// "Mark as Spam" inside the Spam folder (no rescue).
@MainActor
final class MessageActionsTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("message-actions-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        BundledTools.supportDirectoryOverride = tempRoot
    }

    override func tearDownWithError() throws {
        BundledTools.supportDirectoryOverride = nil
        try? FileManager.default.removeItem(at: tempRoot)
    }

    private func oracle(unread: Bool = false, flagged: Bool = false, draft: Bool = false,
                        spamContext: Bool = false, snoozed: Bool = false, trashed: Bool = false,
                        fallen: Bool = false,
                        scope: MessageActions.Scope = .message, count: Int = 1,
                        hasSubscription: Bool = false, unsubscribed: Bool = false,
                        singleMessage: Bool = false,
                        handOffNote: String? = nil,
                        userFoldersAvailable: Bool = false,
                        currentFolders: [String] = []) -> MessageActions {
        MessageActions(isUnread: unread, isFlagged: flagged, isDraft: draft,
                       inSpamContext: spamContext, inSnoozedContext: snoozed,
                       isTrashed: trashed, isFallen: fallen, scope: scope, count: count,
                       hasKnownSubscription: hasSubscription, isUnsubscribed: unsubscribed,
                       isSingleMessage: singleMessage,
                       pendingHandOffNote: handOffNote,
                       userFoldersAvailable: userFoldersAvailable,
                       currentFolders: currentFolders)
    }

    // MARK: - Labels (0.0.74)

    func test_labelMenu_hiddenWhenThereAreNoCustomFolders() {
        XCTAssertFalse(oracle().showsAddToFolder, "nothing to label with — don't open onto an empty menu")
        XCTAssertTrue(oracle(userFoldersAvailable: true).showsAddToFolder)
    }

    /// Labels ride the triage cluster, so they collapse with it: an unsent
    /// draft has no server copy to label, and vault-only mail has no live one.
    func test_labelMenu_collapsesWithTriage() {
        XCTAssertFalse(oracle(draft: true, userFoldersAvailable: true).showsAddToFolder)
        XCTAssertFalse(oracle(fallen: true, userFoldersAvailable: true).showsAddToFolder)
    }

    /// The oracle deliberately does NOT gate removal on copy count. Removing a
    /// label can never destroy mail — when a label holds the message's only
    /// copy, TriageEngine carries the removal out as a MOVE to the account's
    /// archive — so there is nothing for the UI to withhold, and the decision
    /// stays where the files are actually known. (Which is also what lets list
    /// rows and multi-selections offer removal at all: a ThreadSummary carries
    /// no filenames and could never answer the question.)
    func test_everyAppliedLabelIsOfferedForRemoval() {
        let actions = oracle(userFoldersAvailable: true, currentFolders: ["Work", "Work/Clients"])
        XCTAssertEqual(actions.currentFolders, ["Work", "Work/Clients"])
        XCTAssertTrue(actions.showsAddToFolder)
    }

    func test_addToFolderLabel_isCountAware() {
        XCTAssertEqual(oracle(userFoldersAvailable: true).addToFolderLabel, "Add to Folder")
        XCTAssertEqual(oracle(count: 4, userFoldersAvailable: true).addToFolderLabel, "Add 4 to Folder")
    }

    // MARK: - Pure decisions

    func test_multiSelect_getsBothReadVerbs_unconditionally() {
        // Owner ruling 2026-08-03: a selection can be MIXED, and the old single
        // toggle labeled itself from the clicked row while the batched action
        // took its own any-unread vote — the menu could SAY "Mark as Unread"
        // and DO mark-all-read. Two explicit verbs cannot lie.
        XCTAssertFalse(oracle().showsBothReadActions, "a single message keeps the live toggle")
        for unread in [true, false] {
            let multi = oracle(unread: unread, count: 3)
            XCTAssertTrue(multi.showsBothReadActions,
                          "both verbs regardless of the clicked row's state (unread=\(unread))")
            XCTAssertEqual(multi.markReadAction.label, "Mark 3 as Read")
            XCTAssertEqual(multi.markUnreadAction.label, "Mark 3 as Unread")
        }
    }

    func test_readToggle_previewsTheResult() {
        let unread = oracle(unread: true).readToggle
        XCTAssertEqual(unread.label, "Mark as Read")
        XCTAssertFalse(unread.markUnread)
        let read = oracle(unread: false).readToggle
        XCTAssertEqual(read.label, "Mark as Unread")
        XCTAssertTrue(read.markUnread)
    }

    func test_flagToggle_previewsTheResult() {
        XCTAssertEqual(oracle(flagged: true).flagToggle.label, "Unflag")
        XCTAssertFalse(oracle(flagged: true).flagToggle.flag)
        XCTAssertEqual(oracle().flagToggle.label, "Flag")
        XCTAssertTrue(oracle().flagToggle.flag)
    }

    func test_spamAction_rescuesInSpamContext() {
        let rescue = oracle(spamContext: true).spamAction
        XCTAssertTrue(rescue.isRescue)
        XCTAssertEqual(rescue.label, "Not Spam")
        let file = oracle().spamAction
        XCTAssertFalse(file.isRescue)
        XCTAssertEqual(file.label, "Mark as Spam")
    }

    func test_countAwareLabels_matchTheListWording() {
        let five = oracle(scope: .thread, count: 5)
        XCTAssertEqual(five.archiveLabel, "Archive 5")
        XCTAssertEqual(five.trashLabel, "Trash 5")
        XCTAssertEqual(five.moveLabel, "Move 5 to Folder")
        XCTAssertEqual(five.spamAction.label, "Mark 5 as Spam")
        XCTAssertEqual(oracle(spamContext: true, count: 3).spamAction.label, "Not Spam (3)")
    }

    func test_restoreLabel_isCountAware() {
        XCTAssertEqual(oracle().restoreLabel, "Restore")
        XCTAssertEqual(oracle(scope: .thread, count: 4).restoreLabel, "Restore 4")
    }

    func test_trashedMessage_flagsTheOracleForRestore() {
        let state = AppState()
        state.sidebarSelection = .inbox   // pin: the selection RESTORES across launches (and tests)
        let deleted = message(id: "d1", tags: ["deleted"])
        XCTAssertTrue(state.messageActions(for: deleted).isTrashed)
        let live = message(id: "d2", tags: ["inbox"])
        XCTAssertFalse(state.messageActions(for: live).isTrashed)
    }

    // MARK: - Fallen (BACKUPS.md §2.2/§2.4)

    func test_fallenLabels_areCountAware() {
        XCTAssertEqual(oracle(fallen: true).restoreFallenLabel, "Restore to Inbox")
        XCTAssertEqual(oracle(fallen: true).deleteForeverLabel, "Delete Forever")
        let five = oracle(fallen: true, scope: .thread, count: 5)
        XCTAssertEqual(five.restoreFallenLabel, "Restore 5 to Inbox")
        XCTAssertEqual(five.deleteForeverLabel, "Delete 5 Forever")
    }

    func test_fallenContext_flagsTheOracle_viaTagOrViewContext() {
        let state = AppState()
        state.sidebarSelection = .inbox
        addTeardownBlock { @MainActor in state.sidebarSelection = .inbox }

        let fallen = message(id: "p1", tags: ["vireo::fallen"])
        XCTAssertTrue(state.messageActions(for: fallen).isFallen)
        XCTAssertFalse(state.messageActions(for: fallen).isTrashed,
                       "fallen and trashed are mutually exclusive by construction")

        let live = message(id: "p2", tags: ["inbox"])
        XCTAssertFalse(state.messageActions(for: live).isFallen)

        // The VIEW context alone (the Fallen nest) flags the oracle even
        // for a message snapshot that hasn't loaded the tag — same shape as
        // the trash-context test above.
        state.sidebarSelection = .fallen
        XCTAssertTrue(state.messageActions(for: live).isFallen)
    }

    func test_fallenContext_flagsTheOracle_threadRowVariant() {
        let state = AppState()
        state.sidebarSelection = .inbox
        addTeardownBlock { @MainActor in state.sidebarSelection = .inbox }
        let fallen = ThreadSummary(threadID: "t1", topMessageID: "t1m", authors: "Someone",
                                        subject: "s", date: Date(timeIntervalSince1970: 1_784_200_000),
                                        dateRelative: "today", tags: ["vireo::fallen"], matched: 1, total: 1)
        XCTAssertTrue(state.messageActions(for: fallen).isFallen)
        let live = ThreadSummary(threadID: "t2", topMessageID: "t2m", authors: "Someone",
                                 subject: "s", date: Date(timeIntervalSince1970: 1_784_200_000),
                                 dateRelative: "today", tags: ["inbox"], matched: 1, total: 1)
        XCTAssertFalse(state.messageActions(for: live).isFallen)
    }

    func test_reportAbuse_reachesTheLISTRow_forASingleMessageThread() {
        // The 2026-08-02 field find: scoping Report Spam… to the reader alone
        // made it invisible in the Spam FOLDER, which is a list — the one place
        // a user goes to act on junk. A one-message thread's `topMessageID`
        // names the message unambiguously, so the verb belongs on the row.
        let state = AppState()
        state.sidebarSelection = .inbox
        addTeardownBlock { @MainActor in state.sidebarSelection = .inbox }

        func summary(total: Int) -> ThreadSummary {
            ThreadSummary(threadID: "t", topMessageID: "m", authors: "Spammer",
                          subject: "s", date: Date(timeIntervalSince1970: 1_784_200_000),
                          dateRelative: "today", tags: ["inbox"], matched: 1, total: total)
        }

        XCTAssertTrue(state.messageActions(for: summary(total: 1)).showsReportAbuse,
                      "a one-message thread DOES name one message")
        XCTAssertFalse(state.messageActions(for: summary(total: 3)).showsReportAbuse,
                       "a multi-message thread is ambiguous about whose headers get reported")
        XCTAssertFalse(state.messageActions(for: summary(total: 1), count: 4).showsReportAbuse,
                       "a multi-select carries no single message either")
    }

    func test_nonFallenContext_leavesTheOracleUnaffected() {
        // Sanity: adding isFallen must not perturb the existing isTrashed
        // decisions the oracle already made (field find 2026-07-16 was
        // exactly this kind of drift between branches).
        XCTAssertFalse(oracle(trashed: true).isFallen)
        XCTAssertFalse(oracle(fallen: true).isTrashed)
    }

    func test_trashContext_matchesTrashRoleFoldersAndGroupTrash() {
        let paths = ["work/Trash", "gmail/[Gmail]/Trash"]
        XCTAssertTrue(QueryBuilder.isTrashContext(SidebarRoute(rawString: "folder:gmail/[Gmail]/Trash"), trashPaths: paths))
        XCTAssertTrue(QueryBuilder.isTrashContext(SidebarRoute(rawString: "gfolder:Trash:Personal"), trashPaths: paths))
        XCTAssertFalse(QueryBuilder.isTrashContext(SidebarRoute(rawString: "folder:work/Receipts"), trashPaths: paths))
        XCTAssertFalse(QueryBuilder.isTrashContext(SidebarRoute(rawString: "gfolder:Junk:Personal"), trashPaths: paths))
        XCTAssertFalse(QueryBuilder.isTrashContext(SidebarRoute(rawString: "inbox"), trashPaths: paths))
        XCTAssertFalse(QueryBuilder.isTrashContext(nil, trashPaths: paths))
    }

    func test_trashContext_flagsTheOracleEvenWithoutTheDeletedTag() {
        let state = AppState()
        // Externally-trashed mail carries no local `deleted` tag — the VIEW
        // context alone must flip the trash slot to Restore.
        let m = message(id: "x1", tags: [])
        state.sidebarSelection = .groupFolder(.trash, group: "Personal")
        // The selection persists via UserDefaults — put it back so it can't
        // leak into other tests (or the next run).
        addTeardownBlock { @MainActor in state.sidebarSelection = .inbox }
        XCTAssertTrue(state.messageActions(for: m).isTrashed)
    }

    func test_trashSideClause_namesDeletedAndTrashFolders() {
        let clause = QueryBuilder.trashSideClause(trashPaths: ["work/Trash"])
        XCTAssertEqual(clause, "(tag:deleted or folder:\"work/Trash\")")
        XCTAssertEqual(QueryBuilder.trashSideClause(trashPaths: []), "(tag:deleted)")
    }

    func test_draftCollapse() {
        let draft = oracle(draft: true)
        XCTAssertTrue(draft.showsDraftVerbs)
        XCTAssertFalse(draft.showsReplyCluster)
        XCTAssertFalse(draft.showsTriage)
        XCTAssertTrue(oracle().showsTriage)
    }

    /// Fallen action lockdown (owner ruling 2026-07-23): the ONLY actions
    /// offered anywhere for vault-only mail are Restore to Inbox and Delete
    /// Forever. `showsTriage` collapses the whole triage cluster; Reply/
    /// Forward are suppressed too via `showsReplyCluster`, gated by the one
    /// re-enable flag `fallenAllowsReplyForward`.
    func test_fallenCollapse() {
        let fallen = oracle(fallen: true)
        XCTAssertFalse(fallen.showsTriage)
        XCTAssertFalse(fallen.showsReplyCluster)
        XCTAssertTrue(oracle().showsTriage)
        XCTAssertTrue(oracle().showsReplyCluster)
        // Mutually exclusive with the draft collapse — a fallen message is
        // never a draft (Drafts are excluded from vaulting entirely).
        XCTAssertFalse(oracle(fallen: true).showsDraftVerbs)
    }

    func test_fallenAllowsReplyForward_isTheOneFlagReEnable() {
        // Pinning the flag itself is what makes "flip one flag" true — if
        // this ever needs flipping to `true`, `showsReplyCluster` must start
        // returning `true` for a fallen context with no other code change.
        XCTAssertFalse(MessageActions.fallenAllowsReplyForward,
                       "shipped OFF per the 2026-07-23 ruling — flip deliberately, not by accident")
    }

    // MARK: - Unsubscribe (0.0.49: a first-class verb, oracle-decided)

    func test_unsubscribe_visibility() {
        XCTAssertFalse(oracle().showsUnsubscribe, "no known subscription — no verb")
        XCTAssertTrue(oracle(hasSubscription: true).showsUnsubscribe)
        XCTAssertFalse(oracle(draft: true, hasSubscription: true).showsUnsubscribe,
                       "drafts collapse triage")
        XCTAssertFalse(oracle(spamContext: true, hasSubscription: true).showsUnsubscribe,
                       "unsubscribing from spam confirms a live address — spam verbs own that surface")
        XCTAssertTrue(oracle(trashed: true, hasSubscription: true).showsUnsubscribe,
                      "the list outlives one trashed mail")
        XCTAssertTrue(oracle(hasSubscription: true, unsubscribed: true).showsUnsubscribe,
                      "already unsubscribed still SHOWS state — never a silent disappearance")
    }

    // MARK: - Report abuse (0.0.57: the tier BELOW unsubscribe)

    func test_reportAbuse_visibility() {
        XCTAssertTrue(oracle(singleMessage: true).showsReportAbuse)
        XCTAssertTrue(oracle(spamContext: true, singleMessage: true).showsReportAbuse,
                      "offered exactly where unsubscribe is NOT — a dead unsubscribe is "
                      + "the signature of mail that was never a real list")
        XCTAssertFalse(oracle().showsReportAbuse,
                       "a multi-message thread names no single message to report")
        XCTAssertFalse(oracle(draft: true, singleMessage: true).showsReportAbuse,
                       "drafts collapse triage")
        XCTAssertFalse(oracle(fallen: true, singleMessage: true).showsReportAbuse,
                       "a vault-only message has no live copy to report on")
        XCTAssertFalse(oracle(count: 3, singleMessage: true).showsReportAbuse,
                       "a report carries ONE message's raw bytes")
    }

    func test_reportAbuse_labelSignalsASheet() {
        XCTAssertTrue(oracle(singleMessage: true).reportAbuseAction.label.hasSuffix("…"),
                      "reporting is never silent — the ellipsis promises a review step")
    }

    func test_headerUnsubscribe_isALinkThenCalmStateText() {
        // The reader header's affordance (2026-07-19 ruling): actionable link
        // while subscribed; after unsubscribing, non-interactive state text —
        // the menus keep the live verb via unsubscribeAction.
        XCTAssertNil(oracle().headerUnsubscribe)
        XCTAssertNil(oracle(spamContext: true, hasSubscription: true).headerUnsubscribe)
        let live = oracle(hasSubscription: true).headerUnsubscribe
        XCTAssertEqual(live?.text, "Unsubscribe")
        XCTAssertEqual(live?.isActionable, true)
        let done = oracle(hasSubscription: true, unsubscribed: true).headerUnsubscribe
        XCTAssertEqual(done?.text, "Unsubscribed")
        XCTAssertEqual(done?.isActionable, false, "state, not a dead button")
    }

    func test_headerUnsubscribe_acknowledgesAHandOff_quietly() {
        // After an unverifiable hand-off (browser tab / mailto draft) the
        // header shows the engine's acknowledgment as calm non-interactive
        // text — feedback that something happened (owner, 2026-07-19) without
        // claiming an outcome. A real flip still wins over the note.
        let handedOff = oracle(hasSubscription: true, handOffNote: "Opened in browser").headerUnsubscribe
        XCTAssertEqual(handedOff?.text, "Opened in browser")
        XCTAssertEqual(handedOff?.isActionable, false)
        let flipped = oracle(hasSubscription: true, unsubscribed: true,
                             handOffNote: "Opened in browser").headerUnsubscribe
        XCTAssertEqual(flipped?.text, "Unsubscribed", "the persistent truth beats the transient note")
        // The menus stay live regardless — retry is never blocked.
        XCTAssertEqual(oracle(hasSubscription: true, handOffNote: "Opened in browser")
                        .unsubscribeAction.label, "Unsubscribe")
    }

    func test_unsubscribeAction_staysLiveAfterUnsubscribe() {
        // The spamAction pattern: an actionable flip, never a dead label.
        XCTAssertEqual(oracle(hasSubscription: true).unsubscribeAction.label, "Unsubscribe")
        XCTAssertEqual(oracle(hasSubscription: true, unsubscribed: true).unsubscribeAction.label,
                       "Unsubscribe Again")
        XCTAssertEqual(oracle(hasSubscription: true).unsubscribeAction.systemImage, "bell.slash")
    }

    func test_messageVariant_resolvesSubscriptionBySenderAddress() {
        let state = AppState()
        state.sidebarSelection = .inbox
        state.subscriptions.record(Subscription(id: "a@b.c", senderName: "The List",
                                                senderEmail: "a@b.c",
                                                info: UnsubscribeInfo(httpURL: "https://b.c/unsub"),
                                                lastSubject: "s", lastSeen: Date()))
        let m = message(id: "u1", tags: ["inbox"])   // helper's sender is a@b.c
        XCTAssertTrue(state.messageActions(for: m).showsUnsubscribe)
        // Menu-open resolution reflects a live state flip (the drawer's manual
        // verdict, a one-click 2xx) — never a render-time snapshot.
        state.subscriptions.setUnsubscribed("a@b.c", true)
        XCTAssertEqual(state.messageActions(for: m).unsubscribeAction.label, "Unsubscribe Again")
        let stranger = ParsedMessage(id: "u2", from: EmailAddress(name: nil, address: "x@y.z"),
                                     to: [], cc: [], subject: "s",
                                     date: Date(timeIntervalSince1970: 1_784_200_000),
                                     tags: ["inbox"], body: "", isHTML: false,
                                     attachments: [], filenames: [])
        XCTAssertFalse(state.messageActions(for: stranger).showsUnsubscribe)
    }

    func test_threadVariant_matchesAuthorName_singleSelectionOnly() {
        let state = AppState()
        state.sidebarSelection = .inbox
        state.subscriptions.record(Subscription(id: "chewy@paws.example", senderName: "Chewy.com",
                                                senderEmail: "chewy@paws.example",
                                                info: UnsubscribeInfo(httpURL: "https://paws.example/u"),
                                                lastSubject: "s", lastSeen: Date()))
        let t = ThreadSummary(threadID: "t", topMessageID: "t1", authors: "Chewy.com, Matt",
                              subject: "s", date: Date(timeIntervalSince1970: 1_784_200_000),
                              dateRelative: "today", tags: ["inbox"], matched: 1, total: 1)
        XCTAssertTrue(state.messageActions(for: t).showsUnsubscribe)
        XCTAssertNotNil(state.knownSubscription(for: t))
        XCTAssertFalse(state.messageActions(for: t, count: 2).showsUnsubscribe,
                       "a multi-selection spans many senders — no single list to leave")
        let other = ThreadSummary(threadID: "t2", topMessageID: "t2m", authors: "Someone Else",
                                  subject: "s", date: Date(timeIntervalSince1970: 1_784_200_000),
                                  dateRelative: "today", tags: ["inbox"], matched: 1, total: 1)
        XCTAssertFalse(state.messageActions(for: other).showsUnsubscribe)
    }

    // MARK: - Live-state resolution (the stale-snapshot fix)

    private func message(id: String, tags: [String]) -> ParsedMessage {
        ParsedMessage(id: id,
                      from: EmailAddress(name: nil, address: "a@b.c"),
                      to: [], cc: [], subject: "Test",
                      date: Date(timeIntervalSince1970: 1_784_200_000),
                      tags: tags, body: "", isHTML: false,
                      attachments: [], filenames: [])
    }

    func test_openedMessage_readToggleReflectsTheOptimisticRead() {
        let state = AppState()
        let m = message(id: "m1", tags: ["unread", "inbox"])
        // Loaded unread → opening it marks it read optimistically. The loaded
        // snapshot still says unread; the oracle must not.
        state.optimisticallyRead.insert("m1")
        let actions = state.messageActions(for: m)
        XCTAssertFalse(actions.isUnread)
        XCTAssertEqual(actions.readToggle.label, "Mark as Unread")
    }

    func test_flagOverlay_beatsTheSnapshot() {
        let state = AppState()
        let m = message(id: "m2", tags: ["inbox"])
        state.optimisticFlagState["m2"] = true   // toolbar toggled; notmuch hasn't committed
        XCTAssertTrue(state.effectiveIsFlagged(m))
        XCTAssertEqual(state.messageActions(for: m).flagToggle.label, "Unflag")
    }

    // MARK: - Change Flock (multi-select, 2026-08-21)

    func test_changeFlock_offeredOnMultiSelect_withCountedLabel() {
        // A multi-selection gets the correction too — it re-files the whole
        // selection, and the label carries the count (the moveLabel idiom).
        var multi = oracle(count: 3)
        multi.flocksEnabled = true
        XCTAssertTrue(multi.showsChangeFlock)
        XCTAssertEqual(multi.changeFlockLabel, "Change Flock for 3")

        var single = oracle(count: 1)
        single.flocksEnabled = true
        XCTAssertTrue(single.showsChangeFlock)
        XCTAssertEqual(single.changeFlockLabel, "Change Flock")
    }

    func test_changeFlock_stillGatedOnFlocksDraftsAndFallen() {
        // Assistant off = no Flocks to change; drafts and fallen mail keep
        // their collapsed action surfaces (showsTriage).
        XCTAssertFalse(oracle(count: 2).showsChangeFlock, "flocks off")
        var draft = oracle(draft: true); draft.flocksEnabled = true
        XCTAssertFalse(draft.showsChangeFlock)
        var fallen = oracle(fallen: true); fallen.flocksEnabled = true
        XCTAssertFalse(fallen.showsChangeFlock)
    }

    func test_threadVariant_multiSelectReportsNoCurrentKind() {
        // The clicked row's kind would lie about a mixed selection — nothing
        // is disabled in the submenu for a multi-select.
        let state = AppState()
        let t = ThreadSummary(threadID: "t", topMessageID: "t1", authors: "A",
                              subject: "s", date: Date(timeIntervalSince1970: 1_784_200_000),
                              dateRelative: "today", tags: ["inbox", "kind/travel"],
                              matched: 1, total: 1)
        XCTAssertEqual(state.messageActions(for: t, count: 1).currentKind, .travel)
        XCTAssertNil(state.messageActions(for: t, count: 2).currentKind)
    }

    // MARK: - Menu-bar parity verbs (2026-08-21)

    func test_setUnreadThread_drivesTheOptimisticReadOverlay() {
        // The menu-bar Mark as Read/Unread pair keys the overlay on the
        // selection id (a row's top message) — read shows instantly, and an
        // explicit unread beats a stale optimistic read.
        let state = AppState()
        state.setUnreadThread(false, messageID: "m1")
        XCTAssertTrue(state.optimisticallyRead.contains("m1"))
        state.setUnreadThread(true, messageID: "m1")
        XCTAssertFalse(state.optimisticallyRead.contains("m1"))
    }

    func test_threadVariant_appliesReadOverlayToStaleSummaries() {
        let state = AppState()
        let t = ThreadSummary(threadID: "t", topMessageID: "t1", authors: "A",
                              subject: "s", date: Date(timeIntervalSince1970: 1_784_200_000),
                              dateRelative: "today", tags: ["unread", "inbox"],
                              matched: 1, total: 1)
        state.optimisticallyRead.insert("t1")
        XCTAssertEqual(state.messageActions(for: t).readToggle.label, "Mark as Unread")
    }
}
