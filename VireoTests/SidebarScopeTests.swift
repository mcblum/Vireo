import XCTest
@testable import Vireo

/// The sidebar reads the account/group scope back out of `sidebarSelection`
/// (no new state) — these pin that reading against the `folderContext` rules,
/// and the row-state rule that marks the scope row as a choice, not a selection.
final class SidebarScopeTests: XCTestCase {
    private let maildirs = ["work": "work@example.com", "home": "home@example.com"]
    private let groups: Set<String> = ["All Accounts", "Family"]

    private func scope(_ sel: String?) -> SidebarScope? {
        // Through the wire codec on purpose: these pin the persisted strings.
        SidebarScope.from(selection: sel.flatMap(SidebarRoute.init(rawString:)),
                          accountIDByMaildir: maildirs, groupNames: groups)
    }

    func testGroupInboxSelectionIsThatGroup() {
        XCTAssertEqual(scope("gfolder:Inbox:All Accounts"), .group("All Accounts"))
        XCTAssertEqual(scope("gfolder:Sent:Family"), .group("Family"))
        XCTAssertEqual(scope("group:Family"), .group("Family"))
    }

    func testUnknownGroupIsUnscoped() {
        XCTAssertNil(scope("gfolder:Inbox:Deleted Group"))
        XCTAssertNil(scope("group:Nope"))
        XCTAssertNil(scope("gfolder:malformed"))
    }

    func testAccountFolderSelectionIsThatAccount() {
        XCTAssertEqual(scope("folder:work/INBOX"), .account("work@example.com"))
        XCTAssertEqual(scope("folder:home/Receipts/2026"), .account("home@example.com"))
        // A synthetic container keeps its account too (0.0.74).
        XCTAssertEqual(scope("vfolder:work/Clients"), .account("work@example.com"))
    }

    func testBareAccountIDIsThatAccount() {
        XCTAssertEqual(scope("home@example.com"), .account("home@example.com"))
    }

    func testFolderOfAnUnknownMaildirIsUnscoped() {
        XCTAssertNil(scope("folder:gone/INBOX"))
    }

    func testNestsFlocksAndSmartMailboxesAreUnscoped() {
        for sel in ["saved:abc", "kind:receipt", "snoozed", "fallen", "inbox", "unread", "all", "nestgroup:X"] {
            XCTAssertNil(scope(sel), sel)
        }
        XCTAssertNil(scope(nil))
    }

    // MARK: - Row state: ONE resolver for every row (2026-10-02)
    //
    // Full strength only for the active destination, the scope it sits in,
    // and the hovered row; every other navigable row, in EVERY section, is
    // `.inactive` (dimmed).

    /// A miniature sidebar: ACCOUNTS rows (with their scopes) and destination
    /// rows from every other section, by selection id.
    private let accountsSection: [(id: String, scope: SidebarScope)] = [
        ("gfolder:Inbox:All Accounts", .group("All Accounts")),
        ("work@example.com", .account("work@example.com")),
        ("home@example.com", .account("home@example.com")),
        ("group:Family", .group("Family")),
    ]
    private let destinations = [
        "folder:work/INBOX", "folder:work/Receipts",           // MAILBOXES/FOLDERS
        "inbox", "unread",                                     // smart mailboxes
        "saved:abc", "saved:def", "nestgroup:Trips", "snoozed", // NESTS
        "kind:receipt", "kind:travel",                         // FLOCKS
    ]

    /// Mirrors SidebarView.scopeMarking.
    private func accountState(_ row: (id: String, scope: SidebarScope), sel: String?,
                              collapsedMembers: [String] = []) -> SidebarRowState {
        SidebarRowState.resolve(
            isSelected: sel == row.id,
            holdsSelection: SidebarRowState.holds(rowScope: row.scope, currentScope: scope(sel),
                                                  collapsedMemberIDs: collapsedMembers),
            hasSelection: sel != nil)
    }

    /// Mirrors SidebarView.destinationMarking.
    private func destinationState(_ id: String, sel: String?, holds: Bool = false) -> SidebarRowState {
        SidebarRowState.resolve(isSelected: sel == id, holdsSelection: holds, hasSelection: sel != nil)
    }

    /// Every row that is NOT dimmed, by id.
    private func fullStrength(sel: String?) -> [String] {
        accountsSection.filter { accountState($0, sel: sel) != .inactive }.map(\.id)
            + destinations.filter { destinationState($0, sel: sel) != .inactive }
    }

    func testTheSelectedRowIsActive() {
        XCTAssertEqual(SidebarRowState.resolve(isSelected: true, hasSelection: true), .active)
        XCTAssertEqual(SidebarRowState.resolve(isSelected: true, holdsSelection: true, hasSelection: true), .active)
    }

    func testANestSelectionDimsEveryOtherRowInEverySection() {
        // Owner, 2026-10-02: accounts must NOT come back to full strength when
        // a nest is selected — the active nest alone is bright.
        XCTAssertEqual(fullStrength(sel: "saved:abc"), ["saved:abc"])
        for row in accountsSection {
            XCTAssertEqual(accountState(row, sel: "saved:abc"), .inactive, row.id)
        }
    }

    func testFlockAndSmartMailboxSelectionsDimEveryAccountRowToo() {
        for sel in ["kind:receipt", "unread", "snoozed"] {
            XCTAssertEqual(fullStrength(sel: sel), [sel], sel)
        }
    }

