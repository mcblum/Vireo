import Foundation

/// What the sidebar has selected — the typed form of the old stringly
/// `sidebarSelection` protocol (#27). Every view, query and action reads the
/// selection through this enum; nothing outside this file parses a selection
/// string.
///
/// The STRING form (`rawString` / `init?(rawString:)`) is the wire format,
/// unchanged from the `String?` era, because it is persisted (AppDefaults key
/// `sidebarSelection`), doubles as model row ids (`MailFolder.id`,
/// `SavedSearch.id`, `MailGroup.id`, `NestGroup.id`) and drag payloads, and
/// keys per-view settings (`SearchStripVisibility`). The codec round-trips
/// every string the app produces exactly, so a stored value needs no
/// migration:
///
/// | string                       | route                                  |
/// |------------------------------|----------------------------------------|
/// | `inbox` `unread` `flagged` `spam` `all` `snoozed` `reminders` `scheduled` `fallen` | the built-in case of that name |
/// | `folder:<maildir>/<relpath>` | `.folder(path:)` — a real maildir      |
/// | `vfolder:<maildir>/<relpath>`| `.vfolder(path:)` — a synthetic container |
/// | `gfolder:<Common>:<group>`   | `.groupFolder(_:group:)`               |
/// | `group:<name>`               | `.group(_:)` — an account group        |
/// | `nestgroup:<name>`           | `.nestGroup(_:)`                       |
/// | `saved:<uuid>`               | `.saved(_:)` (pre-uuid builds: `saved:<Name>`) |
/// | `kind:<slug>`                | `.kind(_:)` — a Flock                  |
/// | anything else (non-empty)    | `.account(_:)` — an account id         |
///
/// The `.account` arm is deliberately the catch-all: the old parse sites
/// treated any unrecognised id as "maybe an account address" and fell back to
/// the inbox when none matched, so a stale or unknown string still round-trips
/// and still resolves to the inbox. That includes a `kind:`/`gfolder:` string
/// whose slug/common folder this build no longer knows.
enum SidebarRoute: Hashable {
    // Built-in mailboxes and nests (no payload).
    case inbox, unread, flagged, spam, all
    case snoozed, reminders, scheduled, fallen

    /// One account folder by its notmuch path, `<accountMaildir>/<relativePath>`
    /// (`MailFolder.notmuchPath`). Kept whole — `folder:` matches it verbatim.
    case folder(path: String)
    /// A synthetic `\Noselect` container (`FolderTreeNode` with no maildir):
    /// same path shape, queried recursively.
    case vfolder(path: String)
    /// A group's common folder unioned across its members; `group` may be the
    /// built-in "All Accounts" pseudo-group.
    case groupFolder(CommonFolder, group: String)
    /// An account group's all-mail view.
    case group(String)
    /// A Nest group's union view.
    case nestGroup(String)
    /// A nest: `SavedSearch.uuid.uuidString` — or, in a selection stored by a
    /// pre-uuid build, the nest's NAME (`resolvedNest(in:)` handles both).
    case saved(String)
    /// A Flock (built-in mail-kind nest).
    case kind(MailKind)
    /// A bare `Account.id` — and, as the codec's catch-all, any id this build
    /// doesn't recognise (it resolves to the inbox, as it always did).
    case account(String)
}

// MARK: - String codec

extension SidebarRoute {
    private enum Prefix {
        static let folder = "folder:"
        static let vfolder = "vfolder:"
        static let groupFolder = "gfolder:"
        static let group = "group:"
        static let nestGroup = "nestgroup:"
        static let saved = "saved:"
        static let kind = "kind:"
    }

    private static let builtIns: [String: SidebarRoute] = [
        "inbox": .inbox, "unread": .unread, "flagged": .flagged, "spam": .spam,
        "all": .all, "snoozed": .snoozed, "reminders": .reminders,
        "scheduled": .scheduled, "fallen": .fallen,
    ]

    /// Decode a selection id. nil only for the empty string — every other
    /// string is SOME route (see the `.account` catch-all).
    init?(rawString raw: String) {
        guard !raw.isEmpty else { return nil }
        if let builtIn = Self.builtIns[raw] {
            self = builtIn
        } else if let route = Self.prefixed(raw) {
            self = route
        } else {
            self = .account(raw)
        }
    }

    /// The prefixed forms. A typed payload this build can't decode (an
    /// unknown `CommonFolder` or `MailKind`) returns nil → `.account` catch-all.
    private static func prefixed(_ raw: String) -> SidebarRoute? {
        if let path = payload(raw, Prefix.folder) { return .folder(path: path) }
        if let path = payload(raw, Prefix.vfolder) { return .vfolder(path: path) }
        if let name = payload(raw, Prefix.group) { return .group(name) }
        if let name = payload(raw, Prefix.nestGroup) { return .nestGroup(name) }
        if let key = payload(raw, Prefix.saved) { return .saved(key) }
        if let slug = payload(raw, Prefix.kind) { return MailKind(rawValue: slug).map { .kind($0) } }
        if let rest = payload(raw, Prefix.groupFolder) { return groupFolder(rest) }
        return nil
    }

    /// `<Common>:<group>` — split at the FIRST colon: a common-folder name
    /// never contains one, a group name may.
    private static func groupFolder(_ rest: String) -> SidebarRoute? {
        guard let colon = rest.firstIndex(of: ":"),
              let common = CommonFolder(rawValue: String(rest[..<colon])) else { return nil }
        return .groupFolder(common, group: String(rest[rest.index(after: colon)...]))
    }

    private static func payload(_ raw: String, _ prefix: String) -> String? {
        raw.hasPrefix(prefix) ? String(raw.dropFirst(prefix.count)) : nil
    }

    /// The wire form — persisted, and the row id of the item this route selects.
    var rawString: String {
        switch self {
        case .inbox: return "inbox"
        case .unread: return "unread"
        case .flagged: return "flagged"
        case .spam: return "spam"
        case .all: return "all"
        case .snoozed: return "snoozed"
        case .reminders: return "reminders"
        case .scheduled: return "scheduled"
        case .fallen: return "fallen"
        case .folder(let path): return Prefix.folder + path
        case .vfolder(let path): return Prefix.vfolder + path
        case .groupFolder(let common, let group): return Prefix.groupFolder + common.rawValue + ":" + group
        case .group(let name): return Prefix.group + name
        case .nestGroup(let name): return Prefix.nestGroup + name
        case .saved(let key): return Prefix.saved + key
        case .kind(let kind): return Prefix.kind + kind.rawValue
        case .account(let id): return id
        }
    }

    /// The selection a launch reads back from defaults: nothing stored → the
    /// inbox; the 0.0.53 rename's "purgatory" → `.fallen` (a store that was
    /// sitting in the nest when it was still called that relaunches into it).
    static func restored(from stored: String?) -> SidebarRoute {
        guard let stored else { return .inbox }
        if stored == "purgatory" { return .fallen }
        return SidebarRoute(rawString: stored) ?? .inbox
    }
}

// MARK: - Codable (as the wire string)

extension SidebarRoute: Codable {
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let route = SidebarRoute(rawString: raw) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "empty sidebar route")
        }
        self = route
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawString)
    }
}
