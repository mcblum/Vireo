import XCTest
@testable import Vireo

/// Inbox adoption (the 2026-07-23 self-send field find): a new FILE joining an
/// already-indexed message gets no `new.tags` from `notmuch new`, so mail sent
/// from one configured account to another never surfaced in the recipient's
/// inbox. These pin the pure pieces (candidate query, unseen detection, the
/// fresh-INBOX-copy filter) and drive the whole pass against a scratch maildir
/// + the REAL bundled `notmuch` — the same tier-2 fixture as
/// `VaultKeeperTests`/`FallenEngineTests`.
@MainActor
final class InboxAdoptionTests: XCTestCase {

    private var tempSupport: URL!
    private var tempMail: URL!
    private var tempDB: URL!

    override func setUp() {
        super.setUp()
        let id = UUID().uuidString
        // realpath(3)'d, not `.resolvingSymlinksInPath()` — see VaultKeeperTests.setUp.
        let resolvedTmp: String = {
            guard let real = realpath(NSTemporaryDirectory(), nil) else { return NSTemporaryDirectory() }
            defer { free(real) }
            return String(cString: real)
        }()
        tempSupport = URL(fileURLWithPath: resolvedTmp, isDirectory: true)
            .appendingPathComponent("vireo-adopt-\(id)", isDirectory: true)
        tempMail = tempSupport.appendingPathComponent("Mail", isDirectory: true)
        tempDB = tempSupport.appendingPathComponent("adopt-test.sqlite")
        try? FileManager.default.createDirectory(at: tempMail, withIntermediateDirectories: true)
        BundledTools.supportDirectoryOverride = tempSupport
        MbsyncConfig.maildirRootOverride = tempMail.path
        VaultStore.databaseURLOverride = tempDB
    }

    override func tearDown() {
        BundledTools.supportDirectoryOverride = nil
        MbsyncConfig.maildirRootOverride = nil
        VaultStore.databaseURLOverride = nil
        if let tempSupport { try? FileManager.default.removeItem(at: tempSupport) }
        super.tearDown()
    }

    private var account: Account {
        Account(displayName: "T", address: "t@x.example", username: "t",
                server: "S", maildir: "acct", keychainService: "T", authMethod: .password)
    }

