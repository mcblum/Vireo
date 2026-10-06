import Foundation
import AppKit
import CryptoKit

/// Persists in-progress drafts to disk so they survive quit/crash and can be
/// restored on next launch. **Phase 1: local only** — one file per draft id under
/// Application Support/Vireo/Drafts. (Syncing drafts to the server's Drafts
/// mailbox is a later phase; the mbsync file-sync model needs dedup care first.)
///
/// **Off the main actor (GitLab #21).** `save`/`delete` capture a value
/// snapshot on the caller (main) and do the hashing, sidecar writes, JSON
/// encode and record write on `StoreWriter`'s serial queue — in order, so a
/// delete can never be overtaken by an earlier save. `exists`/`loadAll` first
/// let every enqueued write land, so they always see the latest save.
struct DraftStore {
    /// The drafts directory, NOT created — creation happens on the writer's
    /// queue (`write`) or behind the drain (`loadAll`), never as a side effect
    /// of computing a path on main.
    private var dir: URL {
        BundledTools.supportDirectory.appendingPathComponent("Drafts", isDirectory: true)
    }

    private static func url(_ id: UUID, in dir: URL) -> URL {
        dir.appendingPathComponent("\(id.uuidString).json")
    }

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
        /// Mailing-list chips (0.0.69; optional: predate the feature). Refs
        /// only — membership resolves at send, so a draft that waits days
        /// still expands against the roster of the day it fires.
        var toLists: [MailingListRef]?
        var ccLists: [MailingListRef]?
        var bccLists: [MailingListRef]?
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
        /// Send Later's fire date (0.0.55; optional: predates scheduling).
        /// A record with this set is a SCHEDULED send, not a pill draft —
        /// restoreDrafts routes it to ScheduledSendEngine, not the tray.
        var scheduledFor: Date?
        /// A parked scheduled-send failure (0.0.55). MUST persist: without it
        /// a relaunch forgot the park and launch catch-up auto-retried a send
        /// the user was explicitly told was waiting for a deliberate retry —
        /// the review find that closed the 3am-auto-resend hole.
        var sendFailure: String?
        /// HTML MODE's raw body (0.0.81; optional: predates the field, and nil
        /// on every ordinary draft). Plain text in the JSON rather than a
        /// sidecar: an HTML template is markup, not megabytes, and keeping it
        /// in the record means a designed draft restores in one read like any
        /// other. A record with this set reopens in the source/preview editor;
        /// `bodyArchive` still rides along untouched so clearing HTML mode
        /// returns the rich body the draft had.
        var htmlBody: String?
        /// Staged file attachments (0.0.55; optional: predates the field).
        /// Metadata only — bytes live as sidecar files (see `attachmentsDir`)
        /// so a 20 MB attachment doesn't ride every 2s-debounced JSON save.
        /// Before this field, attachments silently VANISHED from any draft
        /// that round-tripped a relaunch — fatal once drafts can wait days
        /// for a scheduled fire.
        var attachments: [AttachmentRecord]?
    }

    /// One staged attachment's metadata; `file` names its sidecar bytes.
    struct AttachmentRecord: Codable {
        var filename: String
        var mimeType: String
        var file: String
    }

    private static func attachmentsDir(_ id: UUID, in dir: URL) -> URL {
        dir.appendingPathComponent("\(id.uuidString)-attachments", isDirectory: true)
    }

    /// Snapshot the draft now, write it on the store writer's queue.
    /// `completion` (on main) gets whether the write actually succeeded —
    /// it drives `ComposeSaveStatusModel`, so the composer's "Saved to
    /// Drafts" caption is never a guess. Every other call site (minimize,
    /// pop-out, window-close, `saveAllDrafts`, …) fires-and-forgets.
    ///
    /// The body's keyed archive is still built here, on the caller: it reads
    /// the live attributed string (inline image attachments included), which
    /// belongs to the editor on main.
    func save(_ draft: ComposeDraft, completion: (@MainActor @Sendable (Bool) -> Void)? = nil) {
        let rec = Record(id: draft.id, to: draft.to, cc: draft.cc, bcc: draft.bcc,
                         toLists: draft.toLists.isEmpty ? nil : draft.toLists,
                         ccLists: draft.ccLists.isEmpty ? nil : draft.ccLists,
                         bccLists: draft.bccLists.isEmpty ? nil : draft.bccLists,
                         subject: draft.subject,
                         fromAddress: draft.fromAddress, fromIdentity: draft.fromIdentity,
                         inReplyTo: draft.inReplyTo,
                         references: draft.references, bodyRTF: nil,
                         bodyArchive: Self.encodeBody(draft.body),
                         forwarded: draft.forwardedOriginal,
                         preserveImageMetadata: draft.preserveImageMetadata,
                         scheduledFor: draft.scheduledAt,
                         sendFailure: draft.sendError,
                         htmlBody: draft.htmlBody,
                         attachments: nil)
        let attachments = draft.attachments
        let dir = self.dir
        StoreWriter.shared.perform {
            let ok = Self.write(rec, attachments: attachments, in: dir)
            if let completion { Task { @MainActor in completion(ok) } }
        }
    }

    /// The queue half of `save`: sidecars, then the record. Never on main.
    private static func write(_ record: Record, attachments: [ComposeAttachment], in dir: URL) -> Bool {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var rec = record
        rec.attachments = saveAttachmentSidecars(attachments, in: attachmentsDir(rec.id, in: dir))
        guard let data = try? JSONEncoder().encode(rec) else { return false }
        do {
            try data.write(to: url(rec.id, in: dir), options: .atomic)
            return true
        } catch {
            DebugLog.warn("drafts: save failed — \(error.localizedDescription)")
            return false
        }
    }

    /// Whether a saved snapshot already exists for `id` — used once, at
    /// composer appearance, to seed `ComposeSaveStatusModel` honestly for a
    /// resumed draft (a reopened pill, a synced-down server draft) instead of
    /// claiming "Not saved yet" for something that already has a copy.
    /// One stat, after every enqueued save/delete has landed.
    func exists(_ id: UUID) -> Bool {
        let path = Self.url(id, in: dir).path
        return StoreWriter.shared.readSynchronously { FileManager.default.fileExists(atPath: path) }
    }

    /// Write each staged attachment's bytes beside the record and prune
    /// sidecars for removed attachments. Sidecar names are CONTENT-ADDRESSED
    /// ("<sha256-16>-<filename>"): skip-if-exists is then provably safe (same
    /// name ⇒ same bytes), so the 2s autosave never rewrites megabytes per
    /// keystroke — and the index-renumber collision the review found (delete
    /// attachment 0, attachment 1 shifts onto its old sidecar name and keeps
    /// the OLD bytes) cannot exist: names never depend on position.
    private static func saveAttachmentSidecars(_ attachments: [ComposeAttachment],
                                               in adir: URL) -> [AttachmentRecord]? {
        let fm = FileManager.default
        guard !attachments.isEmpty else {
            try? fm.removeItem(at: adir)
            return nil
        }
        try? fm.createDirectory(at: adir, withIntermediateDirectories: true)
        var records: [AttachmentRecord] = []
        var kept = Set<String>()
        for att in attachments {
            let digest = SHA256.hash(data: att.data).prefix(8)
                .map { String(format: "%02x", $0) }.joined()
            let name = "\(digest)-\(att.filename.replacingOccurrences(of: "/", with: "_"))"
            let target = adir.appendingPathComponent(name)
            if !fm.fileExists(atPath: target.path) {
                try? att.data.write(to: target, options: .atomic)
            }
            records.append(AttachmentRecord(filename: att.filename, mimeType: att.mimeType, file: name))
            kept.insert(name)
        }
        if let stale = try? fm.contentsOfDirectory(at: adir, includingPropertiesForKeys: nil) {
            for f in stale where !kept.contains(f.lastPathComponent) {
                try? fm.removeItem(at: f)
            }
        }
        return records
    }

    /// Ordered behind every earlier save of the same draft (#21).
    func delete(_ id: UUID) {
        let record = Self.url(id, in: dir), sidecars = Self.attachmentsDir(id, in: dir)
        StoreWriter.shared.perform {
            try? FileManager.default.removeItem(at: record)
            try? FileManager.default.removeItem(at: sidecars)
        }
    }

    /// Reconstruct every persisted draft (e.g. on launch). Synchronous, after
    /// every enqueued save/delete has landed: launch restores pills from it,
    /// and MCP's draft listing reads it.
    func loadAll() -> [ComposeDraft] {
        StoreWriter.shared.drainSynchronously()
        let dir = self.dir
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
            draft.toLists = rec.toLists ?? []
            draft.ccLists = rec.ccLists ?? []
            draft.bccLists = rec.bccLists ?? []
            // init derived showCc/showBcc from the ADDRESS arrays only — a
            // restored list chip must reopen its field too.
            if !draft.ccLists.isEmpty { draft.showCc = true }
            if !draft.bccLists.isEmpty { draft.showBcc = true }
            draft.forwardedOriginal = rec.forwarded
            draft.preserveImageMetadata = rec.preserveImageMetadata ?? false
            draft.scheduledAt = rec.scheduledFor
            draft.sendError = rec.sendFailure
            draft.htmlBody = rec.htmlBody
            if let atts = rec.attachments {
                let adir = Self.attachmentsDir(rec.id, in: dir)
                // Zero-byte attachments are legal — only a MISSING sidecar
                // drops one, and a scheduled send with any sidecar missing is
                // PARKED (error set → the engine never fires it) rather than
                // silently sent stripped (review find).
                draft.attachments = atts.compactMap { a in
                    guard let bytes = try? Data(contentsOf: adir.appendingPathComponent(a.file))
                    else { return nil }
                    return ComposeAttachment(filename: a.filename, mimeType: a.mimeType, data: bytes)
                }
                if draft.attachments.count < atts.count, rec.scheduledFor != nil {
                    draft.sendError = "Some attachments couldn't be restored — review the draft before sending."
                }
            }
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
