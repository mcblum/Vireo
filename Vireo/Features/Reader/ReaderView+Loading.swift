import SwiftUI

extension ReaderView {
    /// Re-fetch the currently-open thread in place — used when a sync indexes new
    /// mail, so an in-progress conversation picks up replies live.
    func refreshOpenThread() async {
        guard let id = sourceID, !messages.isEmpty else { return }
        let others = messages.reversed().map(\.id).filter { $0 != id }
        switch await Self.openThreadRefresh(anchor: id, otherMembers: others,
                                            show: { try await state.notmuch.showThread(messageID: $0) }) {
        case .show(let thread):
            messages = await resolveEmbeddedMessages(resolveInlineImages(scopedToSolo(thread)))
        case .keep:
            // Tripwire: the purge/sync that broke the lookup reindexes and bumps
            // inboxVersion, which lands back here with a readable thread.
            DebugLog.warn("reader: open thread unreadable mid-refresh — kept on screen")
        case .vanished:
            guard sourceID == id else { return }   // selection moved during the lookups; don't dismiss the new one
            advancePastCurrent()
        }
    }

    /// What a refresh of the open thread found. Pure decision seam for tests.
    enum OpenThreadRefresh: Equatable { case show([ParsedMessage]), keep, vanished }

    /// Re-resolve the open thread: through its anchor first, then — the anchor
    /// id itself can vanish from the index (a discarded draft whose file was
    /// just purged anchors the thread when the list keyed the row on it;
    /// bailing there froze the ghost on screen, "Discard Draft does nothing",
    /// 2026-08-07) — through any other member of the displayed thread. Only a
    /// fully-vanished thread flows to the next conversation (the triage
    /// convention).
    ///
    /// "Vanished" must be PROVEN: every member answered, and answered empty.
    /// A lookup that throws proves nothing — sending a reply purges the
    /// draft's maildir file and then reindexes, and between those two steps
    /// `notmuch show` fails ("Error opening …: No such file") for EVERY member
    /// of the thread. Reading that as absence dismissed the whole conversation
    /// from the list the moment the reply went out (2026-10-04), so one
    /// unreadable member keeps the thread on screen instead.
    static func openThreadRefresh(anchor: String, otherMembers: [String],
                                  show: (String) async throws -> [ParsedMessage]) async -> OpenThreadRefresh {
        var unreadable = false
        for id in [anchor] + otherMembers {
            do {
                let thread = try await show(id)
                if !thread.isEmpty { return .show(thread) }
            } catch {
                unreadable = true
            }
        }
        return unreadable ? .keep : .vanished
    }

    /// Fetch the bytes of every image the reader will show: inline parts the
    /// HTML references via `cid:`, PLUS the unrendered set — orphan images
    /// (no Content-ID; the iPhone-photo shape) and cid images the body never
    /// cites — which ReaderHTML appends below the body, Apple Mail-style.
    /// Runs on the reader's own load (a user gesture). One summary log line
    /// per message with images: the line that answers "the image doesn't
    /// render" field reports (2026-08-03).
    private func resolveInlineImages(_ thread: [ParsedMessage]) async -> [ParsedMessage] {
        await ReaderHTML.resolvingInlineImages(thread, notmuch: state.notmuch)
    }

