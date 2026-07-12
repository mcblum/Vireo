import Foundation

/// Loads a message's maildir file verbatim for "View Raw Source" — headers, body,
/// and MIME structure exactly as stored, no parsing. That's the point: nothing is
/// decoded beyond turning bytes into displayable text.
enum RawMessageSource {
    /// Bytes past this are dropped. A raw view exists to show headers and MIME
    /// structure at a glance, not to hand a multi-hundred-MB attachment-laden file
    /// to a text view — a few MB covers every header and the whole body of
    /// ordinary mail with room to spare.
    static let defaultCap = 4 * 1024 * 1024   // 4 MB

    struct Content: Equatable {
        let text: String
        /// True when the file was longer than `cap` and `text` stops short of the end.
        let isTruncated: Bool
        /// The file's full size in bytes, even when truncated.
        let byteCount: Int
    }

    /// Reads `path` up to `cap` bytes and lossy-decodes it as UTF-8 (invalid
    /// sequences become U+FFFD rather than failing the whole read — raw mail
    /// files are not guaranteed valid UTF-8). nil only when the file can't be
    /// opened at all (missing/permission).
    static func load(path: String, cap: Int = defaultCap) -> Content? {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size]) as? Int,
              let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        let readLength = min(size, cap)
        let data = (try? handle.read(upToCount: readLength)) ?? Data()
        return Content(text: String(decoding: data, as: UTF8.self),
                       isTruncated: size > cap, byteCount: size)
    }
}
