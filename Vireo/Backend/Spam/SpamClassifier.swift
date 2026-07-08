import Foundation

/// One classifier's verdict on a message. `score` is 0…1 (classifier-specific);
/// `source` and `reason` are carried so a future "Assistant Activity" view can
/// show what decided what, and why.
struct SpamVerdict: Sendable {
    enum Label: String, Sendable { case spam, ham, unsure }
    let label: Label
    let score: Double
    let source: String        // which classifier produced this ("bogofilter", …)
    let reason: String?       // optional human explanation (used by LLM/rich hooks)
    /// A definitive verdict ENDS the pipeline immediately — no later classifier can
    /// override it. The trusted-sender allowlist uses this to make a known-good
    /// sender's ham final, so bogofilter can't re-flag them.
    var definitive: Bool = false
    var isSpam: Bool { label == .spam }
}

/// A pluggable spam classifier — the extension point ("hook") in the detection
/// loop. The built-in `BogofilterClassifier` ships in the app; an external one
/// (an rspamd service in a VM, an LLM endpoint, …) can be added later by
/// conforming to this and registering it with `SpamFilter`. Implementations run
/// off the main actor and must be cheap to call per message.
protocol SpamClassifier: Sendable {
    var name: String { get }

    /// Classify the message at maildir path `file`. Returns nil when the
    /// classifier has no opinion (treated as "not spam", never as a vote).
    func classify(file: String) async -> SpamVerdict?

    /// Learn `files` as spam (or ham). Best-effort; errors are swallowed.
    func train(files: [String], asSpam: Bool) async
}
