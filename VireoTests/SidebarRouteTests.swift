import XCTest
@testable import Vireo

/// The `SidebarRoute` wire codec (#27). The string form is persisted under the
/// AppDefaults key `sidebarSelection` and doubles as row ids, so it must
/// round-trip EXACTLY the strings the `String?` era stored — a relaunch reads
/// the same string back into the same route, with no migration.
@MainActor
final class SidebarRouteTests: XCTestCase {

    /// Every kind, with the string the pre-#27 code produced for it.
    private let wireForms: [(String, SidebarRoute)] = [
        ("inbox", .inbox), ("unread", .unread), ("flagged", .flagged),
        ("spam", .spam), ("all", .all), ("snoozed", .snoozed),
        ("reminders", .reminders), ("scheduled", .scheduled), ("fallen", .fallen),
        ("folder:work/INBOX", .folder(path: "work/INBOX")),
        ("folder:gmail/[Gmail]/All Mail", .folder(path: "gmail/[Gmail]/All Mail")),
        ("vfolder:work/Clients", .vfolder(path: "work/Clients")),
        ("gfolder:Inbox:All Accounts", .groupFolder(.inbox, group: "All Accounts")),
        ("gfolder:Junk:Family", .groupFolder(.junk, group: "Family")),
        ("group:Family", .group("Family")),
        ("nestgroup:Money", .nestGroup("Money")),
        ("saved:3F2504E0-4F89-11D3-9A0C-0305E82C3301", .saved("3F2504E0-4F89-11D3-9A0C-0305E82C3301")),
        ("saved:Receipts", .saved("Receipts")),   // a pre-uuid, name-keyed nest
        ("kind:receipt", .kind(.receipt)),
        ("matt@example.com", .account("matt@example.com")),
    ]

    func testEveryKindDecodesToItsRoute() {
        for (raw, route) in wireForms {
            XCTAssertEqual(SidebarRoute(rawString: raw), route, raw)
        }
    }

    func testEveryKindRoundTripsStringToRouteToString() {
        for (raw, route) in wireForms {
            XCTAssertEqual(route.rawString, raw)
            XCTAssertEqual(SidebarRoute(rawString: raw)?.rawString, raw)
        }
    }

    func testEveryKindAndFolderRoleRoundTripsRouteToStringToRoute() {
        var routes = wireForms.map(\.1)
        routes += CommonFolder.allCases.map { .groupFolder($0, group: "G") }
        routes += MailKind.allCases.map { .kind($0) }
        for route in routes {
            XCTAssertEqual(SidebarRoute(rawString: route.rawString), route, route.rawString)
        }
    }

    // MARK: - Edge cases

    func testFolderPathKeepsColonsAndSlashesVerbatim() {
        for path in ["work/Clients/Acme: 2026", "a/b:c/d", "acct/[Gmail]/Spam", "x/:", "x/"] {
            let route = SidebarRoute.folder(path: path)
            XCTAssertEqual(route.rawString, "folder:\(path)")
            XCTAssertEqual(SidebarRoute(rawString: route.rawString), route)
            let synthetic = SidebarRoute.vfolder(path: path)
            XCTAssertEqual(SidebarRoute(rawString: synthetic.rawString), synthetic)
        }
    }

    func testGroupNamesMayContainColons() {
        // gfolder splits at the FIRST colon: a common folder never has one.
        let route = SidebarRoute.groupFolder(.sent, group: "Work: Clients")
        XCTAssertEqual(route.rawString, "gfolder:Sent:Work: Clients")
        XCTAssertEqual(SidebarRoute(rawString: "gfolder:Sent:Work: Clients"), route)
        XCTAssertEqual(SidebarRoute(rawString: "group:a:b"), .group("a:b"))
        XCTAssertEqual(SidebarRoute(rawString: "nestgroup:a:b"), .nestGroup("a:b"))
    }

    func testEmptyPayloadsStillRoundTrip() {
        for raw in ["folder:", "vfolder:", "group:", "nestgroup:", "saved:", "gfolder:Inbox:"] {
            XCTAssertEqual(SidebarRoute(rawString: raw)?.rawString, raw, raw)
        }
    }

    /// Anything unrecognised — a stale id, a kind/common folder this build no
    /// longer knows — lands in the `.account` catch-all: it still round-trips
    /// and still resolves to the inbox, exactly as the string era did.
    func testUnknownStringsRoundTripThroughTheCatchAll() {
        for raw in ["kind:gone", "gfolder:Bogus:Family", "gfolder:NoColon", "kindgone:whatever", "INBOX"] {
            XCTAssertEqual(SidebarRoute(rawString: raw), .account(raw), raw)
            XCTAssertEqual(SidebarRoute(rawString: raw)?.rawString, raw, raw)
        }
    }

    func testPrefixesDoNotShadowEachOther() {
        XCTAssertEqual(SidebarRoute(rawString: "vfolder:a/b"), .vfolder(path: "a/b"))
        XCTAssertEqual(SidebarRoute(rawString: "gfolder:Trash:a"), .groupFolder(.trash, group: "a"))
        XCTAssertEqual(SidebarRoute(rawString: "nestgroup:x"), .nestGroup("x"))
        XCTAssertEqual(SidebarRoute(rawString: "group:x"), .group("x"))
    }

