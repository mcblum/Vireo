import Foundation
#if canImport(SwiftSoup)
import SwiftSoup
#endif

/// Finds an unsubscribe link inside an HTML message BODY — the fallback for
/// senders that offer one in the footer but ship no `List-Unsubscribe` header,
/// so those lists still land in the Subscriptions tab. Body links are only ever
/// opened in the browser (never silently POSTed): a scavenged link carries no
/// RFC 8058 one-click promise.
enum UnsubscribeLinkScanner {
    /// Best unsubscribe candidate in the HTML, or nil. An anchor whose visible
    /// TEXT says unsubscribe wins over one that only smells like it in the URL —
    /// "manage preferences" pages often share the same path vocabulary.
    static func scan(html: String) -> String? {
        #if canImport(SwiftSoup)
        guard let doc = try? SwiftSoup.parse(html),
              let anchors = try? doc.select("a[href]") else { return nil }
        var hrefOnlyMatch: String?
        for anchor in anchors {
            guard let href = try? anchor.attr("href"),
                  href.lowercased().hasPrefix("http") else { continue }
            let text = ((try? anchor.text()) ?? "").lowercased()
            if textMatches(text) { return href }
            if hrefOnlyMatch == nil, hrefMatches(href) { hrefOnlyMatch = href }
        }
        return hrefOnlyMatch
        #else
        return nil   // dev-run.sh builds lack SwiftSoup; the header path still works
        #endif
    }

    /// Anchor text that plainly offers to stop the mail.
    static func textMatches(_ lowercasedText: String) -> Bool {
        let phrases = ["unsubscribe", "opt out", "opt-out", "stop receiving"]
        return phrases.contains { lowercasedText.contains($0) }
    }

    /// URL that carries unsubscribe vocabulary (Mailchimp's list-manage included).
    static func hrefMatches(_ href: String) -> Bool {
        let lower = href.lowercased()
        let markers = ["unsubscribe", "unsub", "opt-out", "optout", "list-manage"]
        return markers.contains { lower.contains($0) }
    }
}
