import XCTest
@testable import Vireo

/// GitLab #21 — the stores that used to encode + write on the main actor now
/// hand a snapshot to `StoreWriter`, which writes on one serial queue. The
/// contract each one must keep: a save followed IMMEDIATELY by another save
/// persists the LATER state. Every test waits on `StoreWriter.flush()` (a
/// continuation resumed by the queue) — never a sleep — then reloads.
///
/// Files land in the per-test scratch profile `TestBundleObserver` installs.
@MainActor
final class StoreWriterOrderingTests: XCTestCase {

    private func scratch(_ name: String) -> URL {
        BundledTools.supportDirectory.appendingPathComponent(name)
    }

    // MARK: - The writer

    func test_writer_lastOfManyWritesWins() async throws {
        let target = scratch("ordering.json")
        for i in 0..<200 { StoreWriter.shared.write(["n": i], to: target) }
        await StoreWriter.shared.flush()
        let decoded = try JSONDecoder().decode([String: Int].self, from: Data(contentsOf: target))
        XCTAssertEqual(decoded["n"], 199)
    }

    func test_writer_synchronousReadSeesAnEarlierWrite() throws {
        let target = scratch("read-after-write.json")
        StoreWriter.shared.write(["k": "v"], to: target)
        let data = try XCTUnwrap(StoreWriter.shared.readSynchronously(target))
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: data), ["k": "v"])
    }

    func test_writer_performIsOrderedAfterEarlierWrites() async {
        let target = scratch("then-removed.json")
        StoreWriter.shared.write(["k": 1], to: target)
        StoreWriter.shared.perform { try? FileManager.default.removeItem(at: target) }
        await StoreWriter.shared.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }

    func test_writer_aFailedWriteDoesNotStopLaterOnes() async throws {
        let unwritable = scratch("no-such-dir/x.json")
        let target = scratch("after-failure.json")
        StoreWriter.shared.write(["k": 1], to: unwritable)
        StoreWriter.shared.write(["k": 2], to: target)
        await StoreWriter.shared.flush()
        XCTAssertEqual(try JSONDecoder().decode([String: Int].self, from: Data(contentsOf: target)), ["k": 2])
    }

    // MARK: - One per moved store

    func test_workflowStateStore_laterSaveWins() async {
        let id = UUID()
        let store = WorkflowStateStore()
        store.recordLLMSpend(id, calls: 1, day: "2026-10-06")
        store.recordLLMSpend(id, calls: 2, day: "2026-10-06")
        await StoreWriter.shared.flush()
        XCTAssertEqual(WorkflowStateStore().llmCallsToday(id, day: "2026-10-06"), 3)
    }

    func test_moveRetryStore_laterSaveWins() async {
        let intent = MailIntent(accountMaildir: "acct", messageID: "m1", sourceFolder: "INBOX",
                                kind: .moveTo(folder: "Work"))
        let store = MoveRetryStore()
        _ = store.park([intent])
        store.clear([intent])
        await StoreWriter.shared.flush()
        XCTAssertTrue(MoveRetryStore().entries.isEmpty, "the clear must not be overtaken by the park")
    }

    func test_senderKindStore_laterSaveWins() async {
        let url = scratch("sender-kinds.json")
        let store = SenderKindStore(url: url)
        store.set("a@b.com", .receipt)
        store.set("a@b.com", .notification)
        await StoreWriter.shared.flush()
        XCTAssertEqual(SenderKindStore(url: url).kind(for: "a@b.com"), .notification)
    }

    func test_calendarRSVPStore_laterSaveWins() async {
        let store = CalendarRSVPStore()
        store.record(.accepted, uid: "uid-1", account: "me@example.com")
        store.record(.declined, uid: "uid-1", account: "me@example.com")
        await StoreWriter.shared.flush()
        XCTAssertEqual(CalendarRSVPStore().response(forUID: "uid-1"), .declined)
    }

    func test_senderOverrideStore_laterSaveWins() async {
        let url = scratch("sender-overrides.json")
        let store = SenderOverrideStore(url: url)
        _ = store.set(.automated, for: "a@b.com")
        _ = store.set(.person, for: "a@b.com")
        await StoreWriter.shared.flush()
        XCTAssertEqual(SenderOverrideStore(url: url).verdict(for: "a@b.com"), .person)
    }

    func test_subscriptionStore_laterSaveWins() async throws {
        let key = "list@example.com"
        let info = try XCTUnwrap(UnsubscribeInfo(listUnsubscribe: "<https://example.com/unsub>",
                                                 post: "List-Unsubscribe=One-Click"))
        let store = SubscriptionStore()
        store.record(Subscription(id: key, senderName: "Example List", senderEmail: key,
                                  info: info, lastSubject: "Hello", lastSeen: Date()))
        store.setUnsubscribed(key, true)
        await StoreWriter.shared.flush()
        XCTAssertEqual(SubscriptionStore().items[key]?.unsubscribed, true)
    }

    func test_abuseReportStore_laterSaveWins() async {
        let store = AbuseReportStore()
        store.record(AbuseReport(date: Date(), reportedSender: "spam@example.com",
                                 reportedSubject: "Buy", recipients: ["abuse@example.net"]))
        store.clear()
        await StoreWriter.shared.flush()
        XCTAssertTrue(AbuseReportStore().reports.isEmpty)
    }

    func test_senderRuleStore_laterSaveWins() async {
        let url = scratch("sender-rules.json")
        let store = SenderRuleStore(url: url)
        store.trust("a@b.com")
        store.markSpam("a@b.com")
        await StoreWriter.shared.flush()
        XCTAssertEqual(SenderRuleStore(url: url).rule(for: "a@b.com")?.isSpam, true)
    }

    func test_workflowActivityLog_laterSaveWins() async {
        let id = UUID()
        func entry(_ subject: String) -> WorkflowActivityLog.Entry {
            WorkflowActivityLog.Entry(date: Date(), workflowID: id, workflowName: "w",
                                      messageID: subject, subject: subject, from: "f",
                                      actions: ["archive"], failures: [])
        }
        let log = WorkflowActivityLog()
        log.append(entry("first"))
        log.append(entry("second"))
        await StoreWriter.shared.flush()
        XCTAssertEqual(Set(WorkflowActivityLog().recent(for: id).map(\.subject)), ["first", "second"])
    }

    func test_readerViewMemory_laterSaveWins() async {
        let url = scratch("reader-view-memory.json")
        let store = ReaderViewMemoryStore(url: url)
        store.setSenderPref(.init(original: true, loadImages: true), for: "a@b.com")
        store.setSenderPref(.init(original: false, loadImages: false), for: "a@b.com")
        await StoreWriter.shared.flush()
        XCTAssertEqual(ReaderViewMemoryStore(url: url).senderPref(for: "a@b.com"),
                       .init(original: false, loadImages: false))
    }

    func test_reminderStore_laterSaveWins() async {
        let url = scratch("reminders.json")
        let reminder = MailReminder(kind: .reminder, messageID: "m1", subject: "s", sender: "f",
                                    fireDate: Date().addingTimeInterval(3600))
        let store = ReminderStore(url: url, scheduler: NoopScheduler())
        store.add(reminder)
        store.remove(reminder.id)
        store.recordWake(messageID: "m1", at: Date(timeIntervalSinceNow: -60))
        store.recordWake(messageID: "m2")
        await StoreWriter.shared.flush()
        let reloaded = ReminderStore(url: url, scheduler: NoopScheduler())
        XCTAssertTrue(reloaded.items.isEmpty, "the remove must not be overtaken by the add")
        XCTAssertEqual(Set(reloaded.recentWakes.keys), ["m1", "m2"])
    }

    func test_configFile_laterSaveWins() async {
        var first = MailConfig(servers: [], accounts: [])
        first.defaultAccount = "first@example.com"
        var second = first
        second.defaultAccount = "second@example.com"
        ConfigFile.save(first)
        ConfigFile.save(second)
        await StoreWriter.shared.flush()
        XCTAssertEqual(ConfigFile.load().defaultAccount, "second@example.com")
    }

    func test_draftStore_laterSaveWins_andDeleteIsNotOvertaken() async {
        let store = DraftStore()
        let draft = ComposeDraft(subject: "v1")
        store.save(draft)
        draft.subject = "v2"
        let saved = expectation(description: "second save reported")
        store.save(draft) { ok in
            XCTAssertTrue(ok)
            saved.fulfill()
        }
        await fulfillment(of: [saved])
        XCTAssertEqual(store.loadAll().first { $0.id == draft.id }?.subject, "v2")

        store.save(draft)
        store.delete(draft.id)
        await StoreWriter.shared.flush()
        XCTAssertFalse(store.exists(draft.id), "a delete enqueued after a save must win")
    }

    private final class NoopScheduler: NotificationScheduling {
        func schedule(_ reminder: MailReminder) {}
        func cancel(identifiers: [String]) {}
    }
}