    /// Fetch + parse every `message/rfc822` (.eml) attachment so the reader
    /// can render it inline as a forward card (0.0.70 E5). Bytes ride the
    /// same notmuch part-fetch path as inline images (the reader's own load —
    /// a user gesture); the RFC822 parse itself is pure and runs right here,
    /// off the main actor, never touching notmuch. A part that fails to
    /// fetch or parse simply resolves to nothing — its attachment chip is
    /// the visible fallback.
    private func resolveEmbeddedMessages(_ thread: [ParsedMessage]) async -> [ParsedMessage] {
        var out = thread
        for i in out.indices {
            let m = out[i]
            guard !m.embeddedMessageParts.isEmpty, m.embeddedMessages.isEmpty else { continue }
            var resolved: [ParsedMessage.EmbeddedMessage] = []
            for part in m.embeddedMessageParts {
                guard let bytes = try? await state.notmuch.attachmentData(messageID: m.id,
                                                                          partID: part.partID),
                      !bytes.isEmpty,
                      let parsed = EmbeddedMessageParser.parse(bytes, partID: part.partID) else {
                    DebugLog.log("reader: rfc822 part \(part.partID) of \(m.id) unparseable — chip only")
                    continue
                }
                resolved.append(parsed)
            }
            out[i].embeddedMessages = resolved
            DebugLog.log("reader: rfc822 for \(m.id) — parts=\(m.embeddedMessageParts.count) resolved=\(resolved.count)")
        }
        return out
    }

    /// A standalone window opened on ONE message ("Open Message in New Window"
    /// with a conversation block selected) shows just that message; everything
    /// else gets the whole thread. Falls back to the full thread if the message
    /// vanished (e.g. a discarded draft) rather than going blank.
    private func scopedToSolo(_ thread: [ParsedMessage]) -> [ParsedMessage] {
        guard isWindow, soloMessage, let id = overrideMessageID else { return thread }
        let solo = thread.filter { $0.id == id }
        return solo.isEmpty ? thread : solo
    }

