import Foundation

/// Discovers an account's folders by walking its maildir on disk. A maildir
/// folder is any directory containing a `cur` subdirectory; container dirs (like
/// Gmail's `[Gmail]`) have no `cur` and are skipped but descended into.
enum FolderScanner {

    /// Folders for one account, normalized + sorted (common first, then custom).
    static func folders(accountMaildir: String) -> [MailFolder] {
        let root = "\(MbsyncConfig.maildirRoot)/\(accountMaildir)"
        let raw = scan(root: root)
        return raw
            .map { MailFolder.classify(accountMaildir: accountMaildir, relativePath: $0) }
            .sorted { $0.sortKey < $1.sortKey }
    }

    /// Relative maildir folder paths under `root` (e.g. "INBOX", "[Gmail]/All Mail").
    /// The walk tolerates a LIVE maildir: mbsync renames/creates under us on
    /// every sync, so mid-walk filesystem errors are expected — the handler
    /// skips and continues instead of letting them propagate (half of the
    /// 2026-07-08 launch-crash hardening; the other half is never running
    /// this on the main thread — see AppState.folders(forAccountID:)).
    private static func scan(root: String) -> [String] {
        let fm = FileManager.default
        let rootURL = URL(fileURLWithPath: root)
        guard let walker = fm.enumerator(at: rootURL,
                                         includingPropertiesForKeys: [.isDirectoryKey],
                                         options: [.skipsHiddenFiles],
                                         errorHandler: { url, error in
                                             DebugLog.log("folders: scan skipping \(url.lastPathComponent): \(error.localizedDescription)")
                                             return true   // skip and continue
                                         }) else { return [] }
        var found: [String] = []
        for case let url as URL in walker {
            guard (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { continue }
            let name = url.lastPathComponent
            if name == "cur" || name == "new" || name == "tmp" {
                walker.skipDescendants()      // don't recurse into maildir internals
                continue
            }
            // It's a real folder if it holds a `cur` maildir subdir.
            if fm.fileExists(atPath: url.appendingPathComponent("cur").path) {
                let rel = url.path
                    .replacingOccurrences(of: root + "/", with: "")
                    .replacingOccurrences(of: root, with: "")
                if !rel.isEmpty { found.append(rel) }
            }
        }
        return found
    }
}
