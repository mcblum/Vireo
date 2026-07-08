import Foundation

/// Every workflow firing, durably (`workflow-activity.json`) — the same
/// auditability contract as the assistant's verdict log: if a robot touched
/// your mail, the receipt says which robot, which message, what it did, and
/// what failed. Viewer lives in Settings ▸ Workflows.
@MainActor
final class WorkflowActivityLog: ObservableObject {
    struct Entry: Codable, Identifiable {
        let id: UUID
        let date: Date
        let workflowID: UUID
        let workflowName: String
        let messageID: String
        let subject: String
        let from: String
        /// Human summaries of the actions that ran ("move to School", "webhook hooks.slack.com").
        let actions: [String]
        /// Actions that failed, with why ("webhook hooks.slack.com: timed out").
        let failures: [String]
        /// True when this firing came from an explicit "Apply to these N
        /// messages" retroactive run, not a live arrival.
        let retroactive: Bool

        enum CodingKeys: String, CodingKey {
            case id, date, workflowID, workflowName, messageID, subject, from, actions, failures, retroactive
        }
        init(id: UUID = UUID(), date: Date, workflowID: UUID, workflowName: String,
             messageID: String, subject: String, from: String,
             actions: [String], failures: [String], retroactive: Bool) {
            self.id = id
            self.date = date
            self.workflowID = workflowID
            self.workflowName = workflowName
            self.messageID = messageID
            self.subject = subject
            self.from = from
            self.actions = actions
            self.failures = failures
            self.retroactive = retroactive
        }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
            date = try c.decodeIfPresent(Date.self, forKey: .date) ?? .distantPast
            workflowID = try c.decodeIfPresent(UUID.self, forKey: .workflowID) ?? UUID()
            workflowName = try c.decodeIfPresent(String.self, forKey: .workflowName) ?? ""
            messageID = try c.decodeIfPresent(String.self, forKey: .messageID) ?? ""
            subject = try c.decodeIfPresent(String.self, forKey: .subject) ?? ""
            from = try c.decodeIfPresent(String.self, forKey: .from) ?? ""
            actions = try c.decodeIfPresent([String].self, forKey: .actions) ?? []
            failures = try c.decodeIfPresent([String].self, forKey: .failures) ?? []
            retroactive = try c.decodeIfPresent(Bool.self, forKey: .retroactive) ?? false
        }
    }

    /// Newest first. Capped — this is a receipt trail, not an archive.
    @Published private(set) var entries: [Entry] = []
    @Published private(set) var revision = 0

    static let entryLimit = 500

    private var storeURL: URL {
        BundledTools.supportDirectory.appendingPathComponent("workflow-activity.json")
    }

    init() { load() }

    func append(_ entry: Entry) {
        entries.insert(entry, at: 0)
        if entries.count > Self.entryLimit { entries.removeLast(entries.count - Self.entryLimit) }
        revision += 1
        persist()
    }

    /// A late outcome for an already-logged firing (webhook retries finish
    /// after the entry was written) — appended as its own receipt so the
    /// original record stays immutable.
    func appendFailure(workflowID: UUID, workflowName: String, messageID: String, note: String) {
        append(Entry(date: Date(), workflowID: workflowID, workflowName: workflowName,
                     messageID: messageID, subject: "", from: "",
                     actions: [], failures: [note], retroactive: false))
    }

    func count(for workflowID: UUID) -> Int {
        entries.lazy.filter { $0.workflowID == workflowID }.count
    }

    func recent(for workflowID: UUID, limit: Int = 20) -> [Entry] {
        Array(entries.lazy.filter { $0.workflowID == workflowID }.prefix(limit))
    }

    private func load() {
        guard let data = try? Data(contentsOf: storeURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        entries = (try? decoder.decode([Entry].self, from: data)) ?? []
    }

    private func persist() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(entries) else { return }
        try? data.write(to: storeURL, options: .atomic)
    }
}
