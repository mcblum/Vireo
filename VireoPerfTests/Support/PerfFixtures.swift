import Foundation
@testable import Vireo

/// Synthetic data at the maintainer's scale (#16). Deterministic — no RNG —
/// so a run on any machine builds byte-identical inputs, and nothing here
/// reads real mail, config or contacts.
enum PerfScale {
    static let messages = 90_000
    static let threads = 88_000
    static let accounts = 24
    static let contacts = 30_000
    static let visibleRows = 2_000
    static let expandedThreads = 20
    static let childrenPerExpanded = 6
    static let conversationLength = 20
}

enum PerfFixtures {
    static let epoch = Date(timeIntervalSince1970: 1_780_000_000)

    private static let first = ["Pete", "Ana", "Marsha", "Kess", "Jonah", "Priya", "Lars", "Mei",
                                "Omar", "Ruth", "Tomasz", "Ines", "Kofi", "Hana", "Diego", "Sven"]
    private static let last = ["Morrow", "Blum", "Okafor", "Lindqvist", "Tanaka", "Reyes", "Novak",
                               "Haddad", "Fischer", "Moreau", "Kowalski", "Silva", "Byrne", "Ito"]
    private static let domains = ["gmail.example", "fastmail.example", "work.example", "school.example",
                                  "shop.example", "news.example", "bank.example", "club.example"]

    /// The 24 configured accounts (`acctNN`), each with an INBOX on disk
    /// once `makeMaildirs` runs.
    static let accounts: [Account] = (0..<PerfScale.accounts).map { i in
        let address = String(format: "me%02d@%@", i, domains[i % domains.count])
        return Account(displayName: "Account \(i)", address: address, username: address,
                       server: "S", maildir: String(format: "acct%02d", i), keychainService: "k")
    }

    /// 17 user labels spread over the accounts (the maintainer's count).
    static let labels: [MailFolder] = (0..<17).map { i in
        MailFolder.classify(accountMaildir: accounts[i % accounts.count].maildir,
                            relativePath: ["Receipts", "Travel", "Kids", "Taxes", "Projects"][i % 5]
                                + (i >= 5 ? "-\(i)" : ""))
    }

    static func threadID(_ i: Int) -> String { String(format: "%016x", 0x5eed_0000_0000 + i) }

    /// Thread ids per account (`path:acctNN/**`): 88k threads round-robined.
    static func threadsByAccount() -> [String: [String]] {
        var out: [String: [String]] = [:]
        for i in 0..<PerfScale.threads {
            out[accounts[i % accounts.count].maildir, default: []].append(threadID(i))
        }
        return out
    }

    /// Thread ids per label: each label holds a strided ~4% slice of its account.
    static func threadsByLabel() -> [String: [String]] {
        var out: [String: [String]] = [:]
        for (n, label) in labels.enumerated() {
            out[label.notmuchPath] = stride(from: n, to: PerfScale.threads, by: 25).map(threadID)
        }
        return out
    }

    static func person(_ i: Int) -> EmailAddress {
        let f = first[i % first.count], l = last[(i / first.count) % last.count]
        return EmailAddress(name: "\(f) \(l)",
                            address: "\(f.lowercased()).\(l.lowercased())\(i)@\(domains[i % domains.count])")
    }

    /// The whole-store `notmuch address` answer: 30k distinct people, plus a
    /// bare-address sighting for every tenth (the name-repair path in harvest).
    static func addressPass() -> [EmailAddress] {
        var out: [EmailAddress] = []
        out.reserveCapacity(PerfScale.contacts + PerfScale.contacts / 10)
        for i in 0..<PerfScale.contacts {
            let p = person(i)
            if i % 10 == 0 { out.append(EmailAddress(name: nil, address: p.address)) }
            out.append(p)
        }
        return out
    }

    /// "How often you wrote to them": every 15th person is a correspondent.
    static func timesEmailed() -> [String: Int] {
        var out: [String: Int] = [:]
        for i in stride(from: 0, to: PerfScale.contacts, by: 15) { out[person(i).address.lowercased()] = 1 + i % 40 }
        return out
    }

    /// The visible list: 2,000 thread rows, newest first, a quarter unread.
    static func rows(count: Int = PerfScale.visibleRows) -> [ThreadSummary] {
        (0..<count).map { i in
            let p = person(i)
            var tags = ["inbox"]
            if i % 4 == 0 { tags.append("unread") }
            if i % 9 == 0 { tags.append("attachment") }
            return ThreadSummary(threadID: threadID(i), topMessageID: "row-\(i)@perf.example",
                                 authors: p.name ?? p.address, subject: "Subject line number \(i) about things",
                                 date: epoch.addingTimeInterval(-Double(i) * 600), dateRelative: "",
                                 tags: tags, matched: 1 + i % 3, total: 1 + i % 7)
        }
    }

    static func parsedMessage(id: String, thread: Int, index: Int, html: Bool) -> ParsedMessage {
        let from = person(thread + index)
        return ParsedMessage(id: id, from: from, to: [person(thread + index + 1)], cc: [],
                             subject: "Re: Subject line number \(thread)",
                             date: epoch.addingTimeInterval(Double(index) * 60), tags: [],
                             body: html ? marketingHTML(seed: index) : plainBody(seed: index), isHTML: html)
    }

    static func plainBody(seed: Int) -> String {
        let own = (0..<12).map { "Line \($0) of the reply, seed \(seed), with a few more words." }
        let quote = (0..<30).map { "> quoted history line \($0)" }
        return (own + ["", "On Mon, 1 Jan 2026, Someone <s@x.example> wrote:"] + quote).joined(separator: "\n")
    }

    /// A ~30 KB designed-newsletter body: nested tables, inline styles,
    /// tracked links, images and a quoted tail — the shape that made
    /// sanitize + linkify expensive on the main thread (2026-07-07).
    static func marketingHTML(seed: Int) -> String {
        var cells = ""
        for r in 0..<40 {
            cells += """
            <tr><td style="padding:8px;font-family:Helvetica,Arial;color:#333">
              <table width="100%"><tr>
                <td><img src="https://cdn.shop.example/img/\(seed)-\(r).png" width="120" height="80" alt="item \(r)"></td>
                <td><a href="https://track.shop.example/c?u=\(seed)&r=\(r)">Product \(r) — now 20% off</a>
                    <p style="margin:0">Visit https://shop.example/p/\(r) or write sales@shop.example.</p></td>
              </tr></table>
            </td></tr>
            """
        }
        return """
        <!DOCTYPE html><html><head><style>.x{color:red}</style></head><body>
        <table width="600" align="center" style="background:#fff">\(cells)</table>
        <div class="gmail_quote"><blockquote>Earlier message \(seed)</blockquote></div>
        </body></html>
        """
    }
}
