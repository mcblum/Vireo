import Foundation

/// FIFO async mutex serializing every notmuch DB WRITE across the app.
///
/// notmuch is single-writer: `notmuch tag` (triage) racing `notmuch new` (the
/// sync's index pass) makes the loser fail INSTANTLY with "couldn't get write
/// lock" — and a swallowed failure is a silently lost user action ("I marked
/// three as spam and two came back"). Every writer takes this gate, so a tag
/// issued mid-sync simply waits the few seconds `notmuch new` needs and then
/// commits. Reads are deliberately NOT gated — Xapian's MVCC lets searches run
/// against a consistent snapshot while a write is in flight.
actor NotmuchWriteGate {
    static let shared = NotmuchWriteGate()

    private var isLocked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func withLock<T>(_ body: () async throws -> T) async rethrows -> T {
        await acquire()
        defer { release() }
        return try await body()
    }

    private func acquire() async {
        if !isLocked { isLocked = true; return }
        await withCheckedContinuation { waiters.append($0) }
    }

    private func release() {
        if waiters.isEmpty { isLocked = false }
        else { waiters.removeFirst().resume() }   // hand the lock to the next in line
    }
}