    func testEmptyStringIsNotARoute() {
        XCTAssertNil(SidebarRoute(rawString: ""))
    }

    // MARK: - Relaunch: persisted string → route → string

    func testRestoredDefaultsAndLegacyNames() {
        XCTAssertEqual(SidebarRoute.restored(from: nil), .inbox)
        XCTAssertEqual(SidebarRoute.restored(from: ""), .inbox)
        XCTAssertEqual(SidebarRoute.restored(from: "purgatory"), .fallen, "the 0.0.53 rename")
        for (raw, route) in wireForms {
            XCTAssertEqual(SidebarRoute.restored(from: raw), route, raw)
        }
    }

    /// The real persistence path: AppState's didSet writes the wire string
    /// under the same key, and the launch initializer's reader
    /// (`restored(from:)`) turns that exact string back into the same route.
    func testSelectionPersistsAsTheSameWireStringAndRestoresTheSameRoute() {
        let state = AppState()   // isolated by TestBundleObserver (defaults + profile)
        for (raw, route) in wireForms {
            state.sidebarSelection = route
            let stored = AppDefaults.store.string(forKey: "sidebarSelection")
            XCTAssertEqual(stored, raw, "persisted in the pre-#27 string form")
            XCTAssertEqual(SidebarRoute.restored(from: stored), route, "a relaunch restores the same view")
        }
        state.sidebarSelection = nil
        XCTAssertNil(AppDefaults.store.string(forKey: "sidebarSelection"))
        XCTAssertEqual(SidebarRoute.restored(from: nil), .inbox)
    }

    // MARK: - Codable, the model ids, and the context read-outs

    func testCodableUsesTheWireString() throws {
        for (raw, route) in wireForms {
            let data = try JSONEncoder().encode([route])
            XCTAssertEqual(String(decoding: data, as: UTF8.self),
                           String(decoding: try JSONEncoder().encode([raw]), as: UTF8.self))
            XCTAssertEqual(try JSONDecoder().decode([SidebarRoute].self, from: data), [route])
        }
        XCTAssertThrowsError(try JSONDecoder().decode([SidebarRoute].self, from: Data(#"[""]"#.utf8)))
    }

    func testModelIdsAreTheirRoutesWireForm() {
        let folder = MailFolder.classify(accountMaildir: "work", relativePath: "Clients/Acme")
        XCTAssertEqual(folder.id, "folder:work/Clients/Acme")
        XCTAssertEqual(folder.route, .folder(path: "work/Clients/Acme"))
        let nest = SavedSearch(name: "Receipts", query: "tag:receipt")
        XCTAssertEqual(nest.id, "saved:\(nest.uuid.uuidString)")
        XCTAssertEqual(SidebarRoute(rawString: nest.id), nest.route)
        XCTAssertEqual(MailGroup(name: "Family", accounts: []).id, "group:Family")
        XCTAssertEqual(NestGroup(name: "Money").id, "nestgroup:Money")
    }

    func testFolderTreeNodeRoutes() throws {
        let tree = FolderTree.build([MailFolder.classify(accountMaildir: "work", relativePath: "Work/Clients")])
        let parent = try XCTUnwrap(tree.first)
        XCTAssertTrue(parent.isSynthetic)
        XCTAssertEqual(parent.route, .vfolder(path: "work/Work"))
        XCTAssertEqual(parent.id, "vfolder:work/Work")
        XCTAssertEqual(parent.children.first?.route, .folder(path: "work/Work/Clients"))
    }

    func testContextReadOuts() {
        XCTAssertEqual(SidebarRoute.folder(path: "work/INBOX").folderMaildir, "work")
        XCTAssertEqual(SidebarRoute.vfolder(path: "home/Work").folderMaildir, "home")
        XCTAssertEqual(SidebarRoute.folder(path: "solo").folderMaildir, "solo")
        XCTAssertNil(SidebarRoute.inbox.folderMaildir)
        XCTAssertEqual(SidebarRoute.folder(path: "work/INBOX").folderPath, "work/INBOX")
        XCTAssertNil(SidebarRoute.vfolder(path: "work/INBOX").folderPath, "a container has no maildir")
        XCTAssertEqual(SidebarRoute.group("G").groupName, "G")
        XCTAssertNil(SidebarRoute.nestGroup("G").groupName)
        XCTAssertEqual(SidebarRoute.nestGroup("G").nestGroupName, "G")
    }

    func testResolvedNestMatchesUUIDThenLegacyName() {
        let nest = SavedSearch(name: "Receipts", query: "tag:receipt")
        XCTAssertEqual(nest.route.resolvedNest(in: [nest])?.uuid, nest.uuid)
        XCTAssertEqual(SidebarRoute.saved("Receipts").resolvedNest(in: [nest])?.uuid, nest.uuid)
        XCTAssertNil(SidebarRoute.saved("Gone").resolvedNest(in: [nest]))
        XCTAssertNil(SidebarRoute.account("Receipts").resolvedNest(in: [nest]), "only .saved routes name nests")
    }
}
