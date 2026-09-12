import XCTest
@testable import Vireo

/// 0.0.74 — an IMAP RENAME moves a label's whole subtree at once, so every
/// store keyed by folder path has to follow it. The prefix rule is the whole
/// game: descendants move, same-prefix SIBLINGS must not.
final class FolderRekeyTests: XCTestCase {

    // MARK: - The pure path rule

    func test_exactPathIsRewritten() {
        XCTAssertEqual(MailIntent.rekeyedPath("Work", from: "Work", to: "Projects"), "Projects")
    }

    func test_descendantsAreRewritten() {
        XCTAssertEqual(MailIntent.rekeyedPath("Work/Clients", from: "Work", to: "Projects"),
                       "Projects/Clients")
        XCTAssertEqual(MailIntent.rekeyedPath("Work/Clients/Acme", from: "Work", to: "Projects"),
                       "Projects/Clients/Acme")
    }

    /// The separator is load-bearing. A bare hasPrefix("Work") would drag
    /// "Workshop" along with the rename.
    func test_samePrefixSiblingIsUntouched() {
        XCTAssertNil(MailIntent.rekeyedPath("Workshop", from: "Work", to: "Projects"))
        XCTAssertNil(MailIntent.rekeyedPath("Works", from: "Work", to: "Projects"))
    }

    func test_unrelatedPathIsUntouched() {
        XCTAssertNil(MailIntent.rekeyedPath("Personal", from: "Work", to: "Projects"))
    }

    func test_rekeyedListRewritesOnlyMatches() {
        let rekeyed = FolderStore.rekeyed(["Work", "Work/Clients", "Workshop", "Personal"],
                                          from: "Work", to: "Projects")
        XCTAssertEqual(rekeyed, ["Projects", "Projects/Clients", "Workshop", "Personal"])
    }

    func test_reparentingUnderAnotherLabel() {
        XCTAssertEqual(MailIntent.rekeyedPath("Clients/Acme", from: "Clients", to: "Work/Clients"),
                       "Work/Clients/Acme")
    }

    // MARK: - Parked intents (the folder-resurrection hazard)

    /// A parked `.moveTo("Work/Clients")` that retries after the rename gets
    /// `NO [TRYCREATE]`, and the executor's create-and-retry idiom then
    /// RE-CREATES the folder the user just renamed away.
    func test_parkedMoveIntentFollowsTheRename() {
        let intent = MailIntent(accountMaildir: "acct", messageID: "m1",
                                sourceFolder: "INBOX", kind: .moveTo(folder: "Work/Clients"))
        let rekeyed = intent.rekeyed(from: "Work", to: "Projects")
        XCTAssertEqual(rekeyed?.kind, .moveTo(folder: "Projects/Clients"))
        XCTAssertEqual(rekeyed?.sourceFolder, "INBOX", "an unrelated source folder stays put")
    }

    func test_sourceFolderFollowsTheRename() {
        let intent = MailIntent(accountMaildir: "acct", messageID: "m1",
                                sourceFolder: "Work/Clients", kind: .trash)
        XCTAssertEqual(intent.rekeyed(from: "Work", to: "Projects")?.sourceFolder, "Projects/Clients")
    }

    func test_moveBackRewritesBothEnds() {
        let intent = MailIntent(accountMaildir: "acct", messageID: "m1", sourceFolder: "Work/A",
                                kind: .moveBack(from: "Work/A", to: "Work/B"))
        let rekeyed = intent.rekeyed(from: "Work", to: "Projects")
        XCTAssertEqual(rekeyed?.kind, .moveBack(from: "Projects/A", to: "Projects/B"))
    }

    func test_unrelatedIntentIsLeftAloneEntirely() {
        let intent = MailIntent(accountMaildir: "acct", messageID: "m1",
                                sourceFolder: "INBOX", kind: .moveTo(folder: "Personal"))
        XCTAssertNil(intent.rekeyed(from: "Work", to: "Projects"))
    }

    func test_identityRenameIsANoOp() {
        let intent = MailIntent(accountMaildir: "acct", messageID: "m1",
                                sourceFolder: "Work", kind: .moveTo(folder: "Work"))
        XCTAssertEqual(intent.rekeyed(from: "Work", to: "Work")?.kind, .moveTo(folder: "Work"))
    }

    // MARK: - Path validation (nested creates)

    func test_validatedFolderPath_acceptsNesting() {
        XCTAssertEqual(FolderStore.validatedFolderPath("Work/Clients"), "Work/Clients")
        XCTAssertEqual(FolderStore.validatedFolderPath(" Work / Clients "), "Work/Clients")
    }

    func test_validatedFolderPath_rejectsEmptyComponents() {
        XCTAssertNil(FolderStore.validatedFolderPath(""))
        XCTAssertNil(FolderStore.validatedFolderPath("/Work"))
        XCTAssertNil(FolderStore.validatedFolderPath("Work/"))
        XCTAssertNil(FolderStore.validatedFolderPath("Work//Clients"))
        XCTAssertNil(FolderStore.validatedFolderPath("   "))
    }

    func test_validatedFolderPath_rejectsTraversalAndMaildirInternals() {
        XCTAssertNil(FolderStore.validatedFolderPath("../escape"))
        XCTAssertNil(FolderStore.validatedFolderPath("Work/.."))
        XCTAssertNil(FolderStore.validatedFolderPath("Work/cur"))
        XCTAssertNil(FolderStore.validatedFolderPath("tmp"))
    }
}
