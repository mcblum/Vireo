import AppKit

/// Maps a draft *message* (the copy sitting in a Drafts folder — Vireo's own
/// server save synced back down, or one another client wrote) into an editable
/// `ComposeDraft`, so "I can see my draft in its thread" always has a road back
/// to the composer. Pure input→output so tests can pin the prefill mapping,
/// the Vireo-id round-trip, and the foreign-body fallback.
///
/// Fidelity note: Vireo serializes drafts to HTML on the way UP and has no
/// HTML→editor deserializer, so a body prefilled from a synced-down message
/// degrades to plain text. That is the *fallback* path — a draft with a live
/// compose session (open panel, pill, or window) or a local `DraftStore`
/// snapshot resumes at full fidelity via `AppState.editDraft`, which checks
/// those first.
enum DraftOpener {

    /// The `ComposeDraft` UUID embedded in a Vireo-authored draft's Message-ID —
    /// the inverse of `AppState.draftMessageID(for:)` ("draft-<uuid>@vireo.local").
    /// nil for drafts other clients wrote.
    static func draftUUID(fromMessageID mid: String) -> UUID? {
        let prefix = "draft-"
        let suffix = "@vireo.local"
        guard mid.hasPrefix(prefix), mid.hasSuffix(suffix) else { return nil }
        return UUID(uuidString: String(mid.dropFirst(prefix.count).dropLast(suffix.count)))
    }

    /// Build an editable draft from a draft message plus its raw headers (the
    /// fields notmuch's JSON omits: Bcc, In-Reply-To, References). A
    /// Vireo-authored draft keeps its embedded UUID, so re-saves and the
    /// send-time cleanup replace the SAME server copy (no duplicate drafts); a
    /// foreign draft gets a fresh id and carries the original's Message-ID as
    /// its `origin`, superseded on the first re-save and on send/discard.
    static func compose(from m: ParsedMessage,
                        headers: [String: String],
                        accounts: [Account],
                        accountMaildir: String?,
                        defaultAccount: Account?) -> ComposeDraft {
        let uuid = draftUUID(fromMessageID: m.id)
        let account = fromAccount(for: m, accounts: accounts,
                                  accountMaildir: accountMaildir,
                                  defaultAccount: defaultAccount)
        let references = messageIDList(headers["references"])
        let draft = ComposeDraft(
            id: uuid ?? UUID(),
            to: m.to,
            cc: m.cc,
            bcc: EmailAddress.parseList(headers["bcc"]),
            subject: m.subject,
            body: body(from: m),
            fromAddress: account?.address,
            // A draft written from a send-as identity resumes AS that
            // identity — the From header names it, keep it.
            fromIdentity: account?.identity(for: m.from.address)?.address,
            inReplyTo: messageIDList(headers["in-reply-to"]).first,
            references: references)
        if uuid == nil {
            draft.origin = ComposeDraft.Origin(messageID: m.id,
                                               accountAddress: account?.address)
        }
        return draft
    }

    /// The sending account for a resumed draft: the account whose Drafts folder
    /// holds the file, else the account matching the draft's From header (its
    /// own address or one of its send-as identities), else the default
    /// sending account.
    static func fromAccount(for m: ParsedMessage,
                            accounts: [Account],
                            accountMaildir: String?,
                            defaultAccount: Account?) -> Account? {
        if let maildir = accountMaildir,
           let byFolder = accounts.first(where: { $0.maildir == maildir }) { return byFolder }
        if let byFrom = accounts.first(where: { $0.sends(as: m.from.address) }) { return byFrom }
        return defaultAccount
    }

    /// The editor body for a resumed draft. HTML goes through the
    /// deserializer (0.0.39: full-fidelity resume for synced-down drafts —
    /// the serializer's own output round-trips exactly; foreign HTML maps
    /// into the nearest allowed constructs). Plain text — and the fallback
    /// when parsing yields nothing — carries the editor's own body
    /// attributes: a bare NSAttributedString renders default-BLACK ink,
    /// unreadable in dark mode.
    static func body(from m: ParsedMessage) -> NSAttributedString {
        if m.isHTML, let rich = RichTextDeserializer.attributedString(fromHTML: m.body) {
            return rich
        }
        let text = (m.isHTML ? HTMLSanitizer.plainText(from: m.body) : m.body)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return NSAttributedString(string: text, attributes: DraftBody.bodyAttributes)
    }

    /// Bare message-ids from an In-Reply-To / References header value:
    /// "<a@x> <b@y>" → ["a@x", "b@y"]. Internal whitespace is stripped the way
    /// notmuch normalizes ids (see `MaildirMessage.messageID(fromFile:)`).
    static func messageIDList(_ raw: String?) -> [String] {
        guard let raw else { return [] }
        var out: [String] = []
        var rest = Substring(raw)
        while let lt = rest.firstIndex(of: "<") {
            guard let gt = rest[lt...].firstIndex(of: ">") else { break }
            let id = rest[rest.index(after: lt)..<gt].filter { !$0.isWhitespace }
            if !id.isEmpty { out.append(String(id)) }
            rest = rest[rest.index(after: gt)...]
        }
        return out
    }
}
