import Foundation

/// Diagnostics → ~/Library/Logs/Vireo/vireo.log, surfaced by the in-app log viewer.
///
/// Each line is tagged with a level — `<date> [INFO|WARN|ERROR] message` — so the
/// in-app log viewer can filter and colorize. `log(_:)` stays the default (info) so
/// existing call sites keep working; reach for `warn`/`error` on the paths worth
/// surfacing (a failed sync, a dropped connection).
///
/// The log used to live at /tmp/vireo.log — world-readable-by-default territory on
/// a multi-user Mac, and it can carry subject lines and sender names (SECURITY.md
/// gap #2, fixed 0.0.34). It now lives under ~/Library/Logs (or VIREO_DATA_DIR for
/// isolated test profiles), created 0600, and the legacy /tmp file is deleted on
/// first write so the old copy doesn't linger.
enum DebugLog {
    enum Level: String { case info = "INFO", warn = "WARN", error = "ERROR" }

    /// Cache of the last resolution, keyed by the override it was computed for.
    private nonisolated(unsafe) static var cached: (override: URL?, url: URL)?

    /// `~/Library/Logs/Vireo/vireo.log`, or inside whichever scratch root a test
    /// (or `VIREO_DATA_DIR`) has relocated app data to.
    ///
    /// This was a `static let` — "resolved once per process, env is immutable" —
    /// which was true of the env var and wrong about the tests. The integration
    /// and E2E harnesses relocate app data with the
    /// `BundledTools.supportDirectoryOverride` STATIC, set per test after the
    /// process is already running, and a `static let` cannot see that. So every
    /// suite run wrote the developer's real `~/Library/Logs/Vireo/vireo.log` —
    /// a file that carries subject lines and sender names (SECURITY.md gap #2).
    ///
    /// Recomputed only when the override actually changes: log lines are
    /// frequent, so the steady state is one optional comparison, not a mkdir.
    ///
    /// In an XCTest host with no override in force, the host's scratch profile
    /// (`TestHostIsolation`) — never the real log.
    static var url: URL {
        let override = BundledTools.supportDirectoryOverride
        // Keyed on the floor too, so a resolution made before the launcher
        // installed it can never pin the real log for the whole test run.
        let key = override ?? TestHostIsolation.profile?.root
        if let cached, cached.override == key { return cached.url }

        let dir: URL
        if let override {
            dir = override                        // per-test scratch root
        } else if let env = ProcessInfo.processInfo.environment["VIREO_DATA_DIR"],
                  !env.isEmpty {
            dir = URL(fileURLWithPath: (env as NSString).expandingTildeInPath,
                      isDirectory: true)
        } else if let floor = TestHostIsolation.profile?.root {
            dir = floor                           // XCTest host scratch profile
        } else {
            dir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Logs/Vireo", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // One-time cleanup of the pre-0.0.34 location — it could hold subject lines.
        try? FileManager.default.removeItem(atPath: "/tmp/vireo.log")
        let resolved = dir.appendingPathComponent("vireo.log")
        cached = (key, resolved)
        return resolved
    }

    static func log(_ s: String, level: Level = .info) {
        // Written in release too (not just DEBUG): the in-app log viewer reads this file,
        // and a diagnosable sync/TLS failure on a clean install is exactly when a user
        // needs it. Bounded so it can't grow without limit on a user's machine.
        StallAttribution.note(logMessage: s)   // category only — see StallAttribution
        let line = "\(Date()) [\(level.rawValue)] \(s)\n"
        guard let data = line.data(using: .utf8) else { return }
        if let h = FileHandle(forWritingAtPath: url.path) {
            h.seekToEndOfFile()
            if h.offsetInFile > 2_000_000 {   // ~2 MB → start fresh
                try? h.close()
                writeFresh(data)
                return
            }
            h.write(data); try? h.close()
        } else {
            writeFresh(data)
        }
    }

    /// First write (or post-rotation rewrite): create the file owner-only. The
    /// log can contain subject lines and sender names — never group/world-readable.
    private static func writeFresh(_ data: Data) {
        try? data.write(to: url)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                               ofItemAtPath: url.path)
    }

    /// The last `lines` of the log, capped at `maxChars` — the "what was
    /// happening" snapshot for invasive diagnostics. Reads only the file tail.
    static func tail(_ lines: Int, maxChars: Int = 2400) -> String {
        guard let h = FileHandle(forReadingAtPath: url.path) else { return "" }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        let want = UInt64(min(size, 16_384))
        try? h.seek(toOffset: size - want)
        guard let data = try? h.readToEnd() else { return "" }
        let all = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
        let text = all.suffix(lines).joined(separator: "\n")
        return String(text.suffix(maxChars))
    }

    static func info(_ s: String)  { log(s, level: .info) }
    static func warn(_ s: String)  { log(s, level: .warn) }
    static func error(_ s: String) { log(s, level: .error) }
}
