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
        return HTMLGate.locked {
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
        }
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

/// A confirm form found on a FETCHED unsubscribe page — simple enough to submit
/// on the user's behalf (the sheet's "Confirm for Me"): exactly one candidate
/// form, no empty visible inputs a human would have to fill. Submitting it is
/// morally the RFC 8058 one-click — a single well-defined submission with the
/// page's own fields — not crawling; anything fancier (JS-driven submits,
/// CAPTCHAs, choice forms) stays a human's job.
struct UnsubscribeForm: Equatable {
    struct Field: Equatable { var name: String; var value: String }

    var action: URL
    var method: String          // "GET" or "POST"
    var fields: [Field]
    /// The submit control's visible label — shown in the sheet ("The page has
    /// a “Confirm Unsubscribe” button").
    var submitLabel: String

    /// application/x-www-form-urlencoded serialization. Pure (tests pin it).
    var encodedFields: String {
        fields.map { "\(Self.formEncoded($0.name))=\(Self.formEncoded($0.value))" }
            .joined(separator: "&")
    }

    /// For a GET form: the action with the fields appended to its query.
    var getURL: URL {
        guard !fields.isEmpty,
              var comps = URLComponents(url: action, resolvingAgainstBaseURL: false) else { return action }
        let existing = comps.percentEncodedQuery.map { "\($0)&" } ?? ""
        comps.percentEncodedQuery = existing + encodedFields
        return comps.url ?? action
    }

    /// Form-urlencoding: unreserved characters pass, space becomes `+`,
    /// everything else percent-escapes.
    static func formEncoded(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "*-._")
        let escaped = s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
        return escaped.replacingOccurrences(of: "%20", with: "+")
    }
}

extension UnsubscribeLinkScanner {
    /// Submit-control vocabulary — the unsubscribe phrases plus the confirm
    /// verbs such pages use ("Confirm", "Remove me", …).
    static func submitLabelMatches(_ lowercased: String) -> Bool {
        if textMatches(lowercased) { return true }
        let confirms = ["confirm", "remove me", "yes,"]
        return confirms.contains { lowercased.contains($0) }
    }

    /// Find THE confirm form on a fetched unsubscribe page, or nil when the
    /// page isn't simple enough to act on for the user:
    ///   nil when 0 or 2+ candidate forms (ambiguous), when a visible input
    ///   is empty (a human must fill it), or when the form uses controls we
    ///   won't guess at (selects, empty textareas).
    static func confirmForm(inHTML html: String, pageURL: URL) -> UnsubscribeForm? {
        #if canImport(SwiftSoup)
        return HTMLGate.locked {
            guard let doc = try? SwiftSoup.parse(html),
                  let forms = try? doc.select("form") else { return nil }
            var found: UnsubscribeForm?
            for form in forms {
                guard let candidate = parse(form: form, pageURL: pageURL) else { continue }
                if found != nil { return nil }   // two candidates — ambiguous, a human's call
                found = candidate
            }
            return found
        }
        #else
        return nil
        #endif
    }

    #if canImport(SwiftSoup)
    /// One form → a submittable UnsubscribeForm, or nil when it isn't a simple
    /// unsubscribe-confirm form. Must be called inside the HTMLGate (the only
    /// caller is `confirmForm`).
    private static func parse(form: Element, pageURL: URL) -> UnsubscribeForm? {
        // The submit control names the intent: an <input type=submit> value or
        // a <button> label carrying unsubscribe/confirm vocabulary — or, for a
        // label-less form, an action URL that itself reads as unsubscribe.
        var submitLabel: String?
        var submitField: UnsubscribeForm.Field?
        for control in (try? form.select("input[type=submit], button")) ?? Elements() {
            let label = ((try? control.attr("value")) ?? "").isEmpty
                ? ((try? control.text()) ?? "")
                : ((try? control.attr("value")) ?? "")
            guard submitLabelMatches(label.lowercased()) else { continue }
            guard submitLabel == nil else { return nil }   // two submit choices — ambiguous
            submitLabel = label
            let name = (try? control.attr("name")) ?? ""
            if !name.isEmpty { submitField = .init(name: name, value: label) }
        }
        let action = (try? form.attr("action")) ?? ""
        if submitLabel == nil {
            guard UnsubscribeLinkScanner.hrefMatches(action) else { return nil }
            submitLabel = "Unsubscribe"
        }

        // Anything a human would have to fill or choose disqualifies the form.
        if !((try? form.select("select")) ?? Elements()).isEmpty() { return nil }
        var fields: [UnsubscribeForm.Field] = []
        for input in (try? form.select("input")) ?? Elements() {
            let type = ((try? input.attr("type")) ?? "text").lowercased()
            let name = (try? input.attr("name")) ?? ""
            let value = (try? input.attr("value")) ?? ""
            switch type {
            case "hidden":
                if !name.isEmpty { fields.append(.init(name: name, value: value)) }
            case "submit", "button", "image":
                break   // handled above
            case "checkbox", "radio":
                guard input.hasAttr("checked") else { continue }
                if !name.isEmpty { fields.append(.init(name: name, value: value.isEmpty ? "on" : value)) }
            default:
                // A visible input: pre-filled is fine (a token or the address the
                // sender printed), empty means the page needs a human.
                guard !value.isEmpty else { return nil }
                if !name.isEmpty { fields.append(.init(name: name, value: value)) }
            }
        }
        for area in (try? form.select("textarea")) ?? Elements() {
            let text = (try? area.text()) ?? ""
            guard !text.isEmpty else { return nil }
            let name = (try? area.attr("name")) ?? ""
            if !name.isEmpty { fields.append(.init(name: name, value: text)) }
        }
        if let submitField { fields.append(submitField) }

        let method = (((try? form.attr("method")) ?? "").uppercased() == "POST") ? "POST" : "GET"
        let resolved = action.isEmpty ? pageURL : URL(string: action, relativeTo: pageURL)?.absoluteURL
        guard let resolvedAction = resolved else { return nil }
        return UnsubscribeForm(action: resolvedAction, method: method,
                               fields: fields, submitLabel: submitLabel ?? "Unsubscribe")
    }
    #endif
}