    /// Write a maildir message file; `box` is `cur` or `new`, `flags` appends
    /// a `:2,<flags>` info section (cur-style seen/flagged names).
    @discardableResult
    private func writeMessage(folder: String = "INBOX", box: String = "cur", flags: String? = nil,
                              messageID: String, body: String = "Body.") throws -> String {
        let dir = tempMail.appendingPathComponent("acct/\(folder)/\(box)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var name = MaildirMessage.uniqueFilename()
        if let flags { name += ":2,\(flags)" }
        let path = dir.appendingPathComponent(name).path
        let eml = """
        From: Matt <t@x.example>
        To: Also Matt <t2@y.example>
        Subject: Note to self
        Message-ID: <\(messageID)>
        Date: Mon, 1 Jan 2026 00:00:00 +0000

        \(body)
        """
        try eml.write(toFile: path, atomically: true, encoding: .utf8)
        return path
    }

    private func notmuchNew() async throws {
        BundledTools.ensureNotmuchConfig()
        _ = try await Subprocess.run(BundledTools.path(for: "notmuch"), ["new"], env: BundledTools.childEnvironment)
    }

    /// The marker-grace clock the engine reads; tests advance it by hand.
    private var clock = Date(timeIntervalSince1970: 1_800_000_000)

    private func engine(notmuch: NotmuchClient) -> InboxAdoptionEngine {
        InboxAdoptionEngine(notmuch: notmuch,
                            hooks: .init(inboxFolderClause: { "folder:\"acct/INBOX\"" },
                                         now: { [unowned self] in self.clock }))
    }

    /// Past the marker grace's time bound.
    private func advancePastGrace() {
        clock += InboxAdoptionEngine.MarkerGrace.minimumAge + 60
    }

    private func hasTag(_ notmuch: NotmuchClient, id: String, _ tag: String) async throws -> Bool {
        let q = "(\(NotmuchClient.idTerm(id))) and tag:\(tag)"
        return try await notmuch.count(.freeText(q), includeSnoozed: true, lane: .background) > 0
    }

    /// Backdate a file's APFS birthtime — stands in for a copy that has been
    /// on disk for years (a pre-fix tag-only archive).
    private func backdate(_ path: String, to date: Date) throws {
        var url = URL(fileURLWithPath: path)
        var vals = URLResourceValues()
        vals.creationDate = date
        try url.setResourceValues(vals)
    }

    // MARK: - Pure pins

    func test_candidateQuery_shape() {
        let q = InboxAdoptionEngine.candidateQuery(inboxClause: "folder:\"acct/INBOX\"", from: 5, to: 9)
        XCTAssertTrue(q.hasPrefix("lastmod:5..9 and (folder:\"acct/INBOX\") and not tag:inbox"))
        XCTAssertTrue(q.contains("not tag:snoozed"))
        XCTAssertTrue(q.contains("not tag:vireo::unboxed"))
        XCTAssertTrue(q.contains("not tag:vireo::fallen"))
        // Deliberately UNNAMED so the config's exclude_tags keeps hiding them:
        // adopting a trashed or spam-filed message would resurrect it.
        XCTAssertFalse(q.contains("tag:deleted"))
        XCTAssertFalse(q.contains("tag:spam"))
    }

    func test_isUnseen_maildirShapes() {
        XCTAssertTrue(MaildirMessage.isUnseen("/Mail/acct/INBOX/new/123.M1P2Q3.host"))
        XCTAssertTrue(MaildirMessage.isUnseen("/Mail/acct/INBOX/cur/123.M1P2Q3.host:2,"))
        XCTAssertTrue(MaildirMessage.isUnseen("/Mail/acct/INBOX/cur/123.M1P2Q3.host:2,F"))
        XCTAssertFalse(MaildirMessage.isUnseen("/Mail/acct/INBOX/cur/123.M1P2Q3.host:2,S"))
        XCTAssertFalse(MaildirMessage.isUnseen("/Mail/acct/INBOX/cur/123,U=17:2,RS"))
    }

    func test_adoptableInboxFiles_pathAndFreshnessGuards() {
        let root = MbsyncConfig.maildirRoot
        let cutoff = Date(timeIntervalSince1970: 1_000_000)
        let fresh = Date(timeIntervalSince1970: 2_000_000)
        let stale = Date(timeIntervalSince1970: 1)
        let files = [
            "\(root)/acct/INBOX/new/a",          // fresh INBOX copy → adoptable
            "\(root)/acct/INBOX/cur/b:2,S",      // fresh but old birthtime → out
            "\(root)/acct/Sent/cur/c",           // fresh but not an INBOX → out
            "\(root)/Vault/acct/INBOX/cur/d",    // vault arrival → NEVER adoptable
            "\(root)/acct/[Gmail]/All Mail/cur/e", // archive copy → out
        ]
        let dates: [String: Date] = [files[0]: fresh, files[1]: stale, files[2]: fresh,
                                     files[3]: fresh, files[4]: fresh]
        let adoptable = InboxAdoptionEngine.adoptableInboxFiles(files, newerThan: cutoff,
                                                                creationDate: { dates[$0] })
        XCTAssertEqual(adoptable, [files[0]])
    }

    // MARK: - The self-send fix (integration, real notmuch)

    func test_freshInboxCopy_forIndexedMessage_getsInboxAndUnread() async throws {
        let id = "self-send@vireo.test"
        // The local Sent append indexes the message first; hygiene then strips
        // the blanket new.tags down to sent-mail state (no inbox, no unread).
        try writeMessage(folder: "Sent", messageID: id)
        try await notmuchNew()
        let notmuch = NotmuchClient()
        try? await notmuch.tag(remove: ["inbox", "unread"], matching: NotmuchClient.idTerm(id))

        let eng = engine(notmuch: notmuch)
        await eng.reconcile()   // primes the watermark — must not act yet
        let inboxBefore = try await hasTag(notmuch, id: id, "inbox")
        XCTAssertFalse(inboxBefore, "priming pass must adopt nothing")

        // The recipient account's INBOX copy syncs down: same Message-ID, new
        // file, delivered unseen into new/. `notmuch new` joins it silently —
        // the adoption pass is what must surface it.
        try writeMessage(folder: "INBOX", box: "new", messageID: id)
        try await notmuchNew()
        let adopted = await eng.reconcile()

        XCTAssertTrue(adopted, "the pass must report a correction so the list re-queries")
        let inbox = try await hasTag(notmuch, id: id, "inbox")
        let unread = try await hasTag(notmuch, id: id, "unread")
        XCTAssertTrue(inbox, "a fresh INBOX copy of a known message must join the inbox")
        XCTAssertTrue(unread, "an unseen copy must come back unread")
    }

    func test_freshSeenCopy_adoptedWithoutUnread() async throws {
        let id = "self-send-seen@vireo.test"
        try writeMessage(folder: "Sent", messageID: id)
        try await notmuchNew()
        let notmuch = NotmuchClient()
        try? await notmuch.tag(remove: ["inbox", "unread"], matching: NotmuchClient.idTerm(id))
        let eng = engine(notmuch: notmuch)
        await eng.reconcile()

        try writeMessage(folder: "INBOX", box: "cur", flags: "S", messageID: id)
        try await notmuchNew()
        _ = await eng.reconcile()

        let inbox = try await hasTag(notmuch, id: id, "inbox")
        let unread = try await hasTag(notmuch, id: id, "unread")
        XCTAssertTrue(inbox)
        XCTAssertFalse(unread, "a Seen-flagged copy must not resurrect unread")
    }

    // MARK: - The three guards

    func test_tagOnlyArchive_markerBlocksResurrection() async throws {
        let id = "archived@vireo.test"
        try writeMessage(folder: "INBOX", messageID: id)
        try await notmuchNew()
        let notmuch = NotmuchClient()
        let eng = engine(notmuch: notmuch)
        await eng.reconcile()   // prime

        // The Gmail-style archive: drop `inbox`, stamp the marker, file stays
        // physically in INBOX forever. The file's birthtime is BRAND NEW here
        // (archived moments after arrival — the workflow-auto-archive shape),
        // so the marker is the only thing standing between it and resurrection.
        try? await notmuch.tag(add: [InboxAdoptionEngine.unboxedTag], remove: ["inbox"],
                               matching: NotmuchClient.idTerm(id))
        let adopted = await eng.reconcile()

        XCTAssertFalse(adopted)
        let inbox = try await hasTag(notmuch, id: id, "inbox")
        XCTAssertFalse(inbox, "an archived message must stay archived")
        let marker = try await hasTag(notmuch, id: id, InboxAdoptionEngine.unboxedTag)
        XCTAssertTrue(marker, "the marker must persist while the file sits in INBOX")
    }

    func test_historicalArchive_oldBirthtime_notResurrectedByLastmodBump() async throws {
        let id = "old-archive@vireo.test"
        let path = try writeMessage(folder: "INBOX", flags: "S", messageID: id)
        try backdate(path, to: Date(timeIntervalSince1970: 1_420_070_400))   // 2015 — a pre-fix archive
        try await notmuchNew()
        let notmuch = NotmuchClient()
        // Pre-fix tag-only archive: inbox dropped, NO marker (it didn't exist).
        try? await notmuch.tag(remove: ["inbox", "unread"], matching: NotmuchClient.idTerm(id))
        let eng = engine(notmuch: notmuch)
        await eng.reconcile()   // prime

        // Any unrelated pass bumps the message's lastmod (screening re-runs,
        // the attachment/event backfills…) — the freshness guard must hold.
        try? await notmuch.tag(add: ["screened"], matching: NotmuchClient.idTerm(id))
        let adopted = await eng.reconcile()

        XCTAssertFalse(adopted)
        let inbox = try await hasTag(notmuch, id: id, "inbox")
        XCTAssertFalse(inbox, "a years-old INBOX copy must never re-inbox off a mere lastmod bump")
    }

    func test_vaultArrival_neverTriggersAdoption() async throws {
        let id = "vaulted-archive@vireo.test"
        let path = try writeMessage(folder: "INBOX", flags: "S", messageID: id)
        try backdate(path, to: Date(timeIntervalSince1970: 1_420_070_400))
        try await notmuchNew()
        let notmuch = NotmuchClient()
        try? await notmuch.tag(remove: ["inbox", "unread"], matching: NotmuchClient.idTerm(id))
        let eng = engine(notmuch: notmuch)
        await eng.reconcile()   // prime

        // The Vault pass hardlinks a copy under ~/Mail/Vault/** and the next
        // reindex picks it up — a NEW FILE joining the message, exactly the
        // shape adoption looks for, except it must never count (BACKUPS-IMPL).
        let vk = VaultKeeper(store: VaultStore(), hooks: .init(vaultEnabled: { true }))
        await vk.vault(accounts: [account])
        try await notmuchNew()
        let adopted = await eng.reconcile()

        XCTAssertFalse(adopted)
        let inbox = try await hasTag(notmuch, id: id, "inbox")
        XCTAssertFalse(inbox, "a vault file arrival must never re-inbox archived mail")
    }

    // MARK: - Marker lifecycle

    func test_markerClears_onceNoInboxFileRemains_thenLaterArrivalAdopts() async throws {
        let id = "moved-then-back@vireo.test"
        try writeMessage(folder: "INBOX", messageID: id)
        try await notmuchNew()
        let notmuch = NotmuchClient()
        let eng = engine(notmuch: notmuch)
        await eng.reconcile()   // prime

        // moveToFolder's optimistic strip: marker on, inbox off; then the
        // drain relocates the file out of INBOX. The INBOX path is resolved
        // LIVE — the tag write's synchronize_flags rename already moved it
        // (the same staleness FallenEngine's docs pin).
        try? await notmuch.tag(add: [InboxAdoptionEngine.unboxedTag], remove: ["inbox", "unread"],
                               matching: NotmuchClient.idTerm(id))
        try writeMessage(folder: "Receipts", messageID: id)
        let current = try await notmuch.files(matching: NotmuchClient.unexcludedSelector(forMessageID: id))
        let inboxPath = try XCTUnwrap(current.first { $0.contains("/INBOX/") })
        try FileManager.default.removeItem(atPath: inboxPath)
        try await notmuchNew()
        _ = await eng.reconcile()
        let markerInGrace = try await hasTag(notmuch, id: id, InboxAdoptionEngine.unboxedTag)
        XCTAssertTrue(markerInGrace, "the marker must outlive the move by the grace period")
        advancePastGrace()
        _ = await eng.reconcile()

        let markerAfterMove = try await hasTag(notmuch, id: id, InboxAdoptionEngine.unboxedTag)
        XCTAssertFalse(markerAfterMove, "the marker must self-clean once no INBOX file remains")
        let inboxAfterMove = try await hasTag(notmuch, id: id, "inbox")
        XCTAssertFalse(inboxAfterMove, "cleanup itself must not re-inbox anything")

        // Later, the message genuinely returns to the inbox (another client
        // moved it back) — a fresh INBOX file, no marker → adopt.
        try writeMessage(folder: "INBOX", box: "new", messageID: id)
        try await notmuchNew()
        let adopted = await eng.reconcile()
        XCTAssertTrue(adopted)
        let inbox = try await hasTag(notmuch, id: id, "inbox")
        XCTAssertTrue(inbox, "a post-cleanup arrival must adopt normally")
    }

    /// #7, the 2026-10-04 Medium-digest race: the message's All Mail copy is
    /// moved BEFORE its INBOX copy has synced down, so there is no INBOX file
    /// when the marker is stamped. The marker must survive until the late
    /// INBOX copy arrives (and is not re-inboxed), and still clear eventually
    /// once that copy is gone too.
    func test_moveBeforeInboxCopyArrives_lateCopyNotReinboxed_markerEventuallyClears() async throws {
        let id = "late-inbox-copy@vireo.test"
        try writeMessage(folder: "Archive", messageID: id)
        try await notmuchNew()
        let notmuch = NotmuchClient()
        let eng = engine(notmuch: notmuch)
        await eng.reconcile()   // prime

        // moveToFolder's optimistic strip — no INBOX file exists yet.
        try? await notmuch.tag(add: [InboxAdoptionEngine.unboxedTag], remove: ["inbox", "unread"],
                               matching: NotmuchClient.idTerm(id))
        _ = await eng.reconcile()
        let markerBeforeCopy = try await hasTag(notmuch, id: id, InboxAdoptionEngine.unboxedTag)
        XCTAssertTrue(markerBeforeCopy, "no INBOX file YET is not proof the move is done")

        // 26 s later the INBOX copy lands (the field case's timing).
        clock += 26
        try writeMessage(folder: "INBOX", box: "new", messageID: id)
        try await notmuchNew()
        let adopted = await eng.reconcile()
        XCTAssertFalse(adopted)
        let inbox = try await hasTag(notmuch, id: id, "inbox")
        XCTAssertFalse(inbox, "a late INBOX copy of a moved message must not be re-inboxed")

        // Long after, the marker holds while the INBOX copy is still local…
        advancePastGrace()
        _ = await eng.reconcile()
        let markerWithCopy = try await hasTag(notmuch, id: id, InboxAdoptionEngine.unboxedTag)
        XCTAssertTrue(markerWithCopy, "the marker must persist while a file sits in INBOX")

        // …and clears a grace after the server expunges it.
        let current = try await notmuch.files(matching: NotmuchClient.unexcludedSelector(forMessageID: id))
        let inboxPath = try XCTUnwrap(current.first { $0.contains("/INBOX/") })
        try FileManager.default.removeItem(atPath: inboxPath)
        try await notmuchNew()
        _ = await eng.reconcile()
        advancePastGrace()
        _ = await eng.reconcile()
        let markerAfter = try await hasTag(notmuch, id: id, InboxAdoptionEngine.unboxedTag)
        XCTAssertFalse(markerAfter, "the marker must eventually self-clean")
        let inboxAfter = try await hasTag(notmuch, id: id, "inbox")
        XCTAssertFalse(inboxAfter)
    }

    // MARK: - Marker grace (pure)

    func test_markerGrace_needsBothTimeAndASecondPass() {
        typealias G = InboxAdoptionEngine.MarkerGrace
        let t0 = Date(timeIntervalSince1970: 1_000)

        // First sighting never settles, however late.
        let first = G.step([:], eligible: ["a"], now: t0)
        XCTAssertEqual(first.settled, [])
        XCTAssertEqual(first.sightings["a"], .init(firstSeen: t0, passes: 1))

        // A second pass inside the time bound (an IDLE burst) does not settle.
        let quick = G.step(first.sightings, eligible: ["a"], now: t0 + 30)
        XCTAssertEqual(quick.settled, [])
        XCTAssertEqual(quick.sightings["a"], .init(firstSeen: t0, passes: 2))

        // Past the time bound on a later pass → settled and forgotten.
        let late = G.step(quick.sightings, eligible: ["a"], now: t0 + G.minimumAge)
        XCTAssertEqual(late.settled, ["a"])
        XCTAssertNil(late.sightings["a"])
    }

    func test_markerGrace_reappearingInboxCopyRestartsTheGrace() {
        typealias G = InboxAdoptionEngine.MarkerGrace
        let t0 = Date(timeIntervalSince1970: 1_000)
        let first = G.step([:], eligible: ["a", "b"], now: t0)
        // "a" gained an INBOX file (not eligible) → forgotten; "b" carries on.
        let gap = G.step(first.sightings, eligible: ["b"], now: t0 + 60)
        XCTAssertNil(gap.sightings["a"])
        XCTAssertEqual(gap.sightings["b"]?.passes, 2)
        // "a" eligible again much later: a fresh first sighting, not settled.
        let again = G.step(gap.sightings, eligible: ["a", "b"], now: t0 + G.minimumAge + 60)
        XCTAssertEqual(again.settled, ["b"])
        XCTAssertEqual(again.sightings["a"], .init(firstSeen: t0 + G.minimumAge + 60, passes: 1))
    }
}
