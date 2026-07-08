import AppKit

/// A first-class email signature (Settings ▸ Signatures): a named rich body in
/// the compose editor's constrained attribute set. Accounts reference one by id
/// (`Account.signatureID`); several accounts can share a signature.
///
/// Persistence is split like drafts: config.json carries only the {id, name}
/// metadata (this type's Codable form), while the rich body lives as a
/// keyed-archive file per signature (`SignatureStore`) — RTF silently drops the
/// editor's custom attributes (pmBlock/pmListLevel/pmCode/pmInlineImage), so
/// the keyed archive is mandatory (the 0.0.15 draft-fidelity lesson).
struct Signature: Identifiable, Hashable {
    let id: UUID
    var name: String
    /// Rich body — NOT part of the Codable form. Loaded from `SignatureStore`
    /// after the metadata decodes; empty until then (tolerant of a missing file).
    var body: NSAttributedString = NSAttributedString()

    /// `base` if unused, else "base 2", "base 3", … — for New Signature and the
    /// legacy migration, so two signatures never share a name.
    static func uniqueName(_ base: String, existing: [String]) -> String {
        let taken = Set(existing)
        guard taken.contains(base) else { return base }
        var n = 2
        while taken.contains("\(base) \(n)") { n += 1 }
        return "\(base) \(n)"
    }

    /// Accounts with any reference to the deleted signature cleared (→ None) —
    /// deleting a signature must never leave dangling ids in config.json.
    static func clearingReferences(to id: UUID, in accounts: [Account]) -> [Account] {
        accounts.map { account in
            guard account.signatureID == id else { return account }
            var cleared = account
            cleared.signatureID = nil
            return cleared
        }
    }
}

extension Signature: Codable {
    // Only the metadata round-trips through config.json; the body is loaded
    // separately from its keyed-archive file.
    enum CodingKeys: String, CodingKey { case id, name }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        body = NSAttributedString()
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
    }
}

/// One-shot upgrade of the legacy per-account plain-text `signature` string
/// (never shipped in a release; dev configs only) into the signature library:
/// each non-blank string becomes a Signature named after its account, the
/// account gets its id, and the string is dropped. Pure input→output so tests
/// pin it; idempotent — migrated output migrates to itself unchanged.
enum SignatureMigration {
    struct Result {
        var accounts: [Account]
        var signatures: [Signature]
        /// The signatures this pass created (their bodies still need persisting).
        var created: [Signature]
        var changed: Bool
    }

    static func migrate(accounts: [Account], signatures: [Signature]) -> Result {
        var outAccounts: [Account] = []
        var outSignatures = signatures
        var created: [Signature] = []
        var changed = false

        for account in accounts {
            guard let legacy = account.legacySignature else {
                outAccounts.append(account)
                continue
            }
            changed = true   // the string must be dropped even when blank
            var migrated = account
            migrated.legacySignature = nil
            let trimmed = legacy.trimmingCharacters(in: .whitespacesAndNewlines)
            // Blank string → nothing to keep; an already-assigned id wins.
            if !trimmed.isEmpty, migrated.signatureID == nil {
                let base = migrated.displayName.trimmingCharacters(in: .whitespaces)
                let name = Signature.uniqueName(base.isEmpty ? migrated.address : base,
                                                existing: outSignatures.map(\.name))
                let signature = Signature(
                    id: UUID(), name: name,
                    body: NSAttributedString(string: trimmed,
                                             attributes: DraftBody.bodyAttributes))
                outSignatures.append(signature)
                created.append(signature)
                migrated.signatureID = signature.id
            }
            outAccounts.append(migrated)
        }
        return Result(accounts: outAccounts, signatures: outSignatures,
                      created: created, changed: changed)
    }
}
