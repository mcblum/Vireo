import Foundation
import os

/// The content-free "what was the app doing" tag on every stall report
/// (`last_operation`, GitLab #14).
///
/// Stall telemetry used to carry only a duration, and its thread snapshot is
/// taken on a main-queue hop AFTER the stall — the moment the blocker is gone.
/// Only invasive opt-ins carried the activity-log tail, so thousands of stall
/// events could not say what blocked. This records the CATEGORY of the last
/// activity-log line — the code-literal prefix before the first `:` of a
/// `DebugLog` message (`sync`, `list`, `reload`, `folders`, …) — and nothing
/// else.
///
/// **Privacy contract:** the tag can only ever be one of `knownCategories`,
/// `other`, or `none`. Every allow-listed value is a string literal from
/// Vireo's own source, so a log line whose prefix is interpolated (a folder
/// name, a subject) can never leak through: it either fails the allow-list
/// and reads `other`, or collides with a category name and says nothing. The
/// message text itself is never stored here — only the derived category.
enum StallAttribution {
    /// Log categories a stall may be attributed to. Extend when a new
    /// subsystem starts logging with a `category:` prefix; anything absent
    /// reads `other`, which is safe but uninformative.
    static let knownCategories: Set<String> = [
        "abuse", "adopt", "assist-store", "assistant", "contacts", "corrections",
        "drafts", "fallen", "fallen restore", "find", "folders", "idle", "imap",
        "launch", "list", "llm", "mcp", "notmuch", "notmuch tag", "ops", "reader",
        "reconcile", "reload", "reminders", "screen", "search", "spam",
        "spam reconcile", "splice", "sync", "sync-forensics", "telemetry",
        "unsubscribe", "vault", "vault retention", "veil", "workflow",
        "workflow sweep",
    ]

    /// Tag value for a message whose prefix is not allow-listed.
    static let other = "other"
    /// Tag value before any log line has been recorded this run.
    static let noActivity = "none"

    /// Longest prefix considered: category literals are short, and capping
    /// the scan keeps this cheap on every log line.
    private static let maxPrefixLength = 32

    /// The watchdog's own lines (`main thread: STALLED …`) are the stall
    /// being reported, never its cause, so they do not move the tag.
    static let watchdogPrefix = "main thread:"

    /// Pure: the allow-listed category of one `DebugLog` message (NOT the
    /// file line — no date or level prefix), else `other`.
    static func category(ofLogMessage message: String) -> String {
        let head = message.prefix(maxPrefixLength)
        guard let colon = head.firstIndex(of: ":") else { return other }
        let candidate = head[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
        return knownCategories.contains(candidate) ? candidate : other
    }

    /// Holds the most recent category. An instance (not bare statics) so a
    /// test can drive its own without racing the host app's log lines.
    final class Recorder {
        private let last = OSAllocatedUnfairLock<String>(initialState: StallAttribution.noActivity)

        /// Called for every log line, from any thread.
        func note(logMessage message: String) {
            guard !message.hasPrefix(StallAttribution.watchdogPrefix) else { return }
            let category = StallAttribution.category(ofLogMessage: message)
            last.withLock { $0 = category }
        }

        /// The category of the most recent non-watchdog log line.
        var lastOperation: String { last.withLock { $0 } }
    }

    static let shared = Recorder()

    /// Called by `DebugLog.log` for every line, from any thread.
    static func note(logMessage message: String) { shared.note(logMessage: message) }

    static var lastOperation: String { shared.lastOperation }
}
