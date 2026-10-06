import XCTest
@testable import Vireo

/// The message-list scope header (STYLEGUIDE ▸ Rows, 0.0.76): a design pass on
/// 0.0.75 screenshots noted that with All Accounts and Inbox both selected,
/// nothing above the list said so. Pins the formatter against the sidebar id
/// vocabulary `QueryBuilder.query(for:)` defines, so the header and
/// the actual query can never disagree about what a selection means.
final class ListScopeTitleTests: XCTestCase {
    private let allAccounts = "All Accounts"

    private func account(_ name: String, maildir: String) -> Account {
        Account(displayName: name, address: "\(name.lowercased())@example.com",
               username: "\(name.lowercased())@example.com", server: "imap.example.com",
               maildir: maildir, keychainService: "test")
    }

    // MARK: - The brief's own examples

    func testDefaultSelectionIsInboxAllAccounts() {
        let title = ListScopeTitle.title(sidebarSelection: nil, isExplicitSearch: false, searchText: "",
                                         accounts: [], savedSearches: [], allAccountsLabel: allAccounts)
        XCTAssertEqual(title, "Inbox · All Accounts")
    }

    func testInboxSmartMailboxIsInboxAllAccounts() {
        let title = ListScopeTitle.title(sidebarSelection: SidebarRoute(rawString: "inbox"), isExplicitSearch: false, searchText: "",
                                         accounts: [], savedSearches: [], allAccountsLabel: allAccounts)
        XCTAssertEqual(title, "Inbox · All Accounts")
    }

    /// A group's Inbox row ("gfolder:Inbox:<group>") — e.g. clicking a "Personal"
    /// account GROUP defaults to its inbox.
    func testGroupInboxNamesTheGroup() {
        let id = "gfolder:\(CommonFolder.inbox.rawValue):Personal"
        let title = ListScopeTitle.title(sidebarSelection: SidebarRoute(rawString: id), isExplicitSearch: false, searchText: "",
                                         accounts: [], savedSearches: [], allAccountsLabel: allAccounts)
        XCTAssertEqual(title, "Inbox · Personal")
    }

    func testFlockIsAlwaysAllAccounts() {
        let title = ListScopeTitle.title(sidebarSelection: SidebarRoute(rawString: "kind:receipt"), isExplicitSearch: false, searchText: "",
                                         accounts: [], savedSearches: [], allAccountsLabel: allAccounts)
        XCTAssertEqual(title, "\(MailKind.receipt.title) · All Accounts")
    }

    func testExplicitSearchOverridesScope() {
        let title = ListScopeTitle.title(sidebarSelection: SidebarRoute(rawString: "kind:receipt"), isExplicitSearch: true,
                                         searchText: "invoice", accounts: [], savedSearches: [],
                                         allAccountsLabel: allAccounts)
        XCTAssertEqual(title, "Search: invoice")
    }

    func testExplicitSearchWithNoTypedTextStillReadsAsSearch() {
        // Chip-only searches (no free text) are still explicit — the formatter
        // must not show a bare "Search: " with nothing after the colon.
        let title = ListScopeTitle.title(sidebarSelection: SidebarRoute(rawString: "inbox"), isExplicitSearch: true, searchText: "  ",
                                         accounts: [], savedSearches: [], allAccountsLabel: allAccounts)
        XCTAssertEqual(title, "Search")
    }

    // MARK: - A Nest occupying the search bar is still browsing, not searching

    func testSelectedNestIsNotTreatedAsExplicitSearch() {
        // The caller is responsible for passing AppState.isExplicitSearch, which
        // is false while a selected Nest's OWN definition occupies the bar —
        // this pins that the formatter trusts that flag rather than re-deriving
        // "is there text in the bar" itself.
        let saved = SavedSearch(name: "Marketing", query: "tag:promotion")
        let title = ListScopeTitle.title(sidebarSelection: saved.route, isExplicitSearch: false,
                                         searchText: "tag:promotion", accounts: [], savedSearches: [saved],
                                         allAccountsLabel: allAccounts)
        XCTAssertEqual(title, "Marketing · All Accounts")
    }

    // MARK: - Folders

    func testFolderNamesTheOwningAccountAndTidiesTheRoleCasing() {
        let personal = account("Personal", maildir: "personal")
        let title = ListScopeTitle.title(sidebarSelection: SidebarRoute(rawString: "folder:personal/INBOX"), isExplicitSearch: false,
                                         searchText: "", accounts: [personal], savedSearches: [],
                                         allAccountsLabel: allAccounts)
        XCTAssertEqual(title, "Inbox · Personal")
    }

    func testCustomFolderKeepsItsOwnName() {
        let work = account("Work", maildir: "work")
        let title = ListScopeTitle.title(sidebarSelection: SidebarRoute(rawString: "folder:work/Clients"), isExplicitSearch: false,
                                         searchText: "", accounts: [work], savedSearches: [],
                                         allAccountsLabel: allAccounts)
        XCTAssertEqual(title, "Clients · Work")
    }

    func testFolderWithNoMatchingAccountOmitsTheAccountScope() {
        let title = ListScopeTitle.title(sidebarSelection: SidebarRoute(rawString: "folder:ghost/INBOX"), isExplicitSearch: false,
                                         searchText: "", accounts: [], savedSearches: [],
                                         allAccountsLabel: allAccounts)
        XCTAssertEqual(title, "Inbox")
    }

    // MARK: - A bare account selection shows all its mail, not just the inbox

    func testBareAccountSelectionIsAllMail() {
        let work = account("Work", maildir: "work")
        let title = ListScopeTitle.title(sidebarSelection: .account(work.id), isExplicitSearch: false, searchText: "",
                                         accounts: [work], savedSearches: [], allAccountsLabel: allAccounts)
        XCTAssertEqual(title, "All Mail · Work")
    }

    // MARK: - Nests and Nest groups

    func testSavedSearchNamesTheNest() {
        let saved = SavedSearch(name: "Receipts", query: "tag:receipt")
        let title = ListScopeTitle.title(sidebarSelection: saved.route, isExplicitSearch: false, searchText: "",
                                         accounts: [], savedSearches: [saved], allAccountsLabel: allAccounts)
        XCTAssertEqual(title, "Receipts · All Accounts")
    }

    func testNestGroupNamesTheGroup() {
        let title = ListScopeTitle.title(sidebarSelection: SidebarRoute(rawString: "nestgroup:Money"), isExplicitSearch: false,
                                         searchText: "", accounts: [], savedSearches: [],
                                         allAccountsLabel: allAccounts)
        XCTAssertEqual(title, "Money · All Accounts")
    }

    // MARK: - Other smart mailboxes

    func testUnreadSmartMailbox() {
        let title = ListScopeTitle.title(sidebarSelection: SidebarRoute(rawString: "unread"), isExplicitSearch: false, searchText: "",
                                         accounts: [], savedSearches: [], allAccountsLabel: allAccounts)
        XCTAssertEqual(title, "Unread · All Accounts")
    }

    // MARK: - Stale/unknown ids fall back like QueryBuilder's own default arm

    func testUnknownSelectionFallsBackToInboxAllAccounts() {
        let title = ListScopeTitle.title(sidebarSelection: SidebarRoute(rawString: "kindgone:whatever"), isExplicitSearch: false,
                                         searchText: "", accounts: [], savedSearches: [],
                                         allAccountsLabel: allAccounts)
        XCTAssertEqual(title, "Inbox · All Accounts")
    }
}