    func testAnAccountFolderSelectionLeavesTheScopeAndTheFolderBright() {
        let sel = "folder:work/Receipts"
        XCTAssertEqual(fullStrength(sel: sel), ["work@example.com", sel])
        XCTAssertEqual(accountState(accountsSection[1], sel: sel), .scope)
        XCTAssertEqual(destinationState(sel, sel: sel), .active)
        XCTAssertEqual(destinationState("folder:work/INBOX", sel: sel), .inactive)
        XCTAssertEqual(destinationState("saved:abc", sel: sel), .inactive)
    }

    func testAllAccountsIsTheScopeWhileItsInboxIsSelected() {
        let current = scope("gfolder:Inbox:All Accounts")
        XCTAssertTrue(SidebarRowState.holds(rowScope: .group("All Accounts"), currentScope: current))
        XCTAssertFalse(SidebarRowState.holds(rowScope: .account("work@example.com"), currentScope: current))
        // The All Accounts row's own id IS that selection, so it reads active.
        XCTAssertEqual(accountState(accountsSection[0], sel: "gfolder:Inbox:All Accounts"), .active)
        XCTAssertEqual(accountState(accountsSection[3], sel: "gfolder:Inbox:All Accounts"), .inactive)
    }

    func testAGroupIsTheScopeWhileItsCommonSentIsSelected() {
        let sel = "gfolder:Sent:Family"
        XCTAssertEqual(accountState(accountsSection[3], sel: sel), .scope)
        XCTAssertEqual(accountState(accountsSection[0], sel: sel), .inactive)
    }

    func testAnAccountRowShowingAllItsMailIsActiveAndAloneBright() {
        let sel = "work@example.com"
        XCTAssertEqual(accountState(accountsSection[1], sel: sel), .active)
        XCTAssertEqual(fullStrength(sel: sel), [sel])
    }

    func testNothingDimsWithNoSelection() {
        for row in accountsSection { XCTAssertEqual(accountState(row, sel: nil), .none) }
        for id in destinations { XCTAssertEqual(destinationState(id, sel: nil), .none) }
    }

    // MARK: - Collapsed parents stand in for a hidden active row

    func testACollapsedAccountGroupStandsInForItsScopedMember() {
        let family: (id: String, scope: SidebarScope) = ("group:Family", .group("Family"))
        let members = ["home@example.com"]
        XCTAssertEqual(accountState(family, sel: "folder:home/INBOX", collapsedMembers: members), .scope)
        XCTAssertEqual(accountState(family, sel: "home@example.com", collapsedMembers: members), .scope)
        // Expanded (no collapsed members), the member row itself carries it.
        XCTAssertEqual(accountState(family, sel: "folder:home/INBOX"), .inactive)
        // A non-member scope never lights it.
        XCTAssertEqual(accountState(family, sel: "folder:work/INBOX", collapsedMembers: members), .inactive)
    }

    func testACollapsedDestinationParentHoldingTheSelectionIsFullStrength() {
        XCTAssertEqual(destinationState("nestgroup:Trips", sel: "saved:abc", holds: true), .scope)
        XCTAssertEqual(destinationState("nestgroup:Trips", sel: "saved:abc"), .inactive)
    }

    // MARK: - Opacity

    func testOnlyInactiveRowsDimAndHoverLiftsThem() {
        XCTAssertEqual(SidebarRowState.contentOpacity(state: .inactive, isHovering: false),
                       Theme.sidebarInactiveScopeOpacity)
        XCTAssertEqual(SidebarRowState.contentOpacity(state: .inactive, isHovering: true), 1)
        for state in [SidebarRowState.active, .scope, .none] {
            XCTAssertEqual(SidebarRowState.contentOpacity(state: state, isHovering: false), 1)
            XCTAssertEqual(SidebarRowState.contentOpacity(state: state, isHovering: true), 1)
        }
    }

    // MARK: - Label weight (bold = unread > medium = active/scope > regular)

    func testUnreadIsBoldWhetherOrNotTheRowIsActive() {
        XCTAssertEqual(SidebarRowState.labelWeight(isUnread: true, isActiveOrScope: true), .semibold)
        XCTAssertEqual(SidebarRowState.labelWeight(isUnread: true, isActiveOrScope: false), .semibold)
    }

    func testActiveOrScopeWithoutUnreadIsMediumElseRegular() {
        XCTAssertEqual(SidebarRowState.labelWeight(isUnread: false, isActiveOrScope: true), .medium)
        XCTAssertEqual(SidebarRowState.labelWeight(isUnread: false, isActiveOrScope: false), .regular)
    }

    func testOnlyActiveAndScopeCountAsFullStrengthMarks() {
        XCTAssertTrue(SidebarRowState.active.isActiveOrScope)
        XCTAssertTrue(SidebarRowState.scope.isActiveOrScope)
        XCTAssertFalse(SidebarRowState.inactive.isActiveOrScope)
        XCTAssertFalse(SidebarRowState.none.isActiveOrScope)
    }

    func testDimmingIsQuieterButComfortablyReadable() {
        // Below full strength, comfortably above secondaryLabelColor (~0.5–0.55)
        // — never "disabled" — and not so close to 1 that it stops reading.
        XCTAssertEqual(Theme.sidebarInactiveScopeOpacity, 0.78)
        XCTAssertLessThan(Theme.sidebarInactiveScopeOpacity, 0.85)
        XCTAssertGreaterThan(Theme.sidebarInactiveScopeOpacity, 0.6)
    }
}
