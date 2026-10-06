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
        /// Where the firing came from — `AppState.WorkflowRunOrigin` raw:
        /// "arrival" (a live index tick), "apply" (an explicit retroactive
        /// apply), "scheduled" (a timer run). Receipts written before 0.0.38
        /// carried `retroactive: Bool` instead — decoded into apply/arrival.
        let origin: String
        /// The engine run this firing belonged to — ties a batch of receipts
        /// (one apply/scheduled sweep) together and matches the undo group's
        /// `MailEventSource.workflow(runID:)`. nil on receipts written before
        /// it was recorded (0.0.38) — decoded tolerantly, rendered as absent.
        let runID: UUID?

        /// Anything that wasn't a live arrival — drives the batch badge in
        /// the Settings viewer.
        var isBatchRun: Bool { origin != AppState.WorkflowRunOrigin.arrival.rawValue }

        enum CodingKeys: String, CodingKey {
            case id, date, workflowID, workflowName, messageID, subject, from, actions, failures, retroactive, origin, runID
        }
        init(id: UUID = UUID(), date: Date, workflowID: UUID, workflowName: String,
             messageID: String, subject: String, from: String,
             actions: [String], failures: [String], origin: String = "arrival",
             runID: UUID? = nil) {
            self.id = id
            self.date = date
            self.workflowID = workflowID
            self.workflowName = workflowName
            self.messageID = messageID
            self.subject = subject
            self.from = from
            self.actions = actions
            self.failures = failures
            self.origin = origin
            self.runID = runID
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
            origin = try c.decodeIfPresent(String.self, forKey: .origin)
                ?? ((try c.decodeIfPresent(Bool.self, forKey: .retroactive) ?? false) ? "apply" : "arrival")
            runID = try c.decodeIfPresent(UUID.self, forKey: .runID)
        }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(id, forKey: .id)
            try c.encode(date, forKey: .date)
            try c.encode(workflowID, forKey: .workflowID)
            try c.encode(workflowName, forKey: .workflowName)
            try c.encode(messageID, forKey: .messageID)
            try c.encode(subject, forKey: .subject)
            try c.encode(from, forKey: .from)
            try c.encode(actions, forKey: .actions)
            try c.encode(failures, forKey: .failures)
            try c.encode(origin, forKey: .origin)
            try c.encodeIfPresent(runID, forKey: .runID)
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
                     actions: [], failures: [note]))
    }

    func count(for workflowID: UUID) -> Int {
        entries.lazy.filter { $0.workflowID == workflowID }.count
    }

    func recent(for workflowID: UUID, limit: Int = 20) -> [Entry] {
        Array(entries.lazy.filter { $0.workflowID == workflowID }.prefix(limit))
    }

    // main-actor I/O: launch-only read of a small store, ordered behind pending writes.
    private func load() {
        guard let data = StoreWriter.shared.readSynchronously(storeURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        entries = (try? decoder.decode([Entry].self, from: data)) ?? []
    }

    private func persist() {
        StoreWriter.shared.write(entries, to: storeURL, iso8601Dates: true)   // off main, in order (#21)
    }
}
