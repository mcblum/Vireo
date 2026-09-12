import Foundation
import SwiftUI

/// The L0 overlay for label changes (ARCHITECTURE.md layer L0, 0.0.74).
///
/// A label add has no tag to write — label membership is a FILE fact that
/// notmuch derives from `filenames`, and the file does not exist until the
/// drain sync pulls the server's copy down. So the instant feedback is held
/// here, in memory, exactly like `TriageEngine.postSyncInboxUntagIDs`, and
/// dropped the moment real truth agrees.
///
/// Two tempting alternatives were rejected, both for concrete reasons:
///
///  - **Hardlinking the file into the label folder.** The Vault does exactly
///    this, but the Vault lives OUTSIDE every mbsync channel. A hardlink inside
///    a channel running `Sync Pull Push New Gone` is a new local message, and
///    mbsync pushes it — verified on a real store, where Vireo-written local
///    Sent files later carried server-assigned `,U=` UIDs. That would race our
///    own `UID COPY` and leave a duplicate on any server that doesn't dedupe by
///    Message-ID.
///  - **A synthetic notmuch tag.** It would be a second source of truth for
///    something the database already knows, it needs its own reconcile to
///    unwrite, label paths carry '/' and spaces, and it would pollute
///    `NotmuchClient.allTags()` — which feeds search autocomplete. Being
///    durable, an abandoned label would leave a permanent phantom chip.
///
/// What is and isn't instant, stated plainly: the reader's chips and the Label
/// menu's check state are instant. The label FOLDER's own list fills on the
/// drain sync — exactly like a move's destination folder today. Consistency
/// with the existing verb beats inventing a mechanism for those few seconds.
@MainActor
final class FolderMembershipOverlay: ObservableObject {

    struct Pending: Equatable {
        var adds: Set<String> = []      // relativePaths
        var removes: Set<String> = []
        var stamped: Date = Date()
        var isEmpty: Bool { adds.isEmpty && removes.isEmpty }
    }

    /// messageID → the label changes the server hasn't confirmed yet.
    @Published private(set) var pending: [String: Pending] = [:]

    /// Crash/stall insurance: nothing stays pending past one drain plus slack.
    /// An overlay that outlived its op is a lie on screen, and a chip the user
    /// can't get rid of is worse than a chip that arrives a beat late.
    static let maxAge: TimeInterval = 10 * 60

    // MARK: - Writes

    func add(messageIDs: [String], folder: MailFolder) {
        apply(messageIDs) { $0.adds.insert(folder.relativePath); $0.removes.remove(folder.relativePath) }
    }

    func remove(messageIDs: [String], folder: MailFolder) {
        apply(messageIDs) { $0.removes.insert(folder.relativePath); $0.adds.remove(folder.relativePath) }
    }

    /// Undo, or a batch the executor gave up on: drop exactly what those
    /// intents claimed, leaving any unrelated pending change alone.
    func rollback(_ intents: [MailIntent]) {
        for intent in intents {
            switch intent.kind {
            case .addToFolder(let folder):
                apply([intent.messageID]) { $0.adds.remove(folder) }
            case .removeFromFolder(let folder):
                apply([intent.messageID]) { $0.removes.remove(folder) }
            default:
                continue
            }
        }
    }

    private func apply(_ messageIDs: [String], _ change: (inout Pending) -> Void) {
        for id in messageIDs {
            var entry = pending[id] ?? Pending()
            change(&entry)
            entry.stamped = Date()
            if entry.isEmpty { pending[id] = nil } else { pending[id] = entry }
        }
    }

    // MARK: - Reads

    func adds(for messageID: String) -> Set<String> { pending[messageID]?.adds ?? [] }
    func removes(for messageID: String) -> Set<String> { pending[messageID]?.removes ?? [] }

    /// The labels to SHOW for a message: what its files say, plus what the user
    /// just asked for, minus what they just took away.
    func labels(forMessageID id: String, files: [String], folders: [MailFolder]) -> [MailFolder] {
        let derived = MessageFolders.labels(files: files, folders: folders)
        guard let entry = pending[id], !entry.isEmpty else { return derived }
        return MessageFolders.applying(derived, adds: entry.adds, removes: entry.removes,
                                      folders: folders)
    }

    // MARK: - Settling

    /// Fresh truth arrived for one message — drop the pending entries its real
    /// file set already agrees with, and keep the rest.
    func settle(messageID id: String, actualFolderPaths: Set<String>) {
        guard var entry = pending[id] else { return }
        entry.adds.subtract(actualFolderPaths)                    // it's really there now
        entry.removes = entry.removes.intersection(actualFolderPaths)   // still there = still pending
        if entry.isEmpty { pending[id] = nil } else { pending[id] = entry }
    }

    /// Post-drain sweep: age out anything that outlived its operation.
    func settleAfterSync(now: Date = Date()) {
        let stale = pending.filter { now.timeIntervalSince($0.value.stamped) >= Self.maxAge }
        guard !stale.isEmpty else { return }
        for id in stale.keys { pending[id] = nil }
        DebugLog.log("folders: aged out \(stale.count) stale overlay entr(ies)")
    }
}
