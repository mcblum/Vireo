import Foundation

/// Type-safe builder for notmuch query strings.
///
/// Both "account groups" and the search field compile down to one of these,
/// which is why those features are nearly free — the engine does the work.
indirect enum NotmuchQuery: Hashable {
    case inbox
    case folder(String)              // folder:<maildir path>
    case path(String)                // path:<dir>/** — everything under a maildir
    case from(String)
    case tag(String)                 // tag:flagged
    case thread(String)              // thread:<id> — scope to one thread (for reconcile)
    case freeText(String)            // raw user search
    case allOf([NotmuchQuery])       // AND
    case anyOf([NotmuchQuery])       // OR

    /// A folder VIEW: the folder's PHYSICAL contents. Junk/Trash folders' mail
    /// is tagged `spam`/`deleted` — the very tags notmuch's `exclude_tags` and
    /// `excluding()` strip — so clicking Spam showed an empty pane over 2,000+
    /// messages (2026-07-14 field find). Naming both tags in an always-true
    /// clause lifts the config-level exclusion (the `unexcludedSelector` trick),
    /// and `excluding()` skips its app-level strips when the tags are named.
    static func folderContents(_ path: String) -> NotmuchQuery {
        .allOf([.folder(path), .freeText("(tag:spam or not tag:spam)"),
                .freeText("(tag:deleted or not tag:deleted)")])
    }

    /// AND two queries — dropping an all-mail side entirely. notmuch treats "*"
    /// as match-all ONLY when it is the whole query; inside a larger expression
    /// it degrades to a term wildcard and silently corrupts results (verified
    /// live: `(*) AND (x)` returns a wrong subset, not x). `* AND x` must
    /// therefore compile to just `x`.
    func and(_ other: NotmuchQuery) -> NotmuchQuery {
        if string == "*" { return other }
        if other.string == "*" { return self }
        return .allOf([self, other])
    }

    /// Render to a notmuch query string.
    var string: String {
        switch self {
        case .inbox:            return "tag:inbox"
        case .folder(let p):    return "folder:\"\(p)\""
        case .path(let p):      return "path:\(p)/**"
        case .from(let a):      return "from:\(a)"
        case .tag(let t):       return "tag:\(t)"
        case .thread(let t):    return "thread:\(t)"
        case .freeText(let t):  return t
        case .allOf(let qs):    return qs.map { "(\($0.string))" }.joined(separator: " AND ")
        case .anyOf(let qs):    return qs.map { "(\($0.string))" }.joined(separator: " OR ")
        }
    }
}
