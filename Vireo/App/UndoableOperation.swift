import Foundation

/// One reversible mailbox operation, captured so it can be undone (⌘Z + the list
/// toast). Every triage verb that relocates mail (trash / archive / move / mark spam /
/// mark not-spam) records one of these via the mail-event subscriber in
/// `AppState.subscribeToMailEvents()` — the undo log is just another listener on the
/// event stream, never a call wedged into the operation (see DESIGN.md "Mail operations
/// are events").
///
/// The inverse is always "move the mail back from where it went to where it came from,
/// and restore its tags". `moves` are the server move-backs (grouped by account + source
/// folder); the local tag restore is derived from `kind` in `AppState.applyInverse`.
struct UndoableOperation: Identifiable, Equatable {
    let id: UUID
    let kind: Kind
    /// Bare Message-IDs (no angle brackets) for the local notmuch re-tag selector.
    var messageIDs: [String]
    /// Server move-backs to replay (empty for `.archive`, which was tag-only).
    var moves: [MoveBack]
    /// The subset still unread when the op ran — restore returns exactly these
    /// to unread (a message the user had read comes back read).
    var unreadMessageIDs: [String]
    /// Display name of where a move sent the mail, for the toast ("Moved to Receipts").
    let destinationName: String?
    /// Workflow-firing group: same-kind ops sharing a `groupID` merge into one
    /// stack entry, and `undo()` pulls the whole group in one gesture.
    /// `groupLabel` names it in the Edit menu ("Undo Workflow “School mail”").
    var groupID: UUID?
    var groupLabel: String?
    /// Sender addresses whose rule this decision WROTE (mark spam / not-spam,
    /// 0.0.39 sender rules) — the inverse retracts them, so a mis-click + ⌘Z
    /// can't leave a permanent auto-filing rule behind.
    var ruledSenders: [String]
    /// Label add/remove to reverse (0.0.74). `MoveBack` doesn't fit — a label
    /// has no from/to, only a folder that gained or lost a copy — so the
    /// inverse carries its own payload and `applyInverse` enqueues the
    /// opposite intent. Before the drain that cancels the pair outright and
    /// the network never hears about either.
    var folderChanges: [FolderChange]

    init(id: UUID, kind: Kind, messageIDs: [String], moves: [MoveBack],
         unreadMessageIDs: [String], destinationName: String?,
         groupID: UUID? = nil, groupLabel: String? = nil,
         ruledSenders: [String] = [], folderChanges: [FolderChange] = []) {
        self.id = id
        self.kind = kind
        self.messageIDs = messageIDs
        self.moves = moves
        self.unreadMessageIDs = unreadMessageIDs
        self.destinationName = destinationName
        self.groupID = groupID
        self.groupLabel = groupLabel
        self.ruledSenders = ruledSenders
        self.folderChanges = folderChanges
    }

    enum Kind: Equatable { case trash, archive, move, markSpam, markNotSpam, addToFolder, removeFromFolder }

    /// One label applied to (or removed from) a set of messages in one account.
    struct FolderChange: Equatable { let accountMaildir, folder: String; let messageIDs: [String] }

    /// Fold another same-kind op from the same group into this entry.
    mutating func merge(_ other: UndoableOperation) {
        messageIDs += other.messageIDs.filter { !messageIDs.contains($0) }
        moves += other.moves
        unreadMessageIDs += other.unreadMessageIDs.filter { !unreadMessageIDs.contains($0) }
        ruledSenders += other.ruledSenders.filter { !ruledSenders.contains($0) }
        folderChanges += other.folderChanges
    }

    /// A batch of messages to move on the server from one folder to another, within one
    /// account. `from` is where the original op put them (Trash / Spam / INBOX / the
    /// moved-to folder) — the server authoritatively holds them there, so resolving the
    /// live UID by Message-ID in `from` is reliable regardless of local maildir lag.
    struct MoveBack: Equatable { let accountMaildir, from, to: String; let messageIDs: [String] }

    /// Short verb for the Edit ▸ Undo menu item ("Undo Delete").
    var menuName: String {
        if let groupLabel { return groupLabel }
        switch kind {
        case .trash:       return "Delete"
        case .archive:     return "Archive"
        case .move:        return "Move"
        case .markSpam:    return "Mark as Spam"
        case .markNotSpam: return "Mark as Not Spam"
        case .addToFolder:    return "Add to Folder"
        case .removeFromFolder: return "Remove from Folder"
        }
    }

    /// Past-tense line for the list toast ("Conversation deleted · Undo").
    var toastTitle: String {
        switch kind {
        case .trash:       return "Conversation deleted"
        case .archive:     return "Conversation archived"
        case .move:        return destinationName.map { "Moved to \($0)" } ?? "Conversation moved"
        case .markSpam:    return "Marked as spam"
        case .markNotSpam: return "Marked as not spam"
        case .addToFolder:    return destinationName.map { "Added to \($0)" } ?? "Added to folder"
        case .removeFromFolder:
            let base = destinationName.map { "Removed from \($0)" } ?? "Removed from folder"
            // A non-empty `moves` means the label held the message's only copy,
            // so the removal was carried out as a MOVE. Say where it went —
            // otherwise someone goes looking for it in the label and finds
            // nothing (ops never end in silence).
            guard let landed = moves.first?.from else { return base }
            let leaf = landed.split(separator: "/").last.map(String.init) ?? landed
            return "\(base) · moved to \(leaf)"
        }
    }
}

extension UndoableOperation {
    /// One message's source location, resolved from its pre-move maildir path.
    struct Location: Equatable { let accountMaildir, sourceFolder, messageID: String }

    /// Build the server move-back groups: each captured message moves FROM the op's
    /// destination (per account) back TO its original source folder. Messages are grouped
    /// by (account, source folder) so each group is a single `UID MOVE` batch. Locations
    /// whose destination equals their source (or has no resolvable destination) are
    /// dropped — there's nothing to move back.
    ///
    /// Pure (no I/O): the caller resolves `locations` from maildir paths and supplies the
    /// per-account `destination` (e.g. the account's Trash/Spam folder), so this is unit
    /// testable in isolation.
    static func moveBacks(locations: [Location],
                          destination: (_ accountMaildir: String) -> String?) -> [MoveBack] {
        var idsByKey: [String: [String]] = [:]
        var meta: [String: (account: String, from: String, to: String)] = [:]
        var order: [String] = []
        for loc in locations {
            guard let from = destination(loc.accountMaildir), !from.isEmpty,
                  from.caseInsensitiveCompare(loc.sourceFolder) != .orderedSame else { continue }
            let key = loc.accountMaildir + "\u{1}" + loc.sourceFolder
            if idsByKey[key] == nil {
                meta[key] = (loc.accountMaildir, from, loc.sourceFolder)
                order.append(key)
            }
            idsByKey[key, default: []].append(loc.messageID)
        }
        return order.compactMap { key in
            guard let m = meta[key], let ids = idsByKey[key] else { return nil }
            return MoveBack(accountMaildir: m.account, from: m.from, to: m.to, messageIDs: ids)
        }
    }
}
