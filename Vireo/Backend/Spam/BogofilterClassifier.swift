import Foundation

/// Built-in Bayesian classifier — shells out to the bundled `bogofilter` CLI.
/// The wordlist (a single `wordlist.db`) lives in Application Support; cold-start
/// is handled by bootstrap-training from the user's own Spam/ham mail, so it's
/// useful on day one and keeps adapting as the user marks spam/not-spam.
struct BogofilterClassifier: SpamClassifier {
    let name = "bogofilter"

    /// Cap the bytes piped in for scoring — headers + a slice of the body are
    /// plenty for Bayes, and it bounds cost on huge messages with attachments.
    private static let classifyByteCap = 64 * 1024
    /// Batch training files so a big bootstrap can't blow past ARG_MAX.
    private static let trainChunk = 200

    private var binary: String { BundledTools.path(for: "bogofilter") }

    /// Per-app wordlist directory (never the user's global ~/.bogofilter).
    private var dataDir: String {
        let dir = BundledTools.supportDirectory.appendingPathComponent("bogofilter", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.path
    }

    func classify(file: String) async -> SpamVerdict? {
        guard let handle = FileManager.default.contents(atPath: file) else { return nil }
        let input = handle.prefix(Self.classifyByteCap)
        // `bogofilter -T -d DIR` → terse "S 0.99" / "H 1.1e-15" / "U 0.5" on stdout.
        guard let result = try? await Subprocess.run(
                binary, ["-T", "-d", dataDir],
                env: ProcessInfo.processInfo.environment, stdin: Data(input)) else { return nil }
        let text = String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = text.split(separator: " ")
        guard let verdict = parts.first?.uppercased(),
              let score = parts.dropFirst().first.flatMap({ Double($0) }) else { return nil }
        let label: SpamVerdict.Label = verdict == "S" ? .spam : (verdict == "H" ? .ham : .unsure)
        return SpamVerdict(label: label, score: score, source: name, reason: nil)
    }

    func train(files: [String], asSpam: Bool) async {
        guard !files.isEmpty else { return }
        let flag = asSpam ? "-s" : "-n"   // register spam / ham
        var i = 0
        while i < files.count {
            let chunk = Array(files[i..<min(i + Self.trainChunk, files.count)])
            // `-B` treats the arguments as message files to register.
            _ = try? await Subprocess.run(binary, [flag, "-B", "-d", dataDir] + chunk,
                                          env: ProcessInfo.processInfo.environment)
            i += Self.trainChunk
        }
    }
}