    func load() async {
        selectedInThread = nil   // a different thread is opening — drop the in-thread selection
        revealInThread = nil
        guard let id = sourceID else {
            DebugLog.log("reader: selection cleared (nil)")
            loadRemote = false
            messages = []
            loadedID = nil
            return
        }
        // Debounce: while the selection is still moving (held arrow keys, fast
        // triage), `.task(id:)` cancels this task as the selection changes — so the
        // sleep throws and we bail before doing any heavy work. The row highlight
        // updates instantly; only a *settled* selection actually loads. (Standalone
        // windows have a fixed message, so they skip the wait.)
        if !isWindow {
            do { try await Task.sleep(nanoseconds: 180_000_000) } catch { return }
            guard sourceID == id else { return }
        }
        DebugLog.log("reader: load thread for id=\(id)")
        let signpost = Signposts.begin("reader thread load")
        defer { Signposts.end(signpost) }
        loadFailed = false
        do {
            let thread = await resolveEmbeddedMessages(resolveInlineImages(scopedToSolo(try await loadThreadResilient(id))))
            // The awaits above can run for SECONDS on a stale-path reconcile; if the selection
            // moved meanwhile, don't clobber the reader (or mark the wrong thread read).
            guard sourceID == id else { return }
            guard let newest = thread.last else {   // empty even after reconcile — error, not a silent blank
                loadRemote = false
                messages = []; loadedID = nil; loadFailed = true; return
            }
            DebugLog.log("reader: thread OK \(thread.count) message(s), subject=\(newest.subject)")
            // Decide the view BEFORE anything renders — session memory (the
            // view you left this thread in) → saved sender rule (an explicit
            // rule or a remembered flip) → the carried mode → the setting,
            // whose Automatic default classifies the newest message's HTML
            // (ReaderModeResolver). One shot with the thread publish below;
            // seeding in two stages rendered the default and flipped a beat
            // later ("it shouldn't flash" — owner, 2026-07-29).
            let memory = state.readerViewMemory
            let session = memory.sessionChoice(forThread: id)
            let senderPref = memory.senderPref(for: newest.from.address)
            let carried: Mode? = didSeedMode && keepModeAcrossMessages ? mode : nil
            let setting = openSetting
            // The scan is cheap but runs off the main actor anyway — only
            // when its verdict actually decides.
            let kind: HTMLMailKind = ReaderModeResolver.needsClassification(
                sessionChoice: session, senderPref: senderPref, carriedMode: carried, setting: setting)
                ? await Task.detached(priority: .userInitiated) { HTMLMailKind.classify(newest) }.value
                : .designed
            guard sourceID == id else { return }
            let newMode = ReaderModeResolver.initialMode(sessionChoice: session, senderPref: senderPref,
                                                         carriedMode: carried, setting: setting,
                                                         kind: { kind })
            let newRemote = (session ?? senderPref)?.loadImages ?? false
            didSeedMode = true
            if mode != newMode { mode = newMode }
            if loadRemote != newRemote { loadRemote = newRemote }
            // Pre-build every message's HTML OFF the main actor before publishing
            // the thread: sanitize+linkify on a heavy marketing email blocks for
            // 100s of ms, and doing it during render made held-arrow navigation
            // stutter (2026-07-07). After this, the render path is cache hits.
            let reader = newMode == .reader, remote = newRemote
            let strip = reader   // quote collapse rides reader mode everywhere (0.0.70)
            // Pre-warm the variant the render path will ask for: the single
            // full-page view pre-expands a dominant quote (E3), conversation
            // blocks never do (0.0.73). A later sub-message focus rebuilds
            // its one message synchronously — acceptable, like a mode toggle.
            let preExpand = thread.count == 1
            let t0 = Date()
            await Task.detached(priority: .userInitiated) {
                for m in thread {
                    _ = ReaderHTML.built(m, reader: reader, stripQuotes: strip, loadRemote: remote,
                                         preExpandQuotes: preExpand)
                    _ = ReaderHTML.hasVisibleContent(m, stripQuotes: strip, loadRemote: remote)
                }
            }.value
            let buildMS = Int(Date().timeIntervalSince(t0) * 1000)
            if buildMS > 100 { DebugLog.info("reader: html build \(thread.count) message(s) took \(buildMS)ms (off-main)") }
            messages = thread
            loadedID = id   // the summary strip keys off the LOADED thread (see summaryStrip)
            if let active = activeMessage { state.noteSubscription(active) }   // harvest List-Unsubscribe
            // Drop a focus that belongs to a different thread (e.g. after switching).
            // Only the main reader owns the global focus; windows leave it alone.
            if !isWindow, let f = selection.focusedMessageID, !thread.contains(where: { $0.id == f }) {
                selection.focusedMessageID = nil
            }
            // A focus that arrived WITH the thread (a child row of a thread that
            // wasn't open yet): jump to it now that its block exists.
            if !isWindow, let f = selection.focusedMessageID, thread.count > 1 {
                selectedInThread = f
                revealInThread = ConversationReveal(messageID: f)
            }
            flagged = activeMessage.map(state.effectiveIsFlagged) ?? false
            unread = false                       // opening it marks the thread read
            state.optimisticallyRead.insert(id)  // clear the list dot NOW; notmuch commits below
            state.markThreadRead(messageID: newest.id)
        } catch {
            DebugLog.log("reader: thread load FAILED: \(error)")
            guard sourceID == id else { return }   // a newer selection is loading; don't flag the old one
            loadRemote = false
            messages = []
            loadedID = nil
            loadFailed = true                       // show a visible error + Retry, never a silent blank
        }
    }

    /// `showThread`, resilient to a stale index path. On the staleIndex signal (a message file
    /// was renamed/moved out from under notmuch), reconcile through the app's indexer — which
    /// detects the rename AND runs the refresh cascade, so nothing is silently dropped — then
    /// retry. If the file is truly gone, fall back to the partial thread (the messages notmuch
    /// could still read). Never blanks.
    private func loadThreadResilient(_ id: String) async throws -> [ParsedMessage] {
        do {
            return try await state.notmuch.showThread(messageID: id)
        } catch let NotmuchClient.ShowError.staleIndex(partial) {
            DebugLog.warn("reader: stale index path — reconciling and retrying")
            reconciling = true
            defer { reconciling = false }
            await state.reconcileIndex()
            guard sourceID == id else { throw CancellationError() }   // selection moved during the reconcile
            if let recovered = try? await state.notmuch.showThread(messageID: id), !recovered.isEmpty {
                return recovered
            }
            return partial   // file truly gone — render what we could read (may be empty → the error view)
        }
    }
}
