import Foundation

/// Which of an expanded thread's messages the list shows as child rows.
///
/// Owner review 2026-10-02: a 10-message thread expanded into ten tall rows
/// that pushed the rest of the inbox off-screen. An expanded thread now lists
/// its newest `compactCount` messages plus one "Show all N messages" row;
/// clicking that widens THIS thread to its full list for the session. The
/// full history lives in the reader (which shows the whole conversation);
/// the expanded list stays as the quick jump-to-a-message index.
///
/// Pure (generic so tests use plain strings); pinned by ExpandedThreadWindowTests.
enum ExpandedThreadWindow {
    /// Newest messages shown before "Show all".
    static let compactCount = 3

    struct Window<T: Equatable>: Equatable {
        /// Child rows to render, newest first.
        let children: [T]
        /// Non-nil → append a "Show all N messages" row with this N.
        let showAllTotal: Int?
    }

    /// - Parameters:
    ///   - newestFirst: the thread's messages, newest first.
    ///   - showingAll: the user already asked for this thread's full list.
    static func window<T: Equatable>(_ newestFirst: [T], showingAll: Bool) -> Window<T> {
        guard !showingAll, newestFirst.count > compactCount else {
            return Window(children: newestFirst, showAllTotal: nil)
        }
        return Window(children: Array(newestFirst.prefix(compactCount)), showAllTotal: newestFirst.count)
    }

    static func showAllLabel(total: Int) -> String { "Show all \(total) messages" }
}
