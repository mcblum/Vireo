import Foundation

/// One labeled evaluation case: a synthetic email and the Flock it should land in.
/// The corpus is a bundled JSON resource (`flock-eval-corpus.json`) so both the eval
/// test and a future in-app "test my model" check read the same ground truth.
struct FlockEvalCase: Codable, Sendable {
    let from: String
    let subject: String
    let body: String
    let expected: String            // MailKind slug
    var expectedKind: MailKind? { MailKind(rawValue: expected) }
}

/// The bundled labeled corpus for measuring how well a model sorts mail into Flocks.
enum FlockEvalCorpus {
    static func bundled(_ bundle: Bundle = .main) -> [FlockEvalCase] {
        guard let url = bundle.url(forResource: "flock-eval-corpus", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let cases = try? JSONDecoder().decode([FlockEvalCase].self, from: data) else { return [] }
        return cases
    }
}

/// The outcome of running the corpus through a model — the "is it up to the task?" score.
struct FlockEvalResult: Sendable {
    struct Miss: Sendable { let expected: MailKind; let got: MailKind?; let subject: String }
    let total: Int
    let correct: Int
    let perKind: [MailKind: KindScore]              // recall per expected kind
    let misses: [Miss]

    struct KindScore: Sendable { var correct: Int; var total: Int }

    var accuracy: Double { total == 0 ? 0 : Double(correct) / Double(total) }
    func meetsBar(_ threshold: Double) -> Bool { accuracy >= threshold }

    /// A one-line verdict for a UI ("44/50 — good enough" / "struggles with receipts").
    func verdict(threshold: Double) -> String {
        let pct = Int((accuracy * 100).rounded())
        let weak = perKind.filter { $0.value.total > 0 && Double($0.value.correct) / Double($0.value.total) < 0.6 }
            .keys.map(\.title).sorted()
        if meetsBar(threshold) { return "\(correct)/\(total) correct (\(pct)%) — up to the task." }
        let trouble = weak.isEmpty ? "" : " Weak on: \(weak.joined(separator: ", "))."
        return "\(correct)/\(total) correct (\(pct)%) — below the \(Int(threshold*100))% bar.\(trouble)"
    }

    /// Full human-readable report (per-kind recall + every miss) — the test prints this.
    func report(threshold: Double) -> String {
        var s = "Flock accuracy: \(correct)/\(total) = \(Int((accuracy*100).rounded()))%"
        s += "  (bar \(Int(threshold*100))% → \(meetsBar(threshold) ? "PASS" : "FAIL"))\n"
        s += "Per kind (recall):\n"
        for k in MailKind.flocks {
            guard let pk = perKind[k], pk.total > 0 else { continue }
            s += "  \(k.title.padding(toLength: 13, withPad: " ", startingAt: 0)) \(pk.correct)/\(pk.total)\n"
        }
        if !misses.isEmpty {
            s += "Misses (expected → got):\n"
            for m in misses { s += "  [\(m.expected.rawValue) → \(m.got?.rawValue ?? "nil")]  \(m.subject)\n" }
        }
        return s
    }
}

/// A persistable projection of a `FlockEvalResult` for the in-app "Test my model"
/// self-test: the scorecard data plus WHEN it ran and against WHAT, so reopening
/// Settings shows the last run instead of a blank slate. Keyed by `MailKind.rawValue`
/// (a Codable-friendly key) rather than the enum itself.
struct FlockSelfTestRecord: Codable, Equatable, Sendable {
    struct Pair: Codable, Equatable, Sendable { var correct: Int; var total: Int }
    var date: Date
    var backend: String
    var total: Int
    var correct: Int
    var perKind: [String: Pair]

    var accuracy: Double { total == 0 ? 0 : Double(correct) / Double(total) }
    func meetsBar(_ threshold: Double) -> Bool { accuracy >= threshold }
    func score(for kind: MailKind) -> Pair? { perKind[kind.rawValue] }

    init(result: FlockEvalResult, backend: String, date: Date) {
        self.date = date
        self.backend = backend
        self.total = result.total
        self.correct = result.correct
        self.perKind = Dictionary(uniqueKeysWithValues:
            result.perKind.map { ($0.key.rawValue, Pair(correct: $0.value.correct, total: $0.value.total)) })
    }
}

/// Runs a labeled corpus through a classifier's live model and scores it — the shared
/// core behind both the `FlockClassificationEval` test and a future in-app model check.
/// Sequential on purpose: the on-device model serializes anyway, and a stable order keeps
/// the printed report legible.
enum FlockEvalRunner {
    /// `onProgress` (optional) is called on the main actor after each case with
    /// `(done, total)`, so an in-app self-test can show a live counter over the
    /// couple of minutes the run takes. The CLI eval passes nothing.
    static func run(_ cases: [FlockEvalCase], using classifier: LLMClassifier,
                    onProgress: (@MainActor (_ done: Int, _ total: Int) -> Void)? = nil) async -> FlockEvalResult {
        var correct = 0
        var perKind: [MailKind: FlockEvalResult.KindScore] = [:]
        var misses: [FlockEvalResult.Miss] = []
        for (i, c) in cases.enumerated() {
            guard let expected = c.expectedKind else { await onProgress?(i + 1, cases.count); continue }
            let got = await classifier.evaluateKind(from: c.from, subject: c.subject, body: c.body)
            var score = perKind[expected] ?? .init(correct: 0, total: 0)
            score.total += 1
            if got == expected { correct += 1; score.correct += 1 }
            else { misses.append(.init(expected: expected, got: got, subject: c.subject)) }
            perKind[expected] = score
            await onProgress?(i + 1, cases.count)
        }
        return FlockEvalResult(total: cases.count, correct: correct, perKind: perKind, misses: misses)
    }
}
