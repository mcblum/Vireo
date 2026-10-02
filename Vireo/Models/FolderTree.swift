import Foundation

/// One node in an account's folder/label tree.
///
/// A node is either a REAL folder (a maildir with its own `cur/`) or a
/// SYNTHETIC container: an ancestor that exists only to hold children. IMAP
/// servers are allowed to expose a `\Noselect` parent — a `Work` that holds
/// `Work/Clients` but no mail of its own — and `FolderScanner` never emits one
/// (it only reports directories that have a `cur/`). Without synthetic nodes a
/// subfolder would have nothing to nest under.
struct FolderTreeNode: Identifiable, Hashable {
    let accountMaildir: String
    /// Path under the account root. Present for synthetic nodes too — it is the
    /// prefix their children live under.
    let relativePath: String
    /// nil = synthetic (no maildir, so nothing to rename/empty/delete).
    let folder: MailFolder?
    /// The leaf name — what the sidebar row shows.
    let title: String
    /// 0 at top level.
    let depth: Int
    var children: [FolderTreeNode]

    /// Real folders keep their existing `folder:` id so every selection,
    /// reorder and drag path keeps working untouched. Synthetic nodes get their
    /// own scheme — there is no MailFolder to address.
    var id: String { folder?.id ?? "vfolder:\(accountMaildir)/\(relativePath)" }
    var isSynthetic: Bool { folder == nil }
    var notmuchPath: String { "\(accountMaildir)/\(relativePath)" }
    var icon: String { folder?.icon ?? "folder" }

    /// Whether `id` is one of this node's DESCENDANTS (not the node itself) —
    /// a collapsed parent holding the sidebar selection stands in for it
    /// (`SidebarRowState.scope`).
    func descendantsContain(id: String) -> Bool {
        children.contains { $0.id == id || $0.descendantsContain(id: id) }
    }
}

/// Builds the sidebar's folder tree from the flat, already-ordered folder list.
/// Pure: no I/O, no AppState, no view types — so the shape is unit-testable and
/// can't quietly acquire a dependency on the render pass.
enum FolderTree {

    /// Tree over `MailFolder.pathComponents`, interning missing ancestors as
    /// synthetic nodes.
    ///
    /// Sibling order follows INPUT order (the store has already applied the
    /// user's persisted drag order); a synthetic parent takes the position of
    /// its first child. Building over COMPONENTS rather than over the flat
    /// order is what makes this self-repairing: a child whose persisted rank
    /// puts it far from its parent still lands under that parent, so a stale or
    /// corrupt order can only misorder siblings — it can never orphan a folder.
    ///
    /// Two folders that share a display path stay two nodes (Gmail's
    /// `[Gmail]/Spam` beside a custom top-level `Spam` — the collision
    /// `FolderStore.preferredSpamFolder` already reasons about), because nodes
    /// are keyed by `relativePath`, never by display name.
    static func build(_ folders: [MailFolder]) -> [FolderTreeNode] {
        guard let accountMaildir = folders.first?.accountMaildir else { return [] }

        // Mutable scaffold keyed by joined component path, plus a sibling order
        // list per parent so first-seen wins and the input order survives.
        final class Scaffold {
            var folder: MailFolder?
            var childKeys: [String] = []
            init(folder: MailFolder?) { self.folder = folder }
        }
        var nodes: [String: Scaffold] = [:]
        var roots: [String] = []

        for folder in folders {
            // A provider-container folder ("[Gmail]/Spam") is ALWAYS a single
            // top-level node keyed by its real path, never a component walk.
            // Eliding the container makes its component path "Spam", which
            // would collide with a custom top-level "Spam" — two different
            // mailboxes (the collision preferredSpamFolder already reasons
            // about) silently becoming one row, dropping one of them. Gmail's
            // "[Gmail]/*" are system mailboxes with no children, so there is
            // nothing to walk anyway.
            if folder.relativePath.contains("/"), folder.pathComponents.count == 1 {
                let key = folder.relativePath
                if let existing = nodes[key] {
                    if existing.folder == nil { existing.folder = folder }
                } else {
                    nodes[key] = Scaffold(folder: folder)
                    roots.append(key)
                }
                continue
            }
            let parts = folder.pathComponents
            guard !parts.isEmpty else { continue }
            var prefix: [String] = []
            for (index, part) in parts.enumerated() {
                prefix.append(part)
                let key = prefix.joined(separator: "/")
                let isLeaf = index == parts.count - 1
                if let existing = nodes[key] {
                    // An ancestor we interned earlier turns out to be real.
                    if isLeaf, existing.folder == nil { existing.folder = folder }
                } else {
                    nodes[key] = Scaffold(folder: isLeaf ? folder : nil)
                    if index == 0 {
                        roots.append(key)
                    } else {
                        let parentKey = prefix.dropLast().joined(separator: "/")
                        nodes[parentKey]?.childKeys.append(key)
                    }
                }
            }
        }

        func materialize(_ key: String, depth: Int) -> FolderTreeNode {
            let scaffold = nodes[key]
            return FolderTreeNode(
                accountMaildir: accountMaildir,
                // A real folder's own relativePath is authoritative: the
                // component path has provider containers elided, so
                // "[Gmail]/All Mail" must NOT be addressed as "All Mail".
                relativePath: scaffold?.folder?.relativePath ?? key,
                folder: scaffold?.folder,
                // A real folder's own `leaf` (tidied casing, container stripped);
                // a synthetic container has only its path segment to show.
                title: scaffold?.folder?.leaf
                    ?? key.split(separator: "/").last.map(String.init) ?? key,
                depth: depth,
                children: (scaffold?.childKeys ?? []).map { materialize($0, depth: depth + 1) })
        }
        return roots.map { materialize($0, depth: 0) }
    }

    /// Depth-first flatten — the row order the sidebar renders, and the order
    /// the persisted flat `folderOrder` is interpreted as.
    static func flatten(_ nodes: [FolderTreeNode]) -> [FolderTreeNode] {
        nodes.flatMap { [$0] + flatten($0.children) }
    }

    /// Rows to render, given which parents are expanded. A collapsed node keeps
    /// its own row and drops its whole subtree.
    static func visibleRows(_ nodes: [FolderTreeNode],
                            expanded: Set<String>) -> [FolderTreeNode] {
        nodes.flatMap { node -> [FolderTreeNode] in
            guard !node.children.isEmpty, expanded.contains(node.id) else { return [node] }
            return [node] + visibleRows(node.children, expanded: expanded)
        }
    }
}

/// Which folders are hidden, derived rather than persisted.
///
/// `FolderStore.hiddenFolders` must keep exactly ONE entry per folder, mirroring
/// the server's LSUB, because `reconcileSubscriptions` rewrites hidden state per
/// folder after every sync. If hiding a parent wrote entries for its children,
/// the very next reconcile would un-hide them again (the children are still
/// subscribed server-side) — the two sides would fight forever. So subtree
/// hiding is computed at render time instead: a node is hidden when it, or any
/// ancestor, carries a persisted entry.
enum FolderVisibility {

    /// Every node path that should render hidden, given the persisted set.
    static func hidden(tree: [FolderTreeNode], hiddenPaths: Set<String>) -> Set<String> {
        var out: Set<String> = []
        func walk(_ nodes: [FolderTreeNode], ancestorHidden: Bool) {
            for node in nodes {
                let isHidden = ancestorHidden
                    || node.folder.map { hiddenPaths.contains($0.relativePath) } ?? false
                if isHidden { out.insert(node.relativePath) }
                walk(node.children, ancestorHidden: isHidden)
            }
        }
        walk(tree, ancestorHidden: false)
        return out
    }
}
