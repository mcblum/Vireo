import Foundation
import SwiftUI

/// Persistent first-characters-of-body store for the list's preview line
/// (Appearance ▸ "First characters of the message").
///
/// Message bodies are immutable, so each snippet is computed ONCE and kept
/// forever: visible rows ask for what they're missing, misses are fetched in
/// batches off the background lane (one `notmuch show` filename lookup per 200
/// ids + a 48KB head-read per file), and every hit after that is a dictionary
/// lookup. A fixed 400-character snippet is stored — display truncates to the
/// user's preview-length setting, so changing that setting never invalidates
/// the store. The reader backfills snippets for free when a message is opened.
@MainActor
final class SnippetStore: ObservableObject {
    /// Stored length — the settings maximum, truncated at display time.
    static let storedLength = 400

    /// Bumps when new snippets land so the list refreshes its badge map.
    @Published private(set) var revision = 0

    private var cache: [String: String] = [:]
    private var inFlight = Set<String>()
    private var fetchTask: Task<Void, Never>?
    private var persistTask: Task<Void, Never>?
    private let notmuch: NotmuchClient

    private var storeURL: URL {
        BundledTools.supportDirectory.appendingPathComponent("snippets.json")
    }

    init(notmuch: NotmuchClient) {
        self.notmuch = notmuch
        if let data = try? Data(contentsOf: storeURL),
           let stored = try? JSONDecoder().decode([String: String].self, from: data) {
            // Self-heal: before 0.0.62 the note() backfill stored HTML bodies
            // RAW, and write-once made the damage permanent ("<!DOCTYPE html>…"
            // as a draft's preview line — owner screenshot 2026-08-07).
            // Dropping the poisoned entries lets the fetch path rebuild them.
            cache = Self.healed(stored)
            if cache.count != stored.count { schedulePersist() }
        }
    }

    /// Entries that are recognizably raw markup, removed. Deliberately
    /// narrow — a plain-text snippet legitimately starting with "<3" must
    /// survive; whole-document markers can only come from an unflattened
    /// HTML body. Pure so tests pin it.
    nonisolated static func healed(_ stored: [String: String]) -> [String: String] {
        stored.filter {
            !($0.value.localizedCaseInsensitiveContains("<!doctype")
              || $0.value.localizedCaseInsensitiveContains("<html")
              || $0.value.localizedCaseInsensitiveContains("<blockquote"))
        }
    }

    func snippet(for mid: String) -> String? { cache[mid] }

    /// Write-once backfill from a path that already has the body in hand (the
    /// reader, thread previews) — no fetch ever needed for mail you've opened.
    /// HTML bodies are flattened OFF-MAIN before storing: this path used to
    /// trust its caller and stored raw markup verbatim, which put
    /// "<!DOCTYPE html>…" in a fresh draft's preview line whenever the
    /// expansion backfill won the race against the tag-stripping fetch path.
    func note(messageID mid: String, body: String, isHTML: Bool) {
        guard cache[mid] == nil, !inFlight.contains(mid) else { return }
        guard isHTML else {
            cache[mid] = Self.clean(body)
            schedulePersist()
            return
        }
        inFlight.insert(mid)
        Task { [weak self] in
            let flat = await Task.detached(priority: .utility) {
                HTMLSanitizer.plainText(from: body)
            }.value
            guard let self else { return }
            self.inFlight.remove(mid)
            guard self.cache[mid] == nil else { return }
            self.cache[mid] = Self.clean(flat)
            self.revision += 1   // async land — rows re-render with the clean text
            self.schedulePersist()
        }
    }

    /// Ask for snippets the view is missing. Ids already stored or in flight
    /// are ignored; the rest fetch in one debounced background pass, then
    /// `revision` bumps so rows re-render. Safe to call on every rebuild.
    func request(_ mids: [String]) {
        let missing = mids.filter { cache[$0] == nil && !inFlight.contains($0) }
        guard !missing.isEmpty else { return }
        inFlight.formUnion(missing)
        let batch = missing
        fetchTask = Task { [weak self] in
            // Coalesce a burst of rebuilds into one pass.
            try? await Task.sleep(for: .milliseconds(150))
            guard let self, !Task.isCancelled else { return }
            let pairs = (try? await self.notmuch.firstFiles(forMessageIDs: batch,
                                                            lane: .background)) ?? []
            // The head-reads happen OFF the main actor — this store is
            // main-actor-bound, and 2000 small file reads in its own context
            // would stall the UI (the interactive-lane lesson, again).
            let found = await Task.detached(priority: .utility) {
                var out: [String: String] = [:]
                for (mid, file) in pairs {
                    out[mid] = Self.clean(LLMClassifier.extract(file)?.snippet ?? "")
                }
                return out
            }.value
            self.inFlight.subtract(batch)
            guard !found.isEmpty else { return }
            self.cache.merge(found) { old, _ in old }   // write-once
            self.revision += 1
            self.schedulePersist()
        }
    }

    nonisolated private static func clean(_ body: String) -> String {
        String(body.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                   .trimmingCharacters(in: .whitespacesAndNewlines)
                   .prefix(storedLength))
    }

    /// Debounced full rewrite — the store is small (a few hundred bytes per
    /// viewed message) and append-heavy, so a whole-file write every couple of
    /// seconds of activity is the simple correct thing.
    private func schedulePersist() {
        persistTask?.cancel()
        persistTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self, !Task.isCancelled else { return }
            if let data = try? JSONEncoder().encode(self.cache) {
                try? data.write(to: self.storeURL, options: .atomic)
            }
        }
    }
}
