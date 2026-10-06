import XCTest
@testable import Vireo

/// #13's attribution: the post-sync tail's segments measured ONE AT A TIME,
/// so the ranked "segment → ms on main" table comes from the same harness
/// that pins the cascade as a whole (PerfPostSyncCascadeTests).
///
/// Each test is one segment that runs on main between the final
/// `indexNewMail` and the end of `afterSync`, at the maintainer's scale:
///
/// - the folder-membership fold over 88k threads (`indexNewMail` →
///   `membershipIndex.refresh()`; off main since #19, measured here for the ranking),
/// - the sidebar badge recount (the `inboxVersion` bump → `UnreadCounter`),
/// - the sync-state journal comparison (`SyncForensics.compareJournals`,
///   runs right before the `sync: completed OK` line; off main since #13),
/// - the contacts top-up in its two shapes: resights only (the common
///   steady-state pass) and 40 arrivals with new people (a merge + publish +
///   cache write).
///
/// Not measurable here: SwiftUI body re-evaluation after a publish (no
/// window) and AppState's notmuch-bound orchestration (hygiene retag,
/// adoption, the workflow sweep — concrete `NotmuchClient`). Those are
/// covered by signposts (`App/Signposts.swift`) for Instruments.
@MainActor
final class PerfPostSyncSegmentsTests: XCTestCase {

    /// One budget for every segment: each is a slice of the cascade, so none
    /// may cost more than the whole cascade's pin (PerfPostSyncCascadeTests).
    /// After #13/#20 every segment measured ≤ 14 ms on main under load
    /// (2026-10-06); the 50 ms floor applies.
    static let segmentBudget = PerfBudget(mainThreadMs: 50, wallMs: nil)

    /// Folders per account that carry an mbsync journal (INBOX, Sent, Drafts,
    /// Trash, Spam, Archive and a few labels) — 24 × 10 = 240 journals.
    private static let boxesPerAccount = 10

    func test_segment_folderIndexFold() async throws {
        try PerfEngines.useRealpathMaildirRoot()
        try PerfEngines.makeMaildirs()
        let index = FakeNotmuchIndex()
        await PerfEngines.stubFolderIndex(index)
        let membership = PerfEngines.membershipIndex(index)

        let report = await MainThreadBudget.measure { await membership.rebuildIndex() }

        XCTAssertEqual(membership.accountsByThread.count, PerfScale.threads)
        assertWithinBudget(report, "post-sync segment: folder index fold (88k)", Self.segmentBudget)
    }

    func test_segment_badgeRecount() async throws {
        try PerfEngines.useRealpathMaildirRoot()
        try PerfEngines.makeMaildirs()
        let index = FakeNotmuchIndex()
        let folders = await PerfEngines.folderStore(index)
        let scope = PerfEngines.unreadScope()
        let counter = UnreadCounter(notmuch: index, folders: folders,
                                    hooks: .init(scope: { scope }, allMailScope: { _ in nil }))

        let report = await MainThreadBudget.measure { await counter.recount(scope) }

        XCTAssertEqual(counter.accountUnread.count, PerfScale.accounts)
        assertWithinBudget(report, "post-sync segment: badge recount (24 accts)", Self.segmentBudget)
    }

    func test_segment_journalCompare() async throws {
        try PerfEngines.useRealpathMaildirRoot()
        let root = URL(fileURLWithPath: MbsyncConfig.maildirRoot)
        let journal = Data(repeating: 0x41, count: 64 * 1024)
        for account in PerfFixtures.accounts {
            for box in 0..<Self.boxesPerAccount {
                let dir = root.appendingPathComponent("\(account.maildir)/Box\(box)")
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try journal.write(to: dir.appendingPathComponent(".mbsyncstate"))
            }
        }
        let before = SyncForensics.journalSnapshot(accounts: PerfFixtures.accounts)
        XCTAssertEqual(before.count, PerfScale.accounts * Self.boxesPerAccount)

        var anomalies: [String] = ["unset"]
        // The shape runOnce uses since #13: awaited from a detached task
        // (12–19 ms of directory listing + stats on main before).
        let report = await MainThreadBudget.measure {
            anomalies = await Task.detached {
                SyncForensics.compareJournals(before: before, accounts: PerfFixtures.accounts)
            }.value
        }

        XCTAssertEqual(anomalies, [])
        assertWithinBudget(report, "post-sync segment: journal compare (240)", Self.segmentBudget)
    }

    func test_segment_contactsTopUp_resightsOnly() async {
        let index = FakeNotmuchIndex()
        let contacts = await PerfEngines.contactStore(index)
        await contacts.scanAfterSync()
        await index.add(PerfEngines.knownArrivals(40))
        await contacts.scanAfterSync()            // folds in the account's own address once
        let before = contacts.contacts

        let report = await MainThreadBudget.measure { await contacts.scanAfterSync() }

        XCTAssertEqual(contacts.contacts, before, "resights alone publish nothing")
        assertWithinBudget(report, "post-sync segment: contacts top-up, resights only (30k)", Self.segmentBudget)
    }

    func test_segment_contactsTopUp_newPeople() async {
        let index = FakeNotmuchIndex()
        let contacts = await PerfEngines.contactStore(index)
        await contacts.scanAfterSync()
        await index.add(PerfEngines.newArrivals(40))
        let before = contacts.contacts.count

        let report = await MainThreadBudget.measure { await contacts.scanAfterSync() }

        XCTAssertGreaterThan(contacts.contacts.count, before)
        assertWithinBudget(report, "post-sync segment: contacts top-up, 40 arrivals (30k)", Self.segmentBudget)
    }
}
