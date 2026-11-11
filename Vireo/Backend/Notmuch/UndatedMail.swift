import Foundation

/// Mail with no usable `Date:` header (some bulk senders omit it). notmuch
/// indexes such a message at timestamp 0, so it sorts as the OLDEST thread in
/// every view: dated 1969 at the very bottom of a short folder, and cut off
/// entirely by the list's newest-N window in a long one — while the unread
/// badge, which only counts, still includes it. That was the "1 unread, nothing
/// in the list" field case of 2026-11-11.
///
/// The fix is to date such a message by when it ARRIVED: the topmost
/// `Received:` header (the final delivery hop), else the file's creation date.
/// Pure helpers here; `NotmuchClient.search` and the reader apply them.
enum UndatedMail {

    /// Selects messages notmuch indexed at the epoch. (`date:..1970` does not —
    /// notmuch's date parser rejects it; the `@<seconds>` form is exact.)
    static let clause = "date:@0..@1"

    /// The epoch as notmuch reports it for a message with no parseable date.
    static func isUndated(_ date: Date) -> Bool { date.timeIntervalSince1970 <= 1 }

    /// When the message arrived, from its raw header map (lowercased keys,
    /// FIRST occurrence kept — so `received` is the final delivery hop).
    static func arrivalDate(headers: [String: String]) -> Date? {
        guard let received = headers["received"],
              let semicolon = received.lastIndex(of: ";") else { return nil }
        return parseRFC2822(String(received[received.index(after: semicolon)...]))
    }

    /// When the message arrived, from its backing files: the first readable
    /// file's `Received:` date, else the oldest file creation date.
    static func arrivalDate(files: [String]) -> Date? {
        for path in files {
            if let headers = MaildirMessage.rawHeaders(atPath: path),
               let date = arrivalDate(headers: headers) { return date }
        }
        return files.compactMap(MaildirMessage.creationDate).min()
    }

    /// An RFC 2822 date-time, tolerating a missing weekday, missing seconds
    /// and trailing comments ("… +0000 (UTC)").
    static func parseRFC2822(_ raw: String) -> Date? {
        var text = raw
        while let open = text.firstIndex(of: "("), let close = text[open...].firstIndex(of: ")") {
            text.removeSubrange(open...close)
        }
        text = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        for format in ["EEE, d MMM yyyy HH:mm:ss Z", "d MMM yyyy HH:mm:ss Z",
                       "EEE, d MMM yyyy HH:mm Z", "d MMM yyyy HH:mm Z"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: text) { return date }
        }
        return nil
    }

    /// Fold arrival dates into a newest-first search result.
    ///
    /// - `window`: what the (possibly capped) search returned.
    /// - `extras`: threads matching the same query AND `clause` — the ones a
    ///   capped window may have cut off.
    /// - `arrivals`: arrival date by `topMessageID`.
    /// - `capped`: the window hit its limit, so older threads exist beyond it.
    ///
    /// An undated thread takes its arrival date; an extra joins only when it
    /// belongs inside the window (newer than the window's oldest dated row) —
    /// one that arrived before the cut-off stays out, like any other old mail.
    /// Returns `window` untouched when nothing needed re-dating.
    static func merging(window: [ThreadSummary], extras: [ThreadSummary],
                        arrivals: [String: Date], capped: Bool,
                        now: Date = Date()) -> [ThreadSummary] {
        var changed = false
        var indexByThread: [String: Int] = [:]
        var out: [ThreadSummary] = window.enumerated().map { index, thread in
            indexByThread[thread.threadID] = index
            guard isUndated(thread.date), let arrival = arrivals[thread.topMessageID] else { return thread }
            changed = true
            return thread.withDate(arrival, now: now)
        }
        let cutoff = capped ? out.map(\.date).filter { !isUndated($0) }.min() : nil
        for extra in extras {
            guard let arrival = arrivals[extra.topMessageID] else { continue }
            if let index = indexByThread[extra.threadID] {
                // Already in the window under an older, dated message: the
                // undated one arrived later, so the thread sorts by it.
                guard arrival > out[index].date else { continue }
                out[index] = out[index].withDate(arrival, now: now)
            } else {
                if let cutoff, arrival < cutoff { continue }
                indexByThread[extra.threadID] = out.count
                out.append(extra.withDate(arrival, now: now))
            }
            changed = true
        }
        guard changed else { return window }
        // Stable: equal dates keep notmuch's order.
        return out.enumerated()
            .sorted { $0.element.date != $1.element.date ? $0.element.date > $1.element.date : $0.offset < $1.offset }
            .map(\.element)
    }
}
