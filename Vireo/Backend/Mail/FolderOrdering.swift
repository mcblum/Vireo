import Foundation

/// Drag-reorder for a NESTED folder list (0.0.74).
///
/// The persisted `folderOrder` stays a flat array of relativePaths — no
/// migration — and is simply reinterpreted as the depth-first row order. What
/// changes is the move: a folder may only be reordered among its own SIBLINGS,
/// and it takes its whole subtree with it.
///
/// Re-parenting is deliberately not a drag. Moving `Work/Clients` under
/// `Personal` is an IMAP RENAME — a real, server-side, subtree-wide operation —
/// and that does not belong behind a gesture with no confirmation. It lives on
/// the context menu instead ("Move Label Under…").
enum FolderOrdering {

    /// Reorder `movingPath` to `toSiblingIndex` within its own sibling group.
    ///
    /// Returns the new flat (depth-first) order of relativePaths, or nil when
    /// the move is refused or would change nothing — callers should skip
    /// persisting on nil.
    static func reorder(_ folders: [MailFolder],
                        movingPath: String,
                        toSiblingIndex: Int) -> [String]? {
        guard let moving = folders.first(where: { $0.relativePath == movingPath }) else { return nil }
        let parent = moving.parentPath

        // Siblings in their current depth-first order.
        var siblings = folders.filter { $0.parentPath == parent }.map(\.relativePath)
        guard let from = siblings.firstIndex(of: movingPath) else { return nil }

        // SwiftUI's insertion index counts the moved row while it is still in
        // place, so a downward move overshoots by one — the same correction
        // FolderStore.moveFolder has always applied.
        let target = min(max(from < toSiblingIndex ? toSiblingIndex - 1 : toSiblingIndex, 0),
                         siblings.count - 1)
        guard target != from else { return nil }
        siblings.remove(at: from)
        siblings.insert(movingPath, at: target)

        let rank = Dictionary(uniqueKeysWithValues: siblings.enumerated().map { ($1, $0) })
        let reordered = folders.sorted { a, b in
            // Only the affected sibling group is re-ranked; every other pair
            // keeps its existing relative order (sort is not stable in Swift,
            // so fall back to the ORIGINAL index rather than to a tie).
            if a.parentPath == parent, b.parentPath == parent,
               let ra = rank[a.relativePath], let rb = rank[b.relativePath] {
                return ra < rb
            }
            return (index(of: a, in: folders) ?? 0) < (index(of: b, in: folders) ?? 0)
        }
        // Flatten through the tree so a moved parent carries its subtree.
        return FolderTree.flatten(FolderTree.build(reordered)).compactMap { $0.folder?.relativePath }
    }

    private static func index(of folder: MailFolder, in folders: [MailFolder]) -> Int? {
        folders.firstIndex { $0.relativePath == folder.relativePath }
    }

    /// Whether a drop is allowed at all: same account, same parent, and never
    /// onto a folder's own descendant.
    static func canReorder(_ folders: [MailFolder], movingPath: String, ontoPath: String) -> Bool {
        guard movingPath != ontoPath,
              let moving = folders.first(where: { $0.relativePath == movingPath }),
              let onto = folders.first(where: { $0.relativePath == ontoPath }),
              moving.accountMaildir == onto.accountMaildir
        else { return false }
        return moving.parentPath == onto.parentPath
    }
}
