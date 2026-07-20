import Foundation

/// Append-only, persistent audit of EVERY LLM call — the request we sent and the raw
/// response we got back. Distinct from `LLMActivityLog`, which keeps only the *latest*
/// verdict per message and so can't reveal a message that was sent to the model several
/// times. This is the "exactly how many calls, and what came back" record: one JSON
/// object per line (JSONL) under Application Support, never auto-cleared.
///
/// Path: `~/Library/Application Support/Vireo/llm-calls.jsonl`
enum LLMCallLog {
    static var url: URL { BundledTools.supportDirectory.appendingPathComponent("llm-calls.jsonl") }
    private static let queue = DispatchQueue(label: "io.nationalmachine.vireo.llm-call-log")

    struct Entry: Codable {
        let date: Date
        let model: String
        /// Which engine served the call — "Apple Intelligence" or the API
        /// endpoint's host. Optional: entries predating the field decode fine.
        var service: String? = nil
        let messageID: String?
        let from: String
        let subject: String
        let latencyMs: Int
        let verdict: String      // "spam" | "ham" | "abstain" (model declined the content) | "metadata" | "summary" | "error"
        let request: String      // the user content sent to the model
        let response: String     // the raw model response (or the error description)
    }

    /// Append one call. Off the caller's thread; control-chars in request/response are
    /// JSON-escaped by the encoder, so every entry stays a single physical line.
    static func record(_ entry: Entry) {
        queue.async {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.withoutEscapingSlashes]
            guard var data = try? encoder.encode(entry) else { return }
            data.append(0x0A)   // newline terminator
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                handle.seekToEndOfFile()
                handle.write(data)
            } else {
                try? data.write(to: url, options: .atomic)   // first write creates the file
            }
        }
    }
}
