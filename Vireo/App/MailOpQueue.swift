import Foundation

/// One server side effect owed for one message — pure data, so the queue can
/// inspect, deduplicate, coalesce, and batch it. Everything a user does to mail
/// funnels through these: the UI and the local index update instantly elsewhere
/// (see ARCHITECTURE.md layers L0/L1); a MailIntent is only the part the SERVER
/// still needs to hear about.
struct MailIntent: Equatable {
    enum Kind: Equatable {
        case trash                              // → the account's Trash (resolved at execution)
        case restoreFromTrash(to: String)       // Trash → original folder (undo of trash)
        case routeSpam                          // → the account's Spam (resolved at execution)
        case rescueSpam                         // → INBOX (not-spam / undo of spam)
        case moveTo(folder: String)             // → a named folder (move / archive-with-folder)
        case moveBack(from: String, to: String) // undo of a folder move
    }

    let accountMaildir: String
    let messageID: String
    /// The message's folder when the intent was created — the move's source.
    let sourceFolder: String
    let kind: Kind

    /// Two intents on the same message that cancel to a no-op if neither has
    /// executed: the user changed their mind faster than the network moved.
    func isInverse(of other: MailIntent) -> Bool {
        guard accountMaildir == other.accountMaildir, messageID == other.messageID else { return false }
        switch (kind, other.kind) {
        case (.trash, .restoreFromTrash), (.restoreFromTrash, .trash),
             (.routeSpam, .rescueSpam), (.rescueSpam, .routeSpam):
            return true
        default:
            return false
        }
    }

    /// Intents executing in one IMAP conversation: same account, same kind of
    /// move, same destination. (Source folders may differ — the mover groups
    /// by source folder internally.)
    var batchKey: String {
        let kindKey: String
        switch kind {
        case .trash:                        kindKey = "trash"
        case .restoreFromTrash(let to):     kindKey = "restore→\(to)"
        case .routeSpam:                    kindKey = "spam"
        case .rescueSpam:                   kindKey = "rescue"
        case .moveTo(let folder):           kindKey = "move→\(folder)"
        case .moveBack(let from, let to):   kindKey = "back:\(from)→\(to)"
        }
        return "\(accountMaildir)|\(kindKey)"
    }
}

/// THE single funnel for mail side effects (ARCHITECTURE.md, layer L2): user
/// actions and reconciles enqueue intents; ONE worker drains them serially,
/// one batch (account × kind × destination) at a time; when the queue empties
/// after real work, ONE sync runs — never one per click.
///
/// Guarantees this layer exists to make structural (not conventional):
///  1. A user action NEVER opens its own IMAP conversation or triggers its own
///     sync — clicks are O(overlay + one local tag write), period.
///  2. Inverse intents (delete→undelete, spam→not-spam) cancel BEFORE the
///     network hears about either, when the first hasn't started executing.
///  3. Server work is serial: no concurrent per-click IMAP conversations
///     competing with each other, mbsync, and the UI's notmuch reads.
actor MailOpQueue {
    /// Executes one batch (all intents share `batchKey`). Provided by AppState —
    /// resolves account/auth, runs the IMAP move. Must not throw: failures are
    /// logged and the post-sync reconciles self-heal (tags disagree with folder
    /// → reconcileSpamRouting / reconcileNotSpamRouting re-route next sync).
    typealias Executor = ([MailIntent]) async -> Void
    /// Runs once per drain that executed at least one batch — the ONE sync.
    typealias DrainHandler = () async -> Void

    private var pending: [MailIntent] = []
    private var draining = false
    private let executor: Executor
    private let onDrain: DrainHandler

    init(executor: @escaping Executor, onDrain: @escaping DrainHandler) {
        self.executor = executor
        self.onDrain = onDrain
    }

    /// Pure so tests can pin the semantics: an incoming intent CANCELS a pending
    /// inverse instead of joining the queue; duplicates are dropped; everything
    /// else appends in order.
    static func merging(_ pending: [MailIntent], with incoming: [MailIntent]) -> (queue: [MailIntent], cancelled: Int) {
        var queue = pending
        var cancelled = 0
        for intent in incoming {
            if let inverse = queue.firstIndex(where: { intent.isInverse(of: $0) }) {
                queue.remove(at: inverse)       // net zero — the network never hears about either
                cancelled += 1
            } else if !queue.contains(intent) { // reconciles may re-offer what's already owed
                queue.append(intent)
            }
        }
        return (queue, cancelled)
    }

    func enqueue(_ intents: [MailIntent]) {
        guard !intents.isEmpty else { return }
        let (merged, cancelled) = Self.merging(pending, with: intents)
        pending = merged
        if cancelled > 0 { DebugLog.info("ops: \(cancelled) intent pair(s) cancelled out before reaching the network") }
        drainIfNeeded()
    }

    /// Diagnostic/testing visibility.
    var pendingCount: Int { pending.count }

    private func drainIfNeeded() {
        guard !draining, !pending.isEmpty else { return }
        draining = true
        Task { await drain() }
    }

    private func drain() async {
        var executedBatches = 0
        while !pending.isEmpty {
            // Take the head's whole batch (same account/kind/destination), keeping
            // FIFO order between batches so same-message ops replay in user order.
            let key = pending[0].batchKey
            var batch: [MailIntent] = []
            pending.removeAll { intent in
                guard intent.batchKey == key else { return false }
                batch.append(intent)
                return true
            }
            DebugLog.info("ops: executing \(batch.count) intent(s) [\(key)] — \(pending.count) pending behind")
            await executor(batch)
            executedBatches += 1
        }
        // `draining` stays true THROUGH the drain's sync: `quiesce()` must not
        // report idle while onDrain is about to fire one (the E2E harness
        // releases process-global profile overrides on idle — a sync scheduled
        // after that ran against the wrong profile). Intents enqueued while
        // onDrain's sync runs see draining=true, skip starting, and are picked
        // up by the trailing drainIfNeeded.
        if executedBatches > 0 { await onDrain() }
        draining = false
        drainIfNeeded()
    }

    /// Wait until the queue is FULLY idle — nothing pending, no drain (or its
    /// trailing sync) in flight. The E2E harness awaits this before tearing
    /// down its profile overrides.
    func quiesce() async {
        while draining || !pending.isEmpty {
            try? await Task.sleep(for: .milliseconds(25))
        }
    }
}
