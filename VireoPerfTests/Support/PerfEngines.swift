import Foundation
@testable import Vireo

/// The hot engines wired to a `FakeNotmuchIndex` at `PerfScale`, the way
/// AppState wires them to the real client. Everything lives under the
/// per-test scratch profile TestBundleObserver installs.
@MainActor
enum PerfEngines {

    /// FolderScanner strips the root prefix from enumerated paths, and the
    /// enumerator reports `/private/var/…` for a `/var/…` temp root, so the
    /// maildir root must be realpath(3)'d before any folder scan.
    static func useRealpathMaildirRoot() throws {
        let root = URL(fileURLWithPath: MbsyncConfig.maildirRoot)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        guard let real = realpath(root.path, nil) else { return }
        defer { free(real) }
        MbsyncConfig.maildirRootOverride = String(cString: real)
    }

    /// INBOX for every account plus every label, as empty maildir folders.
    static func makeMaildirs() throws {
        let paths = PerfFixtures.accounts.map { "\($0.maildir)/INBOX" } + PerfFixtures.labels.map(\.notmuchPath)
        for path in paths {
            let cur = URL(fileURLWithPath: MbsyncConfig.maildirRoot).appendingPathComponent("\(path)/cur")
            try FileManager.default.createDirectory(at: cur, withIntermediateDirectories: true)
        }
    }

    /// Stub every `threadIDs` selector FolderMembershipIndex issues.
    static func stubFolderIndex(_ index: FakeNotmuchIndex) async {
        for (path, ids) in PerfFixtures.threadsByLabel() { await index.stubThreadIDs("folder:\"\(path)\"", ids) }
        for (maildir, ids) in PerfFixtures.threadsByAccount() { await index.stubThreadIDs("path:\(maildir)/**", ids) }
    }

    static func membershipIndex(_ index: FakeNotmuchIndex) -> FolderMembershipIndex {
        FolderMembershipIndex(notmuch: index, folders: { PerfFixtures.labels }, warmFolders: {},
                              allAccountMaildirs: { PerfFixtures.accounts.map(\.maildir) })
    }

    static func folderStore(_ index: FakeNotmuchIndex) async -> FolderStore {
        let accounts = PerfFixtures.accounts
        let store = FolderStore(notmuch: index, hooks: .init(
            accounts: { accounts }, mailServer: { _ in nil },
            smtpAuth: { _, _ in .login(password: "x") }, reindex: {}, bumpInboxVersion: {},
            refreshMail: {}, refreshUnreadCounts: {}, remapSelection: { _, _ in },
            publishPurge: { _, _ in }, rekeyExternalPaths: { _, _, _, _ in }))
        for account in accounts { await store.warmFolderCache(for: account) }
        return store
    }

    static func unreadScope() -> UnreadCounter.Scope {
        let accounts = PerfFixtures.accounts
        let nests = (0..<6).map { SavedSearch(name: "Nest \($0)", query: "tag:inbox and from:shop\($0)") }
        return UnreadCounter.Scope(groups: [MailGroup(name: "All Accounts", accounts: accounts.map(\.id)),
                                            MailGroup(name: "Work", accounts: accounts.prefix(6).map(\.id))],
                                   accounts: accounts, nests: nests)
    }

    /// The query `ContactStore.sentQuery` compiles for the perf accounts.
    static var sentQuery: String {
        NotmuchQuery.anyOf(PerfFixtures.accounts.map { .from($0.address) }).string
    }

    /// A ContactStore whose whole-store scan answers come from stubs at 30k.
    static func contactStore(_ index: FakeNotmuchIndex) async -> ContactStore {
        await index.stubAddresses("", PerfFixtures.addressPass())
        await index.stubRecipientCounts(sentQuery, PerfFixtures.timesEmailed())
        let accounts = PerfFixtures.accounts
        let rules = SenderRuleStore(url: BundledTools.supportDirectory.appendingPathComponent("rules.json"))
        return ContactStore(notmuch: index, senderRules: rules, hooks: .init(
            accounts: { accounts }, backgroundWork: { _ in }, rebuildSpamFilter: {}))
    }

    /// Mail from people already in the book, to an account — a sync that
    /// brings nobody new: the contacts top-up sees only resights.
    static func knownArrivals(_ count: Int) -> [FakeNotmuchIndex.Message] {
        let me = PerfFixtures.accounts[0]
        return (0..<count).map { i in
            FakeNotmuchIndex.Message(
                id: "known-\(i)@perf.example", threadID: "known-\(i)",
                from: PerfFixtures.person(i * 7), to: [EmailAddress(name: "Me", address: me.address)],
                date: Date().addingTimeInterval(-Double(i)), folders: ["\(me.maildir)/INBOX"])
        }
    }

    /// New mail since the last scan — what one sync's incremental contact
    /// top-up folds in: `count` arrivals from new and known people, dated now.
    static func newArrivals(_ count: Int) -> [FakeNotmuchIndex.Message] {
        let me = PerfFixtures.accounts[0]
        return (0..<count).map { i in
            let sender = PerfFixtures.person(i % 2 == 0 ? i : PerfScale.contacts + i)   // half known, half new
            let mine = i % 5 == 0
            return FakeNotmuchIndex.Message(
                id: "arrival-\(i)@perf.example", threadID: "arrival-\(i)",
                from: mine ? EmailAddress(name: "Me", address: me.address) : sender,
                to: mine ? [sender] : [EmailAddress(name: "Me", address: me.address)],
                date: Date().addingTimeInterval(-Double(i)), folders: ["\(me.maildir)/INBOX"])
        }
    }
}
