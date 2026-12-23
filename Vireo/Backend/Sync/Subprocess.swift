import Foundation

/// Run a child process to completion, reading stdout/stderr concurrently so a
/// full pipe buffer can't deadlock the child.
///
/// A launch that FAILS (missing binary, bad path) must still release its pipe
/// readers: they block until every write end closes, and on a failed launch
/// the only write ends are the parent's own. Left open, each failed launch
/// parked two threads forever, and a few dozen of them used up the process's
/// shared background-thread pool — after which timers, network callbacks and
/// every later subprocess stopped running (found 2026-12-23 on a Mac without
/// notmuch: the unit suite hung rather than failed). `closeWriteEnds` is that
/// release.
enum Subprocess {
    /// Close the parent's write ends so readers blocked on these pipes see EOF.
    /// For the launch-failure path only — after a successful launch the child
    /// owns the write ends.
    static func closeWriteEnds(_ pipes: Pipe?...) {
        for pipe in pipes { try? pipe?.fileHandleForWriting.close() }
    }

    struct Result { let status: Int32; let stdout: Data; let stderr: Data }

    private final class Box: @unchecked Sendable {
        private let lock = NSLock(); private var data = Data()
        func set(_ d: Data) { lock.lock(); data = d; lock.unlock() }
        var value: Data { lock.lock(); defer { lock.unlock() }; return data }
    }

    /// Like `run`, but stdout is wired to a pseudo-terminal so tools that gate
    /// progress output on `isatty` (mbsync prints its `C:/B:/N:` counters only to
    /// a console) keep emitting it. Each `\r`/`\n`-delimited segment is handed to
    /// `onLine` as it arrives. Falls back to `run` if a PTY can't be allocated.
    static func runWithProgress(_ path: String, _ args: [String], env: [String: String],
                                onLine: @escaping @Sendable (String) -> Void) async throws -> Result {
        var master: Int32 = -1, slave: Int32 = -1
        guard openpty(&master, &slave, nil, nil, nil) == 0 else {
            return try await run(path, args, env: env)   // no TTY → no live progress, still syncs
        }
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Result, Error>) in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: path)
            proc.arguments = args
            proc.environment = env
            proc.standardOutput = FileHandle(fileDescriptor: slave, closeOnDealloc: false)
            let err = Pipe()
            proc.standardError = err
            let eb = Box()
            let group = DispatchGroup()
            let q = DispatchQueue(label: "subprocess.pty", attributes: .concurrent)
            group.enter(); q.async { eb.set(err.fileHandleForReading.readDataToEndOfFile()); group.leave() }
            group.enter()
            q.async {
                var buf = [UInt8](repeating: 0, count: 4096)
                var pending = [UInt8]()
                while true {
                    let n = read(master, &buf, buf.count)
                    if n <= 0 { break }   // 0 = EOF; <0 = EIO once the child closes the slave
                    pending.append(contentsOf: buf[0..<n])
                    while let i = pending.firstIndex(where: { $0 == 0x0d || $0 == 0x0a }) {
                        if i > 0 { onLine(String(decoding: pending[0..<i], as: UTF8.self)) }
                        pending.removeSubrange(0...i)
                    }
                }
                if !pending.isEmpty { onLine(String(decoding: pending, as: UTF8.self)) }
                group.leave()
            }
            proc.terminationHandler = { p in
                group.wait()
                close(master)
                cont.resume(returning: Result(status: p.terminationStatus, stdout: Data(), stderr: eb.value))
            }
            do {
                try proc.run()
                close(slave)   // parent drops its copy; the child keeps its dup
            } catch {
                // Slave first: closing it is what ends the reader's `read(master)`.
                // Closing the master while that read is in flight blocks until
                // the read returns, so master-first deadlocked right here.
                close(slave)
                closeWriteEnds(err)
                group.notify(queue: q) { [master] in
                    close(master)
                    cont.resume(throwing: error)
                }
            }
        }
    }

    /// Run a child to completion. Pass `stdin` to feed the process input (e.g.
    /// piping a message to bogofilter for scoring); it's written on a background
    /// queue and the write end closed, so a large body can't deadlock.
    static func run(_ path: String, _ args: [String], env: [String: String],
                    stdin: Data? = nil) async throws -> Result {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Result, Error>) in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: path)
            proc.arguments = args
            proc.environment = env
            let out = Pipe(), err = Pipe()
            proc.standardOutput = out
            proc.standardError = err
            let inPipe: Pipe? = stdin != nil ? Pipe() : nil
            if let inPipe { proc.standardInput = inPipe }
            let ob = Box(), eb = Box()
            let group = DispatchGroup()
            let q = DispatchQueue(label: "subprocess.pipe", attributes: .concurrent)
            group.enter(); q.async { ob.set(out.fileHandleForReading.readDataToEndOfFile()); group.leave() }
            group.enter(); q.async { eb.set(err.fileHandleForReading.readDataToEndOfFile()); group.leave() }
            proc.terminationHandler = { p in
                group.wait()
                cont.resume(returning: Result(status: p.terminationStatus, stdout: ob.value, stderr: eb.value))
            }
            do {
                try proc.run()
                if let inPipe, let stdin {
                    q.async {
                        // Throwing API: a broken pipe must not raise an uncatchable
                        // ObjC exception (the old write(_:) would crash the app).
                        try? inPipe.fileHandleForWriting.write(contentsOf: stdin)
                        try? inPipe.fileHandleForWriting.close()
                    }
                }
            } catch {
                closeWriteEnds(out, err, inPipe)
                cont.resume(throwing: error)
            }
        }
    }
}
