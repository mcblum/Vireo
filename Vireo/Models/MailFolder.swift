import Foundation

/// The well-known folders every account roughly has, in display order. Custom
/// folders/labels sort after these. Provider-specific names (Gmail's `[Gmail]/…`,
/// `Spam`, `Bin`) are normalized onto these.
enum CommonFolder: String, CaseIterable, Hashable {
    case inbox = "Inbox"
    case archive = "Archive"
    case drafts = "Drafts"
    case sent = "Sent"
    case junk = "Junk"
    case trash = "Trash"

    var icon: String {
        switch self {
        case .inbox:   return "tray"
        case .archive: return "archivebox"
        case .drafts:  return "doc"
        case .sent:    return "paperplane"
        case .junk:    return "xmark.bin"
        case .trash:   return "trash"
        }
    }

    var order: Int { CommonFolder.allCases.firstIndex(of: self)! }
}

/// One mail folder under an account's maildir. `relativePath` is the path under
/// the account root (e.g. "INBOX", "[Gmail]/All Mail", "Receipts"); `notmuchPath`
/// is what `folder:` matches.
struct MailFolder: Identifiable, Hashable {
    let accountMaildir: String
    let relativePath: String
    let display: String
    let icon: String
    let common: CommonFolder?     // nil = custom folder

    var id: String { route.rawString }   // the `.folder` route's wire form
    var notmuchPath: String { "\(accountMaildir)/\(relativePath)" }
    var isCommon: Bool { common != nil }

    /// Sort key: common folders in their canonical order, then custom A→Z.
    ///
    /// `display` (not `leaf`) on purpose: because '/' (0x2F) sorts below every
    /// alphanumeric, a '/'-joined path sorts each subtree CONTIGUOUSLY and
    /// depth-first for free — "Work" < "Work/Clients" < "Work/Clients/Acme" <
    /// "Works". Sorting by leaf would scatter siblings across the list and the
    /// tree builder would have to re-derive the order it already has.
    var sortKey: (Int, String) { (common?.order ?? 100, display.lowercased()) }

    // MARK: - Hierarchy (Gmail labels / IMAP sub-folders)

    /// The path components this folder nests under, provider containers elided.
    /// `"Work/Clients/Acme"` → `["Work", "Clients", "Acme"]`;
    /// `"[Gmail]/All Mail"` → `["All Mail"]`.
    var pathComponents: [String] { Self.components(of: relativePath) }

    /// The last component — what a sidebar row or a membership chip shows.
    /// `"Work/Clients"` → `"Clients"`. Never the whole path: that's `display`.
    ///
    /// Derived from `display`, NOT from the raw path: display is where a role
    /// folder's casing is tidied ("INBOX" → "Inbox") and the provider container
    /// is stripped. Reading the raw segment instead put a shouty "INBOX" in the
    /// sidebar tree and in every menu (regression from the 0.0.74 tree work).
    var leaf: String { display.split(separator: "/").last.map(String.init) ?? display }

    /// The enclosing label's `relativePath`, or nil at top level. Rebuilt from
    /// the ELIDED components, so `[Gmail]/All Mail` reads as top-level (nil)
    /// rather than as a child of a `[Gmail]` that has no maildir of its own.
    var parentPath: String? {
        let parts = pathComponents
        guard parts.count > 1 else { return nil }
        return parts.dropLast().joined(separator: "/")
    }

    /// 0 for a top-level folder; 1 for a subfolder, and so on.
    var depth: Int { max(pathComponents.count - 1, 0) }

    /// THE hierarchy rule, in one place so it can't drift from `classify`:
    /// split on '/', dropping the provider container segments. Gmail exposes
    /// its system mailboxes under a `[Gmail]` container that holds no mail of
    /// its own, so treating it as a real level would nest "All Mail" — a
    /// top-level, archive-role folder — under a synthetic parent and cost it
    /// both its position and its role.
    nonisolated static func components(of relativePath: String) -> [String] {
        relativePath
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
            .filter { !providerContainers.contains($0) }
    }

    /// Container segments that are structure, not folders (no `cur/` on disk —
    /// `FolderScanner` descends into them but never emits them as folders).
    private static let providerContainers: Set<String> = ["[Gmail]", "[Google Mail]"]

