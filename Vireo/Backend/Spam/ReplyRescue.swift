import Foundation

/// "A reply into your own conversation is never hidden as spam" (owner ruling
/// 2026-10-02). Field case: a correspondent's reply to mail the maintainer had
/// sent that morning scored 5.1/5.0 at the server (SPF fail on the sender's
/// domain), was filed into Spam by Mail-in-a-Box, mirrored to `spam` by
/// SpamPipeline — and so never appeared in the inbox nor dated its thread.
///
/// The rule: an incoming message whose `In-Reply-To`/`References` names a
/// message-id that the store holds IN A SENT-ROLE FOLDER is a reply to mail the
/// user sent. When the server (or Vireo's own definitive pipeline) calls such a
/// message spam, it is NOT filed: it goes to the inbox carrying the existing
/// `suspected-spam` marker — the row's chip and the reader banner that already
/// ask "Mark as Spam / Not Spam" — plus `server-spam` provenance, so the
/// wording says the SERVER flagged it. It never silently becomes ham.
///
/// Guards:
/// - The referenced id must EXIST in the store and be located in a Sent folder.
///   A forged `In-Reply-To` pointing at nothing (or at an id we never sent)
///   does not qualify — only someone who received the user's mail knows those
///   ids. Inbox-only references are deliberately NOT accepted: a campaign
///   threading follow-ups onto its own earlier message (one that slipped into
///   the inbox) would otherwise rescue itself.
/// - One decision per message: candidates are junk-folder mail not yet
///   `spam-checked`; the rescue stamps `spam-checked`, so a later Mark as Spam
///   is never second-guessed.
///
/// All notmuch calls ride the background lane (no user gesture).
@MainActor
struct ReplyRescue {

    /// Provenance marker: the server filed this into Spam; Vireo pulled it back
    /// because it replies to mail the user sent. Lives alongside
    /// `suspected-spam` and is cleared with it by Mark as Spam / Not Spam.
    nonisolated static let serverSpamTag = "server-spam"

    /// The tag plan for a rescued SERVER filing: back in the inbox, visibly
    /// flagged, checked (the classifiers leave it alone), nothing owed toward
    /// Spam, and the move back to INBOX owed (`rescue-routing`, which is what
    /// makes the mirror leave it alone while its file is still in Spam).
    nonisolated static let tagPlan =
        (add: ["inbox", "suspected-spam", "spam-checked", serverSpamTag, SpamPipeline.rescueRoutingTag],
         remove: ["spam", "spam-routing"])

    /// Bound per pass — new junk arrivals are few; a backlog drains over passes.
    nonisolated static let perPassLimit = 200
    /// References chains can be long; the newest ancestors sit at the end and
    /// In-Reply-To names the direct parent, which is what matters.
    nonisolated static let maxReferencesPerMessage = 20

    let notmuch: NotmuchClient

    // MARK: - Pure pins

    /// Message-ids a message replies to: In-Reply-To first, then the newest
    /// `maxReferencesPerMessage` References entries; de-duplicated, normalized
    /// the way notmuch indexes ids.
    nonisolated static func referencedIDs(headers: [String: String]) -> [String] {
        let parent = DraftOpener.messageIDList(headers["in-reply-to"])
        let refs = DraftOpener.messageIDList(headers["references"]).suffix(maxReferencesPerMessage)
        var seen = Set<String>()
        return (parent + refs)
            .map(MaildirMessage.normalizedNotmuchID)
            .filter { seen.insert($0).inserted }
    }

    /// Junk-folder messages the server mirror has not decided yet. Names
    /// `tag:spam` so a message an earlier, interrupted pass already tagged is
    /// still visible to this query.
    nonisolated static func candidateSelector(junkPaths: [String]) -> String? {
        guard !junkPaths.isEmpty else { return nil }
        let junk = junkPaths.map { "folder:\"\($0)\"" }.joined(separator: " or ")
        return "(\(junk)) and not tag:spam-checked and (tag:spam or not tag:spam)"
    }

    /// Which of `ids` the store holds in a Sent-role folder. Exclusions lifted:
    /// a sent message later trashed or junk-tagged was still sent.
    nonisolated static func sentSelector(ids: [String], sentPaths: [String]) -> String? {
        guard !ids.isEmpty, !sentPaths.isEmpty else { return nil }
        let idClause = ids.map(NotmuchClient.idTerm).joined(separator: " or ")
        let sent = sentPaths.map { "folder:\"\($0)\"" }.joined(separator: " or ")
        return "(\(idClause)) and (\(sent)) and (tag:spam or not tag:spam) and (tag:deleted or not tag:deleted)"
    }

