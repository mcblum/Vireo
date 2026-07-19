import AppKit
import UniformTypeIdentifiers

/// Drag-out payload for a received attachment: drop it on the Desktop, a Finder
/// folder, or another app to save a copy. The bytes are fetched only when the
/// drop lands (the destination redeems the file promise).
///
/// Exported as a real AppKit file promise (`AttachmentFilePromiseProvider`) —
/// NOT SwiftUI `.draggable`/`Transferable`. `FileRepresentation` exports
/// lazily, but a promise's *filename* must be known at drop time, before the
/// lazy export runs, and Transferable has no channel for it — so Finder fell
/// back to naming the drop after the content type (`public.data` → a file
/// literally named "data"). `NSFilePromiseProvider` has that channel
/// (`fileNameForType`), and promise-aware destinations dedup name collisions
/// themselves.
struct AttachmentDragItem {
    let filename: String
    let mimeType: String
    let fetch: @Sendable () async throws -> Data

    /// Best-guess concrete type: the filename extension wins (the most reliable
    /// signal in email — senders routinely declare application/octet-stream),
    /// then the declared MIME type, then generic data.
    var contentType: UTType {
        let ext = (filename as NSString).pathExtension
        if !ext.isEmpty, let t = UTType(filenameExtension: ext), t.isDeclared { return t }
        let bareMime = mimeType.split(separator: ";").first.map(String.init) ?? mimeType
        if let t = UTType(mimeType: bareMime.trimmingCharacters(in: .whitespaces)), t.isDeclared { return t }
        return .data
    }
}

/// The pasteboard writer for an attachment drag: a file promise typed by the
/// attachment's derived UTType, fulfilled with its exact (sanitized) filename.
final class AttachmentFilePromiseProvider: NSFilePromiseProvider {
    /// `NSFilePromiseProvider.delegate` is weak; the pasteboard retains the
    /// provider for as long as the promise can be redeemed (which can outlive
    /// the drag session), so the provider itself keeps the delegate alive.
    private var retainedDelegate: AttachmentPromiseDelegate?

    convenience init(item: AttachmentDragItem) {
        let promiseDelegate = AttachmentPromiseDelegate(item: item)
        self.init(fileType: item.contentType.identifier, delegate: promiseDelegate)
        retainedDelegate = promiseDelegate
    }
}

/// Fulfills the promise: names the file after the attachment (the name the
/// destination uses — Finder dedups collisions on its own), then fetches the
/// bytes and writes them straight to the URL the destination chose.
final class AttachmentPromiseDelegate: NSObject, NSFilePromiseProviderDelegate {
    private let item: AttachmentDragItem

    /// Promise callbacks arrive on this queue — fulfillment does notmuch/disk
    /// work and must never run on the main thread (the AppKit default).
    private static let workQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "vireo.attachment-promise"
        return q
    }()

    init(item: AttachmentDragItem) { self.item = item }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider,
                             fileNameForType fileType: String) -> String {
        AttachmentSanitizer.safeFilename(item.filename)
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider,
                             writePromiseTo url: URL,
                             completionHandler: @escaping (Error?) -> Void) {
        let fetch = item.fetch
        Task.detached {
            do {
                try (try await fetch()).write(to: url)
                completionHandler(nil)
            } catch {
                DebugLog.log("Attachment drag-out failed for \(url.lastPathComponent): \(error)",
                             level: .error)
                completionHandler(error)
            }
        }
    }

    func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue {
        Self.workQueue
    }
}

/// Attachment filenames come straight from untrusted MIME headers — strip
/// path separators and control characters, and refuse dot-only names.
enum AttachmentSanitizer {
    static func safeFilename(_ raw: String) -> String {
        let cleaned = String(raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let isDotsOnly = cleaned.allSatisfy { $0 == "." }
        return (cleaned.isEmpty || isDotsOnly) ? "attachment" : cleaned
    }
}
