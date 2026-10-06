import Foundation
import SwiftUI

/// One attempted abuse report, recorded exactly as it went — the honesty rule
/// `SubscriptionStore` established for unsubscribes (field incident 2026-07-18:
/// a failed hand-off displayed as success and the entry got forgotten). A
/// failure records the failure and claims nothing.
struct AbuseReport: Codable, Identifiable, Equatable {
    var id = UUID()
    var date: Date
    /// Sender address of the reported message, for the Settings list.
    var reportedSender: String
    var reportedSubject: String?
    /// Abuse desks the report was actually submitted to.
    var recipients: [String]
    /// SpamCop submit address, when that box was ticked.
    var spamCopAddress: String?
    /// Only the headers were attached (the message was over the size cap).
    var headersOnly: Bool = false
    /// Nil = every submission succeeded. Otherwise the first failure, verbatim.
    var error: String?
    var succeeded: Bool { error == nil }
}

/// Persisted log of abuse reports sent. Small and capped — this is an audit
/// trail the user can read, not a database.
@MainActor
final class AbuseReportStore: ObservableObject {

    /// Enough history to answer "did I already report this sender?" without
    /// growing without bound.
    static let cap = 100

    @Published private(set) var reports: [AbuseReport] = []
    private var storeURL: URL {
        BundledTools.supportDirectory.appendingPathComponent("abuse-reports.json")
    }

    init() { load() }

    /// Most recent first.
    var all: [AbuseReport] { reports.sorted { $0.date > $1.date } }

    /// Reports already sent about this sender — the sheet says so, so a user
    /// doesn't unknowingly file the same complaint twice.
    func reports(forSender address: String) -> [AbuseReport] {
        let key = address.lowercased()
        return all.filter { $0.reportedSender.lowercased() == key }
    }

    func record(_ report: AbuseReport) {
        reports = Array((reports + [report]).suffix(Self.cap))
        persist()
    }

    func clear() {
        reports = []
        persist()
    }

    // main-actor I/O: launch-only read of a small store, ordered behind pending writes.
    private func load() {
        guard let data = StoreWriter.shared.readSynchronously(storeURL) else { return }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        if let stored = try? dec.decode([AbuseReport].self, from: data) { reports = stored }
    }

    private func persist() {
        StoreWriter.shared.write(reports, to: storeURL, iso8601Dates: true)   // off main, in order (#21)
    }
}
