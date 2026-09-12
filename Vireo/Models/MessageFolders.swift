import Foundation

/// Which labels a message carries — derived, never stored (0.0.74).
///
/// notmuch already models Gmail's label semantics exactly: a message wearing
/// two labels is ONE message with one maildir file per label, folded together
/// by Message-ID. So "what labels does this have" is a question its `filenames`
/// already answer, with no new index, no schema change, and no tag to keep in
/// sync with reality.
///
/// Pure and `nonisolated` so the reader chips, the `MessageActions` oracle,
/// `TriageEngine`'s last-copy gate and the MCP tools all share ONE derivation
/// instead of each rolling its own.
enum MessageFolders {

    /// The message's real mailbox locations (account, folder), Vault hardlinks
    /// excluded and duplicates collapsed.
    ///
    /// A file's location is resolved by `MaildirMessage.folderLocation`, which
    /// already returns nil for a vault copy — a backup is not a mailbox.
    static func locations(files: [String]) -> [(accountMaildir: String, folder: String)] {
        var seen: Set<String> = []
        var out: [(accountMaildir: String, folder: String)] = []
        for path in files {
            guard let location = MaildirMessage.folderLocation(path) else { continue }
            let key = "\(location.accountMaildir)/\(location.folder)"
            guard seen.insert(key).inserted else { continue }
            out.append(location)
        }
        return out
    }

    /// How many real mailbox copies the message has.
    ///
    /// THE input to the last-copy gate: removing a label expunges one copy, and
    /// when that is the only one, the mail is destroyed outright — no Trash, no
    /// recoverable undo. Gmail masks this because All Mail keeps a copy;
    /// Fastmail and Dovecot do not, which is why the gate is expressed as
    /// STATE (how many copies exist) and never as a provider test.
    static func locationCount(files: [String]) -> Int { locations(files: files).count }

    /// The custom labels a message carries, in the account's own folder order.
    ///
    /// Role folders are excluded — Inbox, Archive/All Mail, Sent, Drafts, Trash
    /// and Junk are where mail LIVES, not labels someone applied. Showing
    /// "Inbox" as a label on every inbox message would be noise, and offering
    /// to remove it would be a disguised delete.
    /// Order follows the CALLER's folder list — the sidebar's, so the chips
    /// read in the same order as the tree. Filtering `folders` (rather than
    /// mapping over the files) is what makes that true: `notmuch`'s file order
    /// is arbitrary, so mapping the other way would shuffle the chips between
    /// reads for no visible reason.
    static func labels(files: [String], folders: [MailFolder]) -> [MailFolder] {
        let carried = Set(locations(files: files).map { "\($0.accountMaildir)/\($0.folder)" })
        return folders.filter {
            $0.isUserFolder && carried.contains("\($0.accountMaildir)/\($0.relativePath)")
        }
    }

    /// Apply an optimistic overlay to a derived label set: what the user just
    /// asked for, before the server and the next sync have caught up.
    static func applying(_ labels: [MailFolder],
                         adds: Set<String>, removes: Set<String>,
                         folders: [MailFolder]) -> [MailFolder] {
        var paths = Set(labels.map(\.relativePath))
        paths.formUnion(adds)
        paths.subtract(removes)
        return folders.filter { $0.isUserFolder && paths.contains($0.relativePath) }
    }
}
