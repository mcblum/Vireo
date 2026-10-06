import Foundation

/// Persists the app's small JSON stores OFF the main actor, in order
/// (GitLab #21).
///
/// The `@MainActor` stores (workflow state, reminders, sender rules, config,
/// drafts, …) used to encode and write their file inline on every mutation, so
/// each save was a main-thread stall proportional to the file. Now a store
/// takes a value snapshot on main (a copy-on-write copy — cheap) and hands it
/// here; encoding and the atomic write happen on one serial utility queue.
///
/// **Ordering.** One FIFO queue for every store: a later save can never land
/// before an earlier one, for the same file or across files. That is why this
/// is a `DispatchQueue` and not an actor — two `Task { await actor.write() }`
/// calls have no guaranteed order; two `queue.async` calls do.
///
/// **Reads see every earlier write.** `readSynchronously` runs ON the queue,
/// so a store loaded right after another instance saved (tests do this; so
/// does `ConfigFile.load()` after `saveConfig()`) reads the latest bytes, not
/// a file the queue hasn't reached yet.
///
/// **Quit.** `applicationShouldTerminate` drains the queue before the process
/// goes, and the test bundle drains it after every test (so a write never lands
/// in the next test's scratch profile or after the overrides are reset).
final class StoreWriter: @unchecked Sendable {

    static let shared = StoreWriter(label: "io.nationalmachine.vireo.store-writer")

    private let queue: DispatchQueue

    init(label: String) {
        queue = DispatchQueue(label: label, qos: .utility)
    }

    /// Encode `value` as JSON and write it atomically to `url`, after every
    /// write enqueued before it. `iso8601Dates` mirrors the stores that encode
    /// dates that way; `outputFormatting` the ones that pretty-print.
    func write<Value: Encodable & Sendable>(_ value: Value, to url: URL, iso8601Dates: Bool = false,
                                            outputFormatting: JSONEncoder.OutputFormatting = []) {
        queue.async {
            let encoder = JSONEncoder()
            encoder.outputFormatting = outputFormatting
            if iso8601Dates { encoder.dateEncodingStrategy = .iso8601 }
            do {
                try encoder.encode(value).write(to: url, options: .atomic)
            } catch {
                Self.logFailure(url, error)
            }
        }
    }

    /// Write already-encoded bytes atomically to `url`, in order.
    func write(_ data: Data, to url: URL) {
        queue.async {
            do { try data.write(to: url, options: .atomic) } catch { Self.logFailure(url, error) }
        }
    }

    /// Run any other ordered file work (a delete, a multi-file save) on the
    /// queue, after every write enqueued before it.
    func perform(_ work: @escaping @Sendable () -> Void) {
        queue.async(execute: work)
    }

    /// Resume once every write enqueued before this call has landed. Tests
    /// await this instead of sleeping.
    func flush() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            queue.async { done.resume() }
        }
    }

    /// Block the caller until every enqueued write has landed. For quit and
    /// test teardown only — never on a hot path.
    func drainSynchronously() {
        dispatchPrecondition(condition: .notOnQueue(queue))
        queue.sync {}
    }

    /// Read `url` after every write enqueued before this call has landed.
    /// Synchronous by design: the stores load once, at init, before their
    /// first use. Callers on main mark the call site `// main-actor I/O:`.
    func readSynchronously(_ url: URL) -> Data? {
        dispatchPrecondition(condition: .notOnQueue(queue))
        return queue.sync { try? Data(contentsOf: url) }
    }

    /// Run `work` on the queue and return its result to the (blocked) caller —
    /// for a store whose read is more than one file (a directory listing).
    func readSynchronously<T>(_ work: () -> T) -> T {
        dispatchPrecondition(condition: .notOnQueue(queue))
        return queue.sync(execute: work)
    }

    private static func logFailure(_ url: URL, _ error: Error) {
        DebugLog.warn("store-writer: \(url.lastPathComponent) not saved — \(error.localizedDescription)")
    }
}
