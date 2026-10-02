import Foundation

/// Settings ▸ Appearance ▸ "Messages open in" (and View ▸ Open Messages In):
/// the view a message opens in when nothing more specific applies.
///
/// `.automatic` (the default since 0.0.85) asks `HTMLMailKind`: text-like
/// HTML and plain text open in Reader (our measure and type, dark-capable),
/// designed HTML opens in Original (the sender's markup, untouched). The
/// fixed choices force one mode for everything, as before. Stored under the
/// pre-existing key, so a user who had explicitly picked Reader or Original
/// keeps that choice; an unset key reads as Automatic.
enum ReaderOpenMode: String, CaseIterable, Identifiable {
    case automatic = "Automatic"
    case reader = "Reader"
    case original = "Original"

    var id: String { rawValue }

    static let fallback: ReaderOpenMode = .automatic

    init(storedValue: String) {
        self = ReaderOpenMode(rawValue: storedValue) ?? Self.fallback
    }

    /// The mode this setting opens a message of `kind` in.
    func mode(for kind: @autoclosure () -> HTMLMailKind) -> ReaderView.Mode {
        switch self {
        case .reader: return .reader
        case .original: return .original
        case .automatic: return kind() == .textLike ? .reader : .original
        }
    }

    /// Settings caption describing what the choice does.
    var explanation: String {
        switch self {
        case .automatic:
            return "Messages written like a letter open in Reader; designed mail — newsletters, receipts, notifications — opens in Original, exactly as sent."
        case .reader:
            return "Every message opens in Reader."
        case .original:
            return "Every message opens in Original, exactly as sent."
        }
    }
}

/// Which view a thread opens in. Pure, so the precedence is pinned by tests:
///
/// 1. **Session memory** — the view you left THIS thread in (this launch).
/// 2. **Sender preference** — `reader-sender-prefs.json`: an explicit
///    "Always Show … Like This", or a Reader/Original flip you made on a
///    message from that sender (the flip is remembered per sender).
/// 3. **Carried mode** — with "Keep that choice when switching messages"
///    on, the mode the previous message was in.
/// 4. **The setting** — a fixed Reader/Original, or Automatic → the
///    classifier's verdict for the thread's newest message.
enum ReaderModeResolver {
    typealias ViewChoice = ReaderViewMemoryStore.ViewChoice

    static func initialMode(sessionChoice: ViewChoice?,
                            senderPref: ViewChoice?,
                            carriedMode: ReaderView.Mode?,
                            setting: ReaderOpenMode,
                            kind: () -> HTMLMailKind) -> ReaderView.Mode {
        if let remembered = sessionChoice ?? senderPref {
            return remembered.original ? .original : .reader
        }
        if let carriedMode { return carriedMode }
        return setting.mode(for: kind())
    }

    /// Whether `initialMode` would consult the classifier — lets the caller
    /// skip (or move off the main actor) the HTML scan when it won't count.
    static func needsClassification(sessionChoice: ViewChoice?,
                                    senderPref: ViewChoice?,
                                    carriedMode: ReaderView.Mode?,
                                    setting: ReaderOpenMode) -> Bool {
        sessionChoice == nil && senderPref == nil && carriedMode == nil && setting == .automatic
    }
}
