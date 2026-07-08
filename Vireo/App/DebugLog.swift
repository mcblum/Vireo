import Foundation

/// Diagnostics → /tmp/vireo.log, surfaced by the in-app log viewer.
///
/// Each line is tagged with a level — `<date> [INFO|WARN|ERROR] message` — so the
/// in-app log viewer can filter and colorize. `log(_:)` stays the default (info) so
/// existing call sites keep working; reach for `warn`/`error` on the paths worth
/// surfacing (a failed sync, a dropped connection).
enum DebugLog {
    enum Level: String { case info = "INFO", warn = "WARN", error = "ERROR" }

    static func log(_ s: String, level: Level = .info) {
        // Written in release too (not just DEBUG): the in-app log viewer reads this file,
        // and a diagnosable sync/TLS failure on a clean install is exactly when a user
        // needs it. Bounded so it can't grow without limit on a user's machine.
        let path = "/tmp/vireo.log"
        let line = "\(Date()) [\(level.rawValue)] \(s)\n"
        guard let data = line.data(using: .utf8) else { return }
        if let h = FileHandle(forWritingAtPath: path) {
            h.seekToEndOfFile()
            if h.offsetInFile > 2_000_000 {   // ~2 MB → start fresh
                try? h.close()
                try? data.write(to: URL(fileURLWithPath: path))
                return
            }
            h.write(data); try? h.close()
        } else {
            try? data.write(to: URL(fileURLWithPath: path))
        }
    }

    /// The last `lines` of the log, capped at `maxChars` — the "what was
    /// happening" snapshot for invasive diagnostics. Reads only the file tail.
    static func tail(_ lines: Int, maxChars: Int = 2400) -> String {
        guard let h = FileHandle(forReadingAtPath: "/tmp/vireo.log") else { return "" }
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