    /// This folder is part of the PROVIDER's namespace, not something the user
    /// made — so it is never offered as a label.
    ///
    /// Matched as a PREFIX rather than a whole segment, which is the point:
    /// Gmail accounts pick up malformed siblings like `[Gmail]Trash` (a real
    /// maildir with no slash, left by an mbsync hiccup) that would otherwise
    /// classify as a custom folder and show up in the Label menu.
    ///
    /// Deliberately NOT "starts with a bracket": `[Notion]` is a real,
    /// user-created label on the maintainer's account. Only the known provider
    /// namespaces are excluded.
    var isProviderNamespace: Bool {
        Self.providerContainers.contains { relativePath.hasPrefix($0) }
    }

    /// This folder is NAMED for a role even though it doesn't hold one —
    /// a nested `INBOX/Trash`, `INBOX/Sent`, `INBOX/Drafts`.
    ///
    /// Servers that expose an INBOX. namespace put their real Trash/Sent/Drafts
    /// there, and seven accounts in the field have them (one `INBOX/Trash`
    /// holds 5,909 messages). `common` is deliberately nil for these — see
    /// `classify`, where letting them claim a role would corrupt
    /// `trashFolderPaths()` — but they are plainly not labels either. Nobody
    /// creates a label called "Trash", and offering one would be a disguised
    /// delete.
    ///
    /// Keyed on the LEAF, not the parent, so a genuine user label under an
    /// INBOX namespace (`INBOX/Receipts`) still works.
    var hasRoleName: Bool { Self.canonicalize(leaf) != nil }

    /// Can this folder be used as a LABEL? THE definition, so the menus, the
    /// chips, the index and the oracle can't drift apart.
    ///
    /// Excluded: role folders (where mail LIVES), the provider's own namespace,
    /// and role-NAMED folders that never claimed a role.
    var isUserFolder: Bool { common == nil && !isProviderNamespace && !hasRoleName }

    /// Classify a raw relative maildir path into a display name + common kind.
    static func classify(accountMaildir: String, relativePath: String) -> MailFolder {
        // Leaf name without the Gmail "[Gmail]/" container prefix.
        let leaf = relativePath
            .replacingOccurrences(of: "[Gmail]/", with: "")
            .replacingOccurrences(of: "[Google Mail]/", with: "")
        // ONLY A TOP-LEVEL FOLDER MAY HOLD A ROLE (0.0.74, subfolders).
        //
        // This was implicit before nesting existed — canonicalize ran on the
        // whole '/'-joined string, which never matched a role name — and it is
        // spelled out here because the obvious hierarchy refactor (classify by
        // LEAF) silently breaks triage. A real account in the field has
        // `INBOX/Trash` and `INBOX/Sent` on disk (a server exposing its INBOX.
        // namespace); classified by leaf they become trash/sent-ROLE folders,
        // join FolderStore.trashFolderPaths()/sentFolderPaths(), and quietly
        // change TriageEngine.excludingTrashLocated, QueryBuilder.isTrashContext
        // and the workflow trash/spam exclusion. A subfolder is always custom.
        let parts = components(of: relativePath)
        let common = parts.count == 1 ? canonicalize(parts[0]) : nil
        // Show the real folder name (so "Sent" vs "Sent Messages" stay distinct and
        // Gmail's "All Mail" reads correctly) — but tidy the casing when the name IS
        // exactly the canonical one (e.g. "INBOX" → "Inbox"). Common roles still get
        // their icon + top sorting.
        let display: String = {
            if let c = common, leaf.caseInsensitiveCompare(c.rawValue) == .orderedSame { return c.rawValue }
            return leaf
        }()
        return MailFolder(
            accountMaildir: accountMaildir,
            relativePath: relativePath,
            display: display,
            icon: common?.icon ?? "folder",
            common: common)
    }

    /// Map provider folder names onto a CommonFolder, or nil if it's custom.
    static func canonicalize(_ leaf: String) -> CommonFolder? {
        switch leaf.lowercased() {
        case "inbox":                       return .inbox
        case "archive", "archives", "all mail": return .archive
        case "drafts", "draft":             return .drafts
        case "sent", "sent mail", "sent items", "sent messages": return .sent
        case "junk", "spam", "junk email", "junk e-mail", "bulk mail": return .junk
        case "trash", "bin", "deleted", "deleted items", "deleted messages": return .trash
        default:                            return nil
        }
    }
}
