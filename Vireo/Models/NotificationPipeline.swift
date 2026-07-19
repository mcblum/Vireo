import Foundation

/// A notification rule built on search semantics — ANY query can carry a bell,
/// not just a Nest. "Notify me for `is:human` arrivals" is the flagship case;
/// the general form is a named query + how loudly it should announce.
///
/// Pipelines and Nest notifications share the announcement machinery
/// (`NestNotifier`): new unread matches tracked by message-id, first pass after
/// launch primes silently. The difference is that a pipeline needs no sidebar
/// presence and adds per-rule delivery style.
///
/// `query` is FRIENDLY syntax (`is:human is:unread`, `from:*@school.edu`) —
/// translated through `SearchQueryTranslator` at check time, same as the
/// search bar and the MCP tools.
struct NotificationPipeline: Identifiable, Codable, Hashable {
    /// How the banner lands. `timeSensitive` breaks through Focus modes
    /// (mail from actual people); `standard` is a normal banner; `quiet`
    /// goes straight to Notification Center without a banner or sound —
    /// a paper trail for things like newsletters.
    enum Priority: String, Codable, CaseIterable, Sendable {
        case timeSensitive
        case standard
        case quiet

        var label: String {
            switch self {
            case .timeSensitive: return "Time Sensitive"
            case .standard:      return "Standard"
            case .quiet:         return "Quiet"
            }
        }
    }

    var id: UUID
    var name: String
    var query: String
    var enabled: Bool = true
    var priority: Priority = .standard
    var sound: Bool = true

    init(id: UUID = UUID(), name: String, query: String, enabled: Bool = true,
         priority: Priority = .standard, sound: Bool = true) {
        self.id = id
        self.name = name
        self.query = query
        self.enabled = enabled
        self.priority = priority
        self.sound = sound
    }

    // Tolerant decode: fields added later must not eat existing configs.
    enum CodingKeys: String, CodingKey { case id, name, query, enabled, priority, sound }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decode(String.self, forKey: .name)
        query = try c.decode(String.self, forKey: .query)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        priority = try c.decodeIfPresent(Priority.self, forKey: .priority) ?? .standard
        sound = try c.decodeIfPresent(Bool.self, forKey: .sound) ?? true
    }

    /// A banner for every new message that lands in the inbox — what "a mail
    /// app that notifies" means before any tuning. This is the first-run seed
    /// (`FirstRunSeed`) and the onboarding Notifications step's subject; it
    /// scopes to `is:inbox` so server-filed mail (Lists, Archive) stays quiet,
    /// matching what every stock mail client calls "new mail".
    static var newMail: NotificationPipeline {
        NotificationPipeline(name: "New Mail", query: "is:inbox is:unread")
    }

    /// The one-click default: banners for real people, quiet for everything
    /// else (which, since only pipelines and Nests notify, means silence).
    static var humansOnly: NotificationPipeline {
        NotificationPipeline(name: "People", query: "is:human is:unread",
                             priority: .timeSensitive)
    }

    /// Newsletters as a silent Notification Center paper trail — the original
    /// pitch's counterpart to People: nothing interrupts, but the digest is
    /// there when you look.
    static var newslettersQuietly: NotificationPipeline {
        NotificationPipeline(name: "Newsletters", query: "is:newsletter is:unread",
                             priority: .quiet, sound: false)
    }

    /// Cold mail (human-shaped, not a known correspondent) logged quietly —
    /// worth a glance, never worth a banner.
    static var strangersQuietly: NotificationPipeline {
        NotificationPipeline(name: "Strangers", query: "is:stranger is:unread",
                             priority: .quiet, sound: false)
    }
}
