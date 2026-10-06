import Foundation

/// Read-outs the parse sites used to do by prefix-slicing the selection
/// string. Pure — no AppState, so tests pin them directly.
extension SidebarRoute {
    /// The account maildir a `folder:`/`vfolder:` route lives under (the
    /// path's first segment); nil for every other route.
    var folderMaildir: String? {
        switch self {
        case .folder(let path), .vfolder(let path):
            return String(path.prefix { $0 != "/" })
        default:
            return nil
        }
    }

    /// A REAL folder's notmuch path (`.folder` only — a synthetic container
    /// has no maildir of its own to match).
    var folderPath: String? {
        if case .folder(let path) = self { return path }
        return nil
    }

    /// Whether this is a real folder row (`MailFolder.id` — the folder
    /// reorder drags carry it).
    var isFolder: Bool { folderPath != nil }

    /// An account group's name (`group:<name>`, `MailGroup.id`).
    var groupName: String? {
        if case .group(let name) = self { return name }
        return nil
    }

    /// A Nest group's name (`nestgroup:<name>`, `NestGroup.id`).
    var nestGroupName: String? {
        if case .nestGroup(let name) = self { return name }
        return nil
    }

    /// The nest a `.saved` route names: by uuid id first, then — for a route
    /// stored or delivered (notification banner) by a pre-uuid build, which
    /// carries `saved:<Name>` — by name. nil for a nest that no longer exists
    /// and for every non-`.saved` route.
    func resolvedNest(in savedSearches: [SavedSearch]) -> SavedSearch? {
        guard case .saved(let key) = self else { return nil }
        return savedSearches.first(where: { $0.route == self })
            ?? savedSearches.first(where: { $0.name == key })
    }
}

// MARK: - The models' routes (their sidebar row ids are the wire form)

extension MailFolder {
    var route: SidebarRoute { .folder(path: notmuchPath) }
}

extension FolderTreeNode {
    /// A real folder keeps its `folder:` route; a synthetic container gets
    /// `vfolder:` — there is no MailFolder to address.
    var route: SidebarRoute { folder?.route ?? .vfolder(path: notmuchPath) }
}

extension SavedSearch {
    var route: SidebarRoute { .saved(uuid.uuidString) }
}

extension MailGroup {
    var route: SidebarRoute { .group(name) }
}

extension NestGroup {
    var route: SidebarRoute { .nestGroup(name) }
}
