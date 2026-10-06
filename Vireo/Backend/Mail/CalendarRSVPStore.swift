import Foundation
import SwiftUI

/// Persisted record of the user's RSVP per invite, keyed by the invite's UID —
/// what lets the reader's invite bar show "Accepted ✓" when a message is
/// reopened (the sent iMIP reply itself lives in Sent, but re-deriving state
/// from it would be an interactive-lane query per open). Same shape as
/// `SubscriptionStore`: one small JSON dict in Application Support.
///
/// Entries are written OPTIMISTICALLY when the RSVP is queued (the bar flips
/// immediately) and cleared again if the held send is undone or fails — see
/// `AppState.rsvp`.
@MainActor
final class CalendarRSVPStore: ObservableObject {
    struct Entry: Codable, Hashable {
        var response: CalendarInvite.Response
        var date: Date
        /// The account address the reply was sent from.
        var account: String
    }

    @Published private(set) var responses: [String: Entry] = [:]

    /// Keep the store bounded: past the cap the oldest entries are dropped
    /// (an RSVP older than the ~500 most recent has no bar left to inform).
    static let entryCap = 512

    private var storeURL: URL {
        BundledTools.supportDirectory.appendingPathComponent("calendar-rsvps.json")
    }

    init() { load() }

    func response(forUID uid: String) -> CalendarInvite.Response? {
        responses[Self.key(uid)]?.response
    }

    func record(_ response: CalendarInvite.Response, uid: String, account: String) {
        guard !uid.isEmpty else { return }
        responses[Self.key(uid)] = Entry(response: response, date: Date(), account: account)
        if responses.count > Self.entryCap {
            let oldest = responses.sorted { $0.value.date < $1.value.date }
                .prefix(responses.count - Self.entryCap)
            for (key, _) in oldest { responses[key] = nil }
        }
        persist()
    }

    /// The queued reply was undone or failed — the bar honestly returns to unanswered.
    func clear(uid: String) {
        guard responses[Self.key(uid)] != nil else { return }
        responses[Self.key(uid)] = nil
        persist()
    }

    private static func key(_ uid: String) -> String { uid.lowercased() }

    // main-actor I/O: launch-only read of a small store, ordered behind pending writes.
    private func load() {
        guard let data = StoreWriter.shared.readSynchronously(storeURL) else { return }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        if let stored = try? dec.decode([String: Entry].self, from: data) { responses = stored }
    }

    private func persist() {
        StoreWriter.shared.write(responses, to: storeURL, iso8601Dates: true)   // off main, in order (#21)
    }
}
