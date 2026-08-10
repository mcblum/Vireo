import SwiftUI

/// Link-hover destination capsule (0.0.64): hovering any link in a rendered
/// message shows WHERE IT ACTUALLY GOES, Safari-status-bar style — the
/// phishing defense Matt ruled 2026-08-09 ("sometimes it's hard to tell if
/// something is spam or legit — exposing the link you're about to click").
///
/// Content JavaScript is disabled in the reader (SECURITY.md), so there is no
/// script bridge to listen for hover: detection is NATIVE — WebKit's own
/// tracking feeds `PMWebView.mouseMoved`, and a throttled HOST-INITIATED
/// `elementFromPoint` hit-test (the height-measure channel's precedent)
/// resolves the anchor under the pointer. The capsule always shows the real
/// destination with the HOST emphasized, and adds a mismatch note when the
/// link's visible text names a different domain than the one it goes to —
/// the classic spoof. Marketing mail trips that note legitimately (brand
/// text, tracker href), so it reads informational, never alarmist.

/// The anchor under the pointer, as the hit-test reports it.
struct LinkHoverInfo: Equatable {
    let href: String
    /// The anchor's visible text (first ~200 chars) — mismatch detection only.
    let text: String
}

/// Pure display policy — what the capsule shows for a hovered link. Tests pin
/// the mismatch rules (LinkHoverDisplayTests).
enum LinkHoverDisplay {
    struct Display: Equatable {
        /// The full destination line (URL, or a bare address for mailto).
        let destination: String
        /// The host to render emphasized (http/https only).
        let emphasizedHost: String?
        /// The spoof note ("Text shows “paypal.com” — goes to evil.example").
        let warning: String?
    }

    static func display(for info: LinkHoverInfo) -> Display {
        let href = info.href.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: href), let scheme = url.scheme?.lowercased() else {
            return Display(destination: href, emphasizedHost: nil, warning: nil)
        }
        if scheme == "mailto" {
            // Show the bare address (query args like subject= stay out of the line).
            let raw = String(href.dropFirst("mailto:".count))
            let addr = raw.split(separator: "?").first.map(String.init) ?? raw
            return Display(destination: addr.removingPercentEncoding ?? addr,
                           emphasizedHost: nil, warning: nil)
        }
        guard scheme == "http" || scheme == "https", let host = url.host?.lowercased() else {
            return Display(destination: href, emphasizedHost: nil, warning: nil)
        }
        var warning: String?
        if let shown = domainToken(in: info.text), !hostsAgree(shown, host) {
            warning = "Text shows “\(shown)” — goes to \(host)"
        }
        return Display(destination: href, emphasizedHost: host, warning: warning)
    }

    /// First domain-looking token in the anchor's visible text, lowercased —
    /// nil when the text is prose ("Click here"), which never warns.
    static func domainToken(in text: String) -> String? {
        guard let range = text.range(of: #"(?i)\b(?:[a-z0-9-]+\.)+[a-z]{2,24}\b"#,
                                     options: .regularExpression) else { return nil }
        return String(text[range]).lowercased()
    }

    /// Same site iff equal or one is a DOT-BOUNDARY suffix of the other:
    /// "paypal.com" agrees with "www.paypal.com", but never with
    /// "paypal.com.evil.example" (prefix, not suffix) or "notpaypal.com"
    /// (no dot boundary).
    static func hostsAgree(_ shown: String, _ actual: String) -> Bool {
        shown == actual
            || actual.hasSuffix("." + shown)
            || shown.hasSuffix("." + actual)
    }
}

/// The bottom-leading destination capsule. Hit-testing is OFF — it is a
/// readout, and stealing the pointer would fight the web view's tracking.
struct LinkHoverCapsule: View {
    let display: LinkHoverDisplay.Display

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Image(systemName: display.warning == nil ? "link" : "exclamationmark.triangle.fill")
                    .font(.caption2)
                    .foregroundStyle(display.warning == nil ? AnyShapeStyle(.secondary)
                                                            : AnyShapeStyle(Color.orange))
                destinationLine
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if let warning = display.warning {
                Text(warning)
                    .font(.caption2)
                    .foregroundStyle(Color.orange)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: Theme.radius).fill(.regularMaterial))
        .overlay(RoundedRectangle(cornerRadius: Theme.radius)
            .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1))
        .frame(maxWidth: 480, alignment: .leading)
        .allowsHitTesting(false)
    }

    private var destinationLine: Text {
        if let host = display.emphasizedHost {
            return Text(host).fontWeight(.semibold)
                 + Text("  \(display.destination)").foregroundStyle(.secondary)
        }
        return Text(display.destination).fontWeight(.semibold)
    }
}

/// The reader publishes its hover sink down to every rendered web view —
/// the `\.readerCoveredByCompose` idiom: an environment value read by
/// `MailWebView.updateNSView`, so conversation blocks and standalone windows
/// inherit it without parameter threading.
private struct LinkHoverKey: EnvironmentKey {
    static let defaultValue: (@MainActor (LinkHoverInfo?) -> Void)? = nil
}

extension EnvironmentValues {
    var onLinkHover: (@MainActor (LinkHoverInfo?) -> Void)? {
        get { self[LinkHoverKey.self] }
        set { self[LinkHoverKey.self] = newValue }
    }
}
