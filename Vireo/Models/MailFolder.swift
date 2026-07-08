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

    var id: String { "folder:\(accountMaildir)/\(relativePath)" }
    var notmuchPath: String { "\(accountMaildir)/\(relativePath)" }
    var isCommon: Bool { common != nil }

    /// Sort key: common folders in their canonical order, then custom A→Z.
    var sortKey: (Int, String) { (common?.order ?? 100, display.lowercased()) }

    /// Classify a raw relative maildir path into a display name + common kind.
    static func classify(accountMaildir: String, relativePath: String) -> MailFolder {
        // Leaf name without the Gmail "[Gmail]/" container prefix.
        let leaf = relativePath
            .replacingOccurrences(of: "[Gmail]/", with: "")
            .replacingOccurrences(of: "[Google Mail]/", with: "")
        let common = canonicalize(leaf)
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
    private static func canonicalize(_ leaf: String) -> CommonFolder? {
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
