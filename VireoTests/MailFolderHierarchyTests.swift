import XCTest
@testable import Vireo

/// 0.0.74 — the hierarchy `MailFolder` derives from a nested relative path
/// (Gmail subfolders), and the ONE invariant that keeps nesting from quietly
/// changing triage: a role belongs to a top-level folder only.
final class MailFolderHierarchyTests: XCTestCase {

    private func folder(_ relativePath: String) -> MailFolder {
        MailFolder.classify(accountMaildir: "acct", relativePath: relativePath)
    }

    // MARK: - Components / leaf / parent / depth

    func test_topLevelFolder_hasNoParentAndDepthZero() {
        let f = folder("Receipts")
        XCTAssertEqual(f.pathComponents, ["Receipts"])
        XCTAssertEqual(f.leaf, "Receipts")
        XCTAssertNil(f.parentPath)
        XCTAssertEqual(f.depth, 0)
    }

    func test_subLabel_reportsLeafParentAndDepth() {
        let f = folder("Work/Clients/Acme")
        XCTAssertEqual(f.pathComponents, ["Work", "Clients", "Acme"])
        XCTAssertEqual(f.leaf, "Acme")
        XCTAssertEqual(f.parentPath, "Work/Clients")
        XCTAssertEqual(f.depth, 2)
    }

    /// `display` stays the FULL path. Two resolvers fall back to it
    /// (WorkflowEngine.workflowResolveFolder and the MCP triage move), and one
    /// of them AUTO-CREATES on a miss — so if `display` were the leaf,
    /// "Work/Clients" and "Personal/Clients" would collide and a workflow could
    /// silently file mail into a brand-new top-level "Clients".
    func test_displayStaysFullPath_soResolversCannotCollide() {
        XCTAssertEqual(folder("Work/Clients").display, "Work/Clients")
        XCTAssertEqual(folder("Personal/Clients").display, "Personal/Clients")
        XCTAssertNotEqual(folder("Work/Clients").display, folder("Personal/Clients").display)
    }

    // MARK: - The Gmail container is transparent

    func test_gmailContainerIsElided_soAllMailStaysTopLevelArchive() {
        let f = folder("[Gmail]/All Mail")
        XCTAssertEqual(f.pathComponents, ["All Mail"])
        XCTAssertEqual(f.depth, 0, "nesting All Mail under a synthetic [Gmail] would cost it its position")
        XCTAssertNil(f.parentPath)
        XCTAssertEqual(f.common, .archive, "…and its role")
        XCTAssertEqual(f.display, "All Mail")
    }

    func test_googleMailContainerIsElidedToo() {
        let f = folder("[Google Mail]/Trash")
        XCTAssertEqual(f.depth, 0)
        XCTAssertEqual(f.common, .trash)
    }

    /// A malformed directory that merely STARTS with the container name is not
    /// the container (this one really exists in the field).
    func test_containerMatchIsWholeSegment_notPrefix() {
        let f = folder("[Gmail]Trash")
        XCTAssertEqual(f.pathComponents, ["[Gmail]Trash"])
        XCTAssertNil(f.common)
    }

    // MARK: - What counts as a LABEL

    /// `[Gmail]Trash` is a real, empty maildir left on a Gmail account by an
    /// mbsync hiccup. It has no role (the name doesn't canonicalize), so it
    /// classified as a custom folder and turned up in the Label menu
    /// (field find 2026-09-11).
    func test_providerNamespaceIsNeverALabel() {
        XCTAssertTrue(folder("[Gmail]Trash").isProviderNamespace)
        XCTAssertFalse(folder("[Gmail]Trash").isUserFolder)
        XCTAssertTrue(folder("[Gmail]/All Mail").isProviderNamespace)
        XCTAssertTrue(folder("[Google Mail]/Trash").isProviderNamespace)
    }

    /// …but the test is the PROVIDER's namespace, not "starts with a bracket":
    /// `[Notion]` is a genuine user-created label on a real account.
    func test_aBracketedUserLabelIsStillALabel() {
        XCTAssertFalse(folder("[Notion]").isProviderNamespace)
        XCTAssertTrue(folder("[Notion]").isUserFolder)
    }

    /// Servers with an INBOX. namespace put their real Trash/Sent/Drafts under
    /// INBOX. Seven accounts in the field have them (one INBOX/Trash holds
    /// 5,909 messages), and they were turning up in the Label menu — with a
    /// synthetic "INBOX" parent above them, since the real INBOX is filtered
    /// out as a role folder (field find 2026-09-11).
    func test_roleNamedSubfoldersAreNotLabels() {
        for path in ["INBOX/Trash", "INBOX/Sent", "INBOX/Drafts", "INBOX/Sent Messages"] {
            let f = folder(path)
            XCTAssertNil(f.common, "…but it still must NOT claim the role — that would "
                                   + "join it to trashFolderPaths() and change triage")
            XCTAssertTrue(f.hasRoleName)
            XCTAssertFalse(f.isUserFolder, "\(path) is server namespace, not a label")
        }
    }

    /// Keyed on the LEAF, so a genuine user label under an INBOX namespace
    /// still works — the exclusion is about role NAMES, not about being nested.
    func test_aRealLabelUnderInboxIsStillALabel() {
        XCTAssertTrue(folder("INBOX/Receipts").isUserFolder)
        XCTAssertTrue(folder("Work/Clients").isUserFolder)
    }

    func test_roleFoldersAreNeverLabels() {
        for path in ["INBOX", "Archive", "Sent", "Drafts", "Trash", "Junk"] {
            XCTAssertFalse(folder(path).isUserFolder, "\(path) is where mail lives, not a label")
        }
        XCTAssertTrue(folder("Receipts").isUserFolder)
        XCTAssertTrue(folder("Work/Clients").isUserFolder)
    }

    // MARK: - Roles are top-level only (the regression this guards)

    /// A real account in the field has `INBOX/Trash` and `INBOX/Sent` on disk
    /// (a server exposing its INBOX. namespace). Classified by LEAF they would
    /// become trash/sent-role folders, join FolderStore.trashFolderPaths() /
    /// sentFolderPaths(), and silently change TriageEngine.excludingTrashLocated,
    /// QueryBuilder.isTrashContext and the workflow trash/spam exclusion.
    func test_nestedRoleNameStaysCustom() {
        XCTAssertNil(folder("INBOX/Trash").common)
        XCTAssertNil(folder("INBOX/Sent").common)
        XCTAssertNil(folder("Work/Archive").common)
        XCTAssertNil(folder("Clients/Drafts").common)
    }

    func test_topLevelRolesStillClassify() {
        XCTAssertEqual(folder("INBOX").common, .inbox)
        XCTAssertEqual(folder("Trash").common, .trash)
        XCTAssertEqual(folder("Sent Messages").common, .sent)
        XCTAssertEqual(folder("[Gmail]/Spam").common, .junk)
    }

    // MARK: - Sort order

    /// '/' (0x2F) sorts below every alphanumeric, so a '/'-joined display path
    /// already sorts each subtree contiguously and depth-first — which is why
    /// sortKey must keep using `display`, not `leaf`.
    func test_sortKeyKeepsSubtreesContiguous() {
        let paths = ["Works", "Work/Clients/Acme", "Work", "Work/Clients", "Workshop"]
        let sorted = paths.map(folder).sorted { $0.sortKey < $1.sortKey }.map(\.relativePath)
        XCTAssertEqual(sorted, ["Work", "Work/Clients", "Work/Clients/Acme", "Works", "Workshop"])
    }
}
