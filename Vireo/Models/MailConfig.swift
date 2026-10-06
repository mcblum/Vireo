import Foundation

/// The whole account/server configuration — the single source of truth shared
/// by the GUI settings and the power-user JSON editor. Serialized to
/// `config.json`; secrets live in Keychain, never in this file.
struct MailConfig: Codable {
    var servers: [MailServer]
    var accounts: [Account]
    var groups: [MailGroup]
    var savedSearches: [SavedSearch]
    var nestGroups: [NestGroup]   // sidebar Nest groups (an empty group still renders)
    /// The NESTS section's one unified top-level sequence: mixed ids —
    /// "saved:<uuid>" (loose nests) and "nestgroup:<name>" — so groups
    /// interleave freely among top-level nests. Reconciled by
    /// `AppState.mergedNestSidebarOrder` (missing entries append: loose nests
    /// in `savedSearches` order, then groups in `nestGroups` order — so a
    /// config without the key renders exactly as before).
    var nestSidebarOrder: [String]
    var signatures: [Signature]   // {id, name} metadata only — bodies are keyed-archive files (SignatureStore)
    var templates: [Template]     // metadata only — bodies are keyed-archive files (TemplateStore); ARRAY ORDER = display order within each folder
    var templateFolderOrder: [String]   // display order of template folders (names; unlisted append alphabetically)
    var pipelines: [NotificationPipeline]   // notification rules on search semantics
    var workflows: [Workflow]     // mail automations (trigger → condition → actions)
    var authorizedWebhookHosts: [String]   // per-host consent for the workflow `webhook` egress
    var defaultAccount: String?   // address of the account new messages send from
    var llm: LLMConfig?           // local-LLM assistant settings (nil = defaults/off)
    var mcp: MCPConfig?           // MCP server settings (nil = defaults/off)
    var diagnostics: DiagnosticsConfig?   // crash/error reporting opt-in (nil = off)

    init(servers: [MailServer], accounts: [Account], groups: [MailGroup] = [],
         savedSearches: [SavedSearch] = [], nestGroups: [NestGroup] = [],
         nestSidebarOrder: [String] = [],
         signatures: [Signature] = [],
         templates: [Template] = [], templateFolderOrder: [String] = [],
         pipelines: [NotificationPipeline] = [], workflows: [Workflow] = [],
         authorizedWebhookHosts: [String] = [],
         defaultAccount: String? = nil, llm: LLMConfig? = nil,
         mcp: MCPConfig? = nil, diagnostics: DiagnosticsConfig? = nil) {
        self.servers = servers
        self.accounts = accounts
        self.groups = groups
        self.savedSearches = savedSearches
        self.nestGroups = nestGroups
        self.nestSidebarOrder = nestSidebarOrder
        self.signatures = signatures
        self.templates = templates
        self.templateFolderOrder = templateFolderOrder
        self.pipelines = pipelines
        self.workflows = workflows
        self.authorizedWebhookHosts = authorizedWebhookHosts
        self.defaultAccount = defaultAccount
        self.llm = llm
        self.mcp = mcp
        self.diagnostics = diagnostics
    }

    // Decode tolerantly so older config.json (no "groups"/"llm"/… key) still loads.
    enum CodingKeys: String, CodingKey { case servers, accounts, groups, savedSearches, nestGroups, nestSidebarOrder, signatures, templates, templateFolderOrder, pipelines, workflows, authorizedWebhookHosts, defaultAccount, llm, mcp, diagnostics }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        servers = try c.decodeIfPresent([MailServer].self, forKey: .servers) ?? []
        accounts = try c.decodeIfPresent([Account].self, forKey: .accounts) ?? []
        groups = try c.decodeIfPresent([MailGroup].self, forKey: .groups) ?? []
        savedSearches = try c.decodeIfPresent([SavedSearch].self, forKey: .savedSearches) ?? []
        nestGroups = try c.decodeIfPresent([NestGroup].self, forKey: .nestGroups) ?? []
        nestSidebarOrder = try c.decodeIfPresent([String].self, forKey: .nestSidebarOrder) ?? []
        signatures = try c.decodeIfPresent([Signature].self, forKey: .signatures) ?? []
        templates = try c.decodeIfPresent([Template].self, forKey: .templates) ?? []
        templateFolderOrder = try c.decodeIfPresent([String].self, forKey: .templateFolderOrder) ?? []
        pipelines = try c.decodeIfPresent([NotificationPipeline].self, forKey: .pipelines) ?? []
        workflows = try c.decodeIfPresent([Workflow].self, forKey: .workflows) ?? []
        authorizedWebhookHosts = try c.decodeIfPresent([String].self, forKey: .authorizedWebhookHosts) ?? []
        defaultAccount = try c.decodeIfPresent(String.self, forKey: .defaultAccount)
        llm = try c.decodeIfPresent(LLMConfig.self, forKey: .llm)
        mcp = try c.decodeIfPresent(MCPConfig.self, forKey: .mcp)
        diagnostics = try c.decodeIfPresent(DiagnosticsConfig.self, forKey: .diagnostics)
    }

    /// First-run seed: EMPTY. A fresh install has no accounts, so the app shows the
    /// "Add an account to get started" empty state. (Gmail is an implicit built-in
    /// server; user accounts are added through Settings.)
    static let seed = MailConfig(servers: [], accounts: [])
}

/// Load/save/serialize the config to `~/Library/Application Support/Vireo/config.json`.
enum ConfigFile {
    static var url: URL { BundledTools.supportDirectory.appendingPathComponent("config.json") }

    private static let outputFormatting: JSONEncoder.OutputFormatting = [.prettyPrinted, .sortedKeys,
                                                                         .withoutEscapingSlashes]

    private static var encoder: JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = outputFormatting
        return e
    }

    /// Reads through the store writer, so a load right after a `save` sees it.
    static func load() -> MailConfig {
        guard let data = StoreWriter.shared.readSynchronously(url),
              let cfg = try? JSONDecoder().decode(MailConfig.self, from: data) else {
            return .seed
        }
        return cfg
    }

    /// Encodes and writes on the store writer's serial queue (#21): this ran
    /// on main for every `saveConfig()` — ~60 call sites, including every
    /// settings edit — pretty-printing signatures and templates each time.
    static func save(_ cfg: MailConfig) {
        StoreWriter.shared.write(cfg, to: url, outputFormatting: outputFormatting)
    }

    static func jsonString(_ cfg: MailConfig) -> String {
        (try? encoder.encode(cfg)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }

    static func parse(_ s: String) throws -> MailConfig {
        guard let data = s.data(using: .utf8) else { throw CocoaError(.coderInvalidValue) }
        return try JSONDecoder().decode(MailConfig.self, from: data)
    }
}
