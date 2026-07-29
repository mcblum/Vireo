import Foundation
import AppKit

/// Persists in-progress drafts to disk so they survive quit/crash and can be
/// restored on next launch. **Phase 1: local only** — one file per draft id under
/// Application Support/Vireo/Drafts. (Syncing drafts to the server's Drafts
/// mailbox is a later phase; the mbsync file-sync model needs dedup care first.)
struct DraftStore {
    private var dir: URL {
        let d = BundledTools.supportDirectory.appendingPathComponent("Drafts", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    private func url(_ id: UUID) -> URL { dir.appendingPathComponent("\(id.uuidString).json") }

    /// A serializable snapshot of a draft. The body round-trips as a KEYED
    /// ARCHIVE, not RTF: RTF silently drops custom attribute keys (pmBlock,
    /// pmListLevel, pmCode, inline images), so a draft restored from RTF lost
    /// its quote/code/list structure — a reply drafted overnight then sent went
    /// out with the quoted history flattened into the sender's own words.
    /// `bodyRTF` remains as a read-only fallback for drafts saved before this.
    private struct Record: Codable {
        let id: UUID
        var to: [EmailAddress]
        var cc: [EmailAddress]
        var bcc: [EmailAddress]?   // optional: drafts saved before Bcc existed
        var subject: String
        var fromAddress: String?
        var fromIdentity: String?   // optional: drafts saved before send-as identities
        var inReplyTo: String?
        var references: [String]
        var bodyRTF: Data?       // legacy (lossy) — read-only fallback
        var bodyArchive: Data?   // keyed archive — full editor fidelity
        /// A forward's carried original (optional: predates most drafts). The
        /// bytes ride the record — a restored forward must still send the real
        /// message, not a husk with dangling cid: references.
        var forwarded: ForwardedOriginal?
        /// The metadata band's "Keep Metadata" choice (optional: predates the
        /// band). A privacy choice that silently reverted on reopen would be
        /// worse than no choice at all.
        var preserveImageMetadata: Bool?
    }

    func save(_ draft: ComposeDraft) {
        let rec = Record(id: draft.id, to: draft.to, cc: draft.cc, bcc: draft.bcc,
                         subject: draft.subject,
                         fromAddress: draft.fromAddress, fromIdentity: draft.fromIdentity,
                         inReplyTo: draft.inReplyTo,
                         references: draft.references, bodyRTF: nil,
                         bodyArchive: Self.encodeBody(draft.body),
                         forwarded: draft.forwardedOriginal,
                         preserveImageMetadata: draft.preserveImageMetadata)
        if let data = try? JSONEncoder().encode(rec) {
            try? data.write(to: url(draft.id), options: .atomic)
        }
    }

    func delete(_ id: UUID) { try? FileManager.default.removeItem(at: url(id)) }

    /// Reconstruct every persisted draft (e.g. on launch).
    func loadAll() -> [ComposeDraft] {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil) else { return [] }
        return files.filter { $0.pathExtension == "json" }.compactMap { f in
            guard let data = try? Data(contentsOf: f),
                  let rec = try? JSONDecoder().decode(Record.self, from: data) else { return nil }
            let body = Self.decodeBody(archive: rec.bodyArchive, rtf: rec.bodyRTF)
                ?? NSAttributedString(string: "")
            let draft = ComposeDraft(id: rec.id, to: rec.to, cc: rec.cc, bcc: rec.bcc ?? [],
                                     subject: rec.subject,
                                     body: body, fromAddress: rec.fromAddress,
                                     fromIdentity: rec.fromIdentity,
                                     inReplyTo: rec.inReplyTo, references: rec.references)
            draft.forwardedOriginal = rec.forwarded
            draft.preserveImageMetadata = rec.preserveImageMetadata ?? false
            return draft
        }
    }

    // MARK: - Body codec (internal for tests)

    /// Keyed-archive the body. Not secure-coded: the archive holds our own
    /// attribute values (strings, numbers, PMInlineImage) in our own sandboxed
    /// file, and non-secure decoding is what lets arbitrary custom keys ride.
    static func encodeBody(_ body: NSAttributedString) -> Data? {
        try? NSKeyedArchiver.archivedData(withRootObject: body, requiringSecureCoding: false)
    }

    /// The archive when present (full fidelity), else legacy RTF (flattened).
    static func decodeBody(archive: Data?, rtf: Data?) -> NSAttributedString? {
        if let archive, let unarchiver = try? NSKeyedUnarchiver(forReadingFrom: archive) {
            unarchiver.requiresSecureCoding = false
            defer { unarchiver.finishDecoding() }
            if let s = unarchiver.decodeObject(forKey: NSKeyedArchiveRootObjectKey) as? NSAttributedString {
                return s
            }
        }
        if let rtf { return NSAttributedString(rtf: rtf, documentAttributes: nil) }
        return nil
    }
}