    // MARK: - The pass

    /// Of `files`, those whose message replies to a message the user sent.
    /// `readHeaders` is the header-read seam (tests pass the real reader too).
    func repliesToSent(_ files: [String], sentPaths: [String],
                       readHeaders: (String) -> [String: String]? = MaildirMessage.rawHeaders) async -> [String] {
        guard !sentPaths.isEmpty else { return [] }
        var refsByFile: [String: [String]] = [:]
        for f in files {
            let refs = Self.referencedIDs(headers: readHeaders(f) ?? [:])
            if !refs.isEmpty { refsByFile[f] = refs }
        }
        let all = Array(Set(refsByFile.values.flatMap { $0 })).sorted()
        var sentIDs = Set<String>()
        for start in stride(from: 0, to: all.count, by: 100) {
            let chunk = Array(all[start..<min(start + 100, all.count)])
            guard let sel = Self.sentSelector(ids: chunk, sentPaths: sentPaths) else { continue }
            do { sentIDs.formUnion(try await notmuch.messageIDs(matching: sel, lane: .background)) }
            catch { DebugLog.log("spam: reply-rescue sent lookup FAILED: \(error)") }
        }
        return files.filter { f in refsByFile[f]?.contains(where: sentIDs.contains) ?? false }
    }

    /// Run BEFORE the server-spam mirror: find fresh junk-folder replies to the
    /// user's own mail, tag them per `tagPlan` (so the mirror — which skips
    /// `spam-checked` — never files them), and return their junk-folder files
    /// so the caller can enqueue the physical move back to INBOX.
    func rescueServerFiled(junkPaths: [String], sentPaths: [String]) async -> [String] {
        guard let selector = Self.candidateSelector(junkPaths: junkPaths), !sentPaths.isEmpty else { return [] }
        let candidates = (try? await notmuch.files(matching: selector, lane: .background)) ?? []
        let junkFiles = MaildirMessage.junkFolderFiles(Array(candidates.prefix(Self.perPassLimit)),
                                                       junkPaths: junkPaths)
        let replies = await repliesToSent(junkFiles, sentPaths: sentPaths)
        let ids = Array(Set(replies.compactMap(MaildirMessage.messageID(fromFile:)))).sorted()
        guard !ids.isEmpty else { return [] }
        for start in stride(from: 0, to: ids.count, by: 200) {
            let chunk = Array(ids[start..<min(start + 200, ids.count)])
            do {
                try await notmuch.tag(add: Self.tagPlan.add, remove: Self.tagPlan.remove,
                                      matching: "\(AppState.idSelector(chunk)) and (tag:spam or not tag:spam)",
                                      lane: .background)
            } catch {
                DebugLog.log("spam: reply-rescue tag write FAILED: \(error)")
                return []   // untagged → don't move; the next pass retries (still unchecked)
            }
        }
        DebugLog.log("spam: rescued \(ids.count) server-filed repl\(ids.count == 1 ? "y" : "ies") to sent mail → inbox (marked)")
        return replies
    }
}

/// Wording for the suspected-spam marker, by provenance — the row chip and the
/// reader banner share it so they can't disagree.
enum SuspectedSpamWording {
    static func chip(serverFlagged: Bool) -> String { serverFlagged ? "Server: spam?" : "Spam?" }

    static func chipHelp(serverFlagged: Bool) -> String {
        serverFlagged
            ? "Your mail server flagged this as spam, but it replies to mail you sent, so Vireo kept it in your inbox. Mark as Spam files it, Not Spam clears the flag."
            : "Vireo thinks this might be spam. It stays in your inbox until you decide — Mark as Spam files it, Not Spam clears the flag."
    }

    static func bannerTitle(serverFlagged: Bool) -> String {
        serverFlagged ? "Your mail server flagged this as spam" : "Vireo thinks this might be spam"
    }

    static func bannerDetail(serverFlagged: Bool) -> String {
        serverFlagged
            ? "It replies to mail you sent, so Vireo kept it in your inbox until you decide."
            : "It stays in your inbox until you decide \u{2014} your mail server hasn\u{2019}t flagged it."
    }
}
