import SwiftUI

/// Reusable account add/edit form (presented from Settings, the sidebar's New
/// Account, and embedded in the onboarding wizard's account step).
/// Type-first: Gmail → OAuth/password, no server fields; Proton → prefilled
/// localhost Bridge server + Bridge-password guidance; IMAP → server picker +
/// host/port (with "New Server…" to define one inline).
///
/// Two presentations over the same fields + save pipeline:
///   • `.sheet` (default) — title header, fixed 480pt width, Cancel/Save footer,
///     dismisses itself on save. Both pre-existing callers use this unchanged.
///   • `.embedded` — headerless and width-flexible so a host (the onboarding
///     wizard) can wrap it in its own card; the footer is a single prominent
///     "Verify & Continue" and completion is reported via `onSaved` instead of
///     dismiss. The connectivity check, success beat, and "Save Anyway" fallback
///     are identical in both modes — they live inside the form on purpose.
struct AccountForm: View {
    enum Presentation { case sheet, embedded }

    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    let original: Account
    let isNew: Bool
    let presentation: Presentation
    /// Fires after a successful save in BOTH modes (no-op by default) — the
    /// wizard advances here; sheet callers rely on the dismiss instead.
    let onSaved: (Account) -> Void

    enum AccountType: String, CaseIterable {
        case gmail = "Gmail", icloud = "iCloud", yahoo = "Yahoo", aol = "AOL",
             proton = "Proton", imap = "IMAP"
    }
    private static let newServerTag = "__new__"

    @State private var draft: Account
    @State private var password = ""
    @State private var authMethod: AuthMethod
    @State private var accountType: AccountType
    @State private var serverChoice: String
    @State private var newServer = MailServer(name: "", imapHost: "", imapPort: 993,
                                              smtpHost: "", smtpPort: 465)
    /// The Proton segment's prefill (Bridge factory ports, editable for a
    /// custom Bridge port setup) — used only until a "Proton Bridge" server
    /// exists, after which the stored server is cited like any other.
    @State private var protonServer = MailServer.protonBridgeDefaults(
        certificateFile: MailServer.protonBridgeCertificate())
    /// The Gmail segment's prefill. Vireo ships no Google OAuth client, so a
    /// user who wants OAuth registers their own and it lives on this server —
    /// seeded from the stored Gmail server when there is one, so editing shows
    /// what is already set. There is only ever one Gmail server (the name is
    /// forced in `finalize`), shared by every Gmail account.
    @State private var gmailServer = MailServer.gmail
    @State private var checking: StatusInfo?
    @State private var failConfirm = false

    private var busy: Bool { checking?.kind == .running }

    init(original: Account, isNew: Bool, presentation: Presentation = .sheet,
         onSaved: @escaping (Account) -> Void = { _ in }) {
        self.original = original; self.isNew = isNew
        self.presentation = presentation; self.onSaved = onSaved
        _draft = State(initialValue: original)
        _accountType = State(initialValue: Self.derivedType(isNew: isNew, server: original.server))
        // Gmail defaults to OAuth ("Sign in with Google") — the bundled SASL
        // xoauth2 plugin lets mbsync sync with it (see Packaging/sasl-xoauth2).
        // iCloud and IMAP are password-only (finalize/resolveAuth ignore this
        // state for them). Editing an existing account keeps whatever it uses.
        _authMethod = State(initialValue: isNew ? .oauth : original.auth)
        _serverChoice = State(initialValue: original.server.isEmpty ? Self.newServerTag : original.server)
    }

    /// Type-first: a new form starts on Gmail; editing derives the segment
    /// from the server the account cites. The built-in names are reserved —
    /// "Gmail"/"iCloud"/"Yahoo"/"AOL" ARE those account types — and "Proton
    /// Bridge" is the Proton prefill's fixed name (a normal user server, but
    /// the segment key). Anything else is IMAP. Pure — pinned in
    /// ProtonServerTests / YahooAolServerTests.
    nonisolated static func derivedType(isNew: Bool, server: String) -> AccountType {
        switch (isNew, server) {
        case (true, _):                         return .gmail
        case (_, "Gmail"):                      return .gmail
        case (_, "iCloud"):                     return .icloud
        case (_, "Yahoo"):                      return .yahoo
        case (_, "AOL"):                        return .aol
        case (_, MailServer.protonBridgeName):  return .proton
        default:                                return .imap
        }
    }

    var body: some View {
        Group {
            if presentation == .sheet {
                form.frame(width: 480)
            } else {
                form.frame(maxWidth: 520)
            }
        }
        .alert("Couldn't connect", isPresented: $failConfirm) {
            Button("Save Anyway") { save(force: true) }
            Button("Edit", role: .cancel) {}
        } message: {
            Text((checking?.message ?? "Connection failed.") + " Save the account anyway?")
        }
        // Seed the Gmail prefill from the stored server so editing shows what
        // is set, and so `finalize` compares against the real thing. Lives here
        // rather than on the OAuth section, which renders nothing at all when a
        // client already resolves.
        .onAppear { if let s = storedGmailServer { gmailServer = s } }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 0) {
            if presentation == .sheet {
                Text(isNew ? "Add Account" : "Edit Account").font(.title3.weight(.semibold)).padding()
                Divider()
            }
            CapsulePicker(selection: $accountType, options: Array(AccountType.allCases)) {
                Text($0.rawValue)
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
            Divider()
            VStack(spacing: 12) {
                // Split identity, relabeled after beta feedback: "Display name" +
                // a "same as display name" placeholder read as REQUIRED-to-match.
                // Same stored fields (displayName / fromName, nil = fall back) —
                // pure wording, nothing for existing configs to migrate.
                LabeledField(label: "Account name", text: $draft.displayName,
                             help: "Only inside Vireo — the sidebar and account pickers. Name it whatever tells your accounts apart (\u{201C}Personal\u{201D}, or the bare address). Recipients never see it.")
                LabeledField(label: "Sender name", text: Binding(
                    get: { draft.fromName ?? "" },
                    set: { draft.fromName = $0.isEmpty ? nil : $0 }
                ), placeholder: "optional",
                   help: "The name on mail you send \u{2014} e.g. \u{201C}Matt Blum\u{201D}.")
                Text("\u{201C}Account name\u{201D} labels this account inside Vireo; \u{201C}Sender name\u{201D} is what recipients see on mail you send. They can differ — and if Sender name is left empty, Vireo sends as the account name.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                LabeledPicker(label: "Signature", selection: Binding(
                    // Normalize a dangling id (signature deleted out from under
                    // a stale config) to None so the picker always has a match.
                    get: { state.signatures.contains(where: { $0.id == draft.signatureID }) ? draft.signatureID : nil },
                    set: { draft.signatureID = $0 }
                ), help: "Inserted below your text on new messages, replies, and forwards sent from this account. Create and edit signatures on the Signatures tab.") {
                    Text("None").tag(nil as UUID?)
                    ForEach(state.signatures) { Text($0.name).tag($0.id as UUID?) }
                }
                LabeledField(label: "Email address", text: $draft.address)
                if accountType == .imap {
                    LabeledField(label: "Username", text: $draft.username)
                    imapServerSection
                }
                // Proton signs in to Bridge with the email address itself, so
                // there is no Username field (mirrors iCloud).
                if accountType == .proton {
                    protonServerSection
                }
                authSection
                // Per-account extras (identities, folder roles) appear when
                // editing — the add flow (and the onboarding wizard's embedded
                // form) stays lean.
                if !isNew {
                    identitiesSection
                    folderRolesSection
                }
            }
            .padding(20)
            Divider()
            footer.padding()
        }
    }

    // MARK: - Send-as identities

    @State private var newIdentityAddress = ""
    @State private var newIdentityName = ""
    @State private var identityError: String?
    @State private var identityToDelete: Account.Identity?
    /// A VALID address left in the add row when Save was clicked — the
    /// confirm-before-discarding prompt (see `pendingIdentityDecision`).
    @State private var pendingIdentityPrompt: String?

    /// Additional "From" addresses this account can send as (Gmail "Send mail
    /// as", plus-addresses, role addresses — see `Account.Identity`). Edits
    /// ride the form's `draft` and commit on Save like the name fields.
    @ViewBuilder private var identitiesSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(draft.identities) { identity in
                HoverRow {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(identity.displayName.isEmpty ? identity.address : identity.displayName)
                            .fontWeight(.medium)
                        if !identity.displayName.isEmpty {
                            Text(identity.address).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } trailing: {
                    DeleteButton(help: "Remove this address") { identityToDelete = identity }
                }
            }
            LabeledField(label: "Address", text: $newIdentityAddress,
                         placeholder: "you+alias@example.com",
                         help: "Send as — extra addresses this account can use in the composer's From picker (aliases, plus-addresses, your own domain). Replies to mail addressed to one come from it automatically. Gmail rewrites the From header unless the alias is also registered under Gmail's own \u{201C}Send mail as\u{201D} settings.")
            LabeledField(label: "Name", text: $newIdentityName, placeholder: "optional",
                         help: "The name recipients see on mail sent as this address. Empty falls back to the account's sender name. The account's signature applies either way.")
            HStack {
                if let identityError {
                    Text(identityError).font(.caption).foregroundStyle(.red)
                }
                Spacer()
                Button { addIdentity() } label: { Label("Add Address", systemImage: "plus") }
                    .disabled(newIdentityAddress.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        // Own view node — the form's "Couldn't connect" alert lives on the
        // root, and stacked alerts on one node silently drop all but the last.
        .alert("Remove \u{201C}\(identityToDelete?.address ?? "")\u{201D}?", isPresented: Binding(
            get: { identityToDelete != nil }, set: { if !$0 { identityToDelete = nil } }
        )) {
            Button("Remove", role: .destructive) {
                if let identity = identityToDelete {
                    draft.identities = draft.identities.filter { $0.id != identity.id }
                }
                identityToDelete = nil
            }
            Button("Cancel", role: .cancel) { identityToDelete = nil }
        } message: {
            Text("The composer stops offering it; drafts already using it fall back to the account's own address.")
        }
    }

    private func addIdentity() {
        let address = newIdentityAddress.trimmingCharacters(in: .whitespaces)
        let name = newIdentityName.trimmingCharacters(in: .whitespaces)
        if let error = Account.Identity.addError(address: address, ownAddress: draft.address,
                                                 existing: draft.identities) {
            identityError = error
            return
        }
        identityError = nil
        draft.identities = draft.identities + [Account.Identity(address: address, displayName: name)]
        newIdentityAddress = ""
        newIdentityName = ""
    }

    /// What Save must do about text sitting in the identities ADD row (owner
    /// ruling 2026-07-19: a typed-but-unadded address must never silently
    /// vanish). Pure — pinned in IdentityTests.
    enum PendingIdentityDecision: Equatable {
        case proceed                  // nothing typed — save normally
        case prompt(address: String)  // valid pending text — confirm add-and-save
        case block(error: String)     // invalid pending text — surface, don't save
    }

    static func pendingIdentityDecision(pendingAddress: String, ownAddress: String,
                                        existing: [Account.Identity]) -> PendingIdentityDecision {
        let address = pendingAddress.trimmingCharacters(in: .whitespaces)
        guard !address.isEmpty else { return .proceed }
        if let error = Account.Identity.addError(address: address, ownAddress: ownAddress,
                                                 existing: existing) {
            return .block(error: error)
        }
        return .prompt(address: address)
    }

    /// Special-folder role overrides for THIS account (moved here from the old
    /// Settings ▸ Folders pane, 2026-07-15 — per-account config belongs on the
    /// account form). Automatic picks a sensible default (a folder named after
    /// the role). New accounts have no scanned folders yet, so the pickers only
    /// appear when editing an existing account. Changes apply immediately (they
    /// write through setFolderRole), independent of the form's Save.
    private static let folderRoles: [CommonFolder] = [.sent, .trash, .drafts, .archive, .junk]
    /// Bumped when the folder scan lands, so the pickers refill — the store
    /// isn't in the sheet's environment, so observe it directly.
    @State private var folderScanTick = 0
    @ViewBuilder private var folderRolesSection: some View {
        Text("Which folder Vireo uses for each role. Automatic chooses a sensible default (e.g. a folder named \u{201C}Sent\u{201D}). Changes apply immediately.")
            .font(.caption).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        let folders = state.folderStore.accountFolders[original.id] ?? []
        ForEach(Self.folderRoles, id: \.self) { role in
            LabeledPicker(label: role.rawValue, selection: Binding(
                // Read the LIVE account (not the captured `original`) so the
                // picker reflects a role change without reopening the sheet.
                get: { state.accounts.first(where: { $0.id == original.id })?.folder(for: role) ?? "" },
                set: { state.setFolderRole(account: original.id, role: role,
                                           folder: $0.isEmpty ? nil : $0) }
            ), help: "Which folder acts as \(role.rawValue) for this account.") {
                Text("Automatic").tag("")
                ForEach(folders) { f in Text(f.display).tag(f.relativePath) }
            }
        }
        .id(folderScanTick)
        .onAppear { state.loadFolders(for: original) }
        .onReceive(state.folderStore.objectWillChange) { Task { @MainActor in folderScanTick &+= 1 } }
    }

    /// Sheet: Cancel + Save. Embedded: one prominent continue button — the wizard
    /// footer owns Back/Skip, so the form only offers its own primary action.
    @ViewBuilder private var footer: some View {
        HStack {
            StatusIndicator(status: checking)
            Spacer()
            if presentation == .sheet {
                Button("Cancel") { dismiss() }
                Button("Save") { save() }
                    .buttonStyle(.borderedProminent).disabled(!canSave || busy)
            } else {
                Button("Verify & Continue") { save() }
                    .buttonStyle(.borderedProminent).disabled(!canSave || busy)
            }
        }
        // A valid address left in the identities add row when Save was
        // clicked (both footers — Settings sheet and the wizard embed route
        // through save()). Own view node: the "Couldn't connect" alert lives
        // on the form root and the delete confirm on the identities section —
        // stacked alerts on one node silently drop all but the last.
        .alert("Add \u{201C}\(pendingIdentityPrompt ?? "")\u{201D} as a send-as address?",
               isPresented: Binding(
                   get: { pendingIdentityPrompt != nil },
                   set: { if !$0 { pendingIdentityPrompt = nil } }
               )) {
            Button("Add and Save") {
                pendingIdentityPrompt = nil
                addIdentity()   // commits + clears the row, so save() falls through
                save()
            }
            .keyboardShortcut(.defaultAction)
            Button("Save Without Adding") {
                pendingIdentityPrompt = nil
                newIdentityAddress = ""   // explicitly declined — discard honestly
                newIdentityName = ""
                identityError = nil
                save()
            }
            Button("Cancel", role: .cancel) { pendingIdentityPrompt = nil }
        } message: {
            Text("It\u{2019}s typed into the add row but wasn\u{2019}t added yet. Add and Save puts it on this account; Save Without Adding discards it.")
        }
    }

    @ViewBuilder private var imapServerSection: some View {
        LabeledPicker(label: "Server", selection: $serverChoice) {
            ForEach(state.servers) { Text($0.name).tag($0.name) }
            Text("New Server…").tag(Self.newServerTag)
        }
        if serverChoice == Self.newServerTag {
            LabeledField(label: "Server name", text: $newServer.name)
            LabeledField(label: "IMAP host", text: $newServer.imapHost)
            LabeledField(label: "IMAP port", text: $newServer.imapPort.asText)
            TLSModePicker(label: "IMAP security",
                          help: "TLS connects encrypted from the first byte (port 993, most providers). STARTTLS connects in plain text and upgrades to TLS before signing in (port 143) — either way Vireo never sends credentials unencrypted.",
                          mode: newServer.imapTLSMode) { newServer = newServer.changingIMAPTLSMode(to: $0) }
            LabeledField(label: "SMTP host", text: $newServer.smtpHost)
            LabeledField(label: "SMTP port", text: $newServer.smtpPort.asText)
            TLSModePicker(label: "SMTP security",
                          help: "TLS connects encrypted from the first byte (port 465). STARTTLS connects in plain text and upgrades to TLS before signing in (port 587) — what iCloud and Proton Mail Bridge use. Either way Vireo never sends credentials unencrypted.",
                          mode: newServer.smtpTLSMode) { newServer = newServer.changingSMTPTLSMode(to: $0) }
        } else if let s = state.servers.first(where: { $0.name == serverChoice }) {
            HStack {
                Spacer()
                Text("IMAP \(s.imapHost):\(s.imapPort)  ·  SMTP \(s.smtpHost):\(s.smtpPort)")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    /// The stored Gmail server, if the user has one yet.
    private var storedGmailServer: MailServer? {
        state.servers.first { $0.name == MailServer.gmailName }
    }

    /// Whether Google sign-in can even be attempted: a client on the form, on
    /// the stored server, or an embedded one (only official builds ship that).
    private var canUseGoogleOAuth: Bool {
        gmailServer.hasOAuthClient
            || storedGmailServer?.hasOAuthClient == true
            || OAuthClient.embedded != nil
    }

    /// True once a "Proton Bridge" server has been saved — from then on the
    /// Proton segment cites it (edit it in Settings ▸ Servers) instead of
    /// offering the prefill fields.
    private var hasStoredProtonServer: Bool {
        state.servers.contains { $0.name == MailServer.protonBridgeName }
    }

    /// Proton's "server" is the local Bridge app: localhost + Bridge's factory
    /// ports, prefilled but editable (Bridge lets users change its ports). Once
    /// saved it's a normal user-managed server, summarized here like the IMAP
    /// path's picker summary.
    @ViewBuilder private var protonServerSection: some View {
        if let s = state.servers.first(where: { $0.name == MailServer.protonBridgeName }) {
            HStack {
                Spacer()
                Text("IMAP \(s.imapHost):\(s.imapPort)  ·  SMTP \(s.smtpHost):\(s.smtpPort)")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        } else {
            LabeledField(label: "IMAP host", text: $protonServer.imapHost,
                         help: "Bridge's factory ports are prefilled — if you changed them in Bridge's settings, match them here. Both connections use STARTTLS, which Bridge requires.")
            LabeledField(label: "IMAP port", text: $protonServer.imapPort.asText)
            LabeledField(label: "SMTP host", text: $protonServer.smtpHost)
            LabeledField(label: "SMTP port", text: $protonServer.smtpPort.asText)
        }
    }

    @ViewBuilder private var authSection: some View {
        if accountType == .gmail {
            LabeledPicker(label: "Sign-in method", selection: $authMethod) {
                Text("Sign in with Google").tag(AuthMethod.oauth)
                Text("App password").tag(AuthMethod.password)
            }
            if authMethod == .oauth {
                gmailOAuthSection
            } else {
                LabeledField(label: "App password", text: $password, secure: true)
                gmailAppPasswordHelper
            }
        } else if accountType == .icloud {
            // Password-only on purpose — Apple offers no OAuth for third-party
            // IMAP/SMTP clients; an app-specific password is the only auth.
            LabeledField(label: "App-specific password", text: $password, secure: true)
            icloudAppPasswordHelper
        } else if accountType == .yahoo {
            // App-password-only, the iCloud model — Yahoo offers no OAuth to
            // third-party IMAP clients outside its partner program.
            LabeledField(label: "App password", text: $password, secure: true)
            yahooAppPasswordHelper
        } else if accountType == .aol {
            // Yahoo's infrastructure under the old brand — same model.
            LabeledField(label: "App password", text: $password, secure: true)
            aolAppPasswordHelper
        } else if accountType == .proton {
            // Bridge generates a local password per account — the Proton
            // account password never works here (and Vireo should never see it).
            LabeledField(label: "Bridge password", text: $password, secure: true)
            protonBridgeHelper
        } else {
            LabeledField(label: "Password", text: $password, secure: true)
        }
        // Gmail + OAuth types no credential here, so the line has nothing to
        // describe — and the blanket "never in config.json" would be untrue
        // there anyway, since the OAuth client is stored on the server
        // (SECURITY.md §3 spells that out). Everywhere else it still holds.
        if !(accountType == .gmail && authMethod == .oauth) {
            Text("Credentials are stored in Keychain, never in config.json.")
                .font(.caption2).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    /// OAuth: Vireo ships no Google client, so this is where the user's own
    /// one is entered. Once a Gmail server holds a client the fields give way
    /// to a summary (edit it in Settings ▸ Servers, like any other server).
    /// There is no sign-in button — Save runs the browser consent flow, and a
    /// failure leaves this form open with the reason (see `save`).
    @ViewBuilder private var gmailOAuthSection: some View {
        // A client already resolves (the user's own, or one bundled into this
        // build) — nothing to ask for, and nothing worth explaining.
        if !canUseGoogleOAuth {
            LabeledField(label: "Client ID", text: $gmailServer.oauthClientID.orEmpty,
                         placeholder: "…apps.googleusercontent.com",
                         help: "The OAuth client you registered in Google Cloud Console. Vireo ships no client of its own, so Google sign-in needs yours. It is saved on the Gmail server and shared by every Gmail account.")
            LabeledField(label: "Client secret", text: $gmailServer.oauthClientSecret.orEmpty,
                         secure: true)
            gmailOAuthHelper
        }
    }

    /// Google's OAuth client console.
    private static let googleCredentialsURL = URL(string: "https://console.cloud.google.com/apis/credentials")!

    /// In-app guidance for registering a Google OAuth client. The
    /// "In production (unverified)" step is the load-bearing one — an external
    /// app left in Testing gets refresh tokens that expire every 7 days with
    /// Gmail scopes, which looks exactly like a Vireo sync bug (see OAUTH.md).
    private var gmailOAuthHelper: some View {
        providerHelpBox(
            headline: "Vireo has no Google client of its own — register one (it's free, and takes a few minutes).",
            steps: """
            1.  In Google Cloud Console, create a project.
            2.  OAuth consent screen → External, add the scope https://mail.google.com/.
            3.  Set publishing status to “In production” — leaving it in Testing expires your sign-in every 7 days.
            4.  Credentials → Create OAuth client ID → Desktop app, then paste the ID and secret above.
            """,
            linkText: "Open Google Cloud credentials",
            linkHelp: "Opens console.cloud.google.com in your browser",
            url: Self.googleCredentialsURL)
    }

    /// In-app guidance for creating a Gmail app password — the only Gmail auth that works
    /// today. Links straight to Google's app-password page.
    private var gmailAppPasswordHelper: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Gmail needs an app password — not your normal password.", systemImage: "info.circle")
                .font(.caption.weight(.medium))
            Text("""
            1.  Turn on 2-Step Verification for your Google account.
            2.  Open the App Passwords page and create one named “Vireo”.
            3.  Paste the 16-character code into the field above (spaces don't matter).
            """)
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Link(destination: URL(string: "https://myaccount.google.com/apppasswords")!) {
                Label("Open Google App Passwords", systemImage: "arrow.up.forward.square")
                    .font(.caption)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Theme.radius).fill(Color.secondary.opacity(0.08)))
    }

    /// Where app-specific passwords live: the Apple Account page (Sign-In and
    /// Security ▸ App-Specific Passwords). account.apple.com is the canonical
    /// host (the appleid.apple.com paths redirect there).
    private static let appleAccountURL = URL(string: "https://account.apple.com/account/manage")!

    /// Shared shape of the provider guidance boxes (iCloud/Yahoo/AOL app
    /// passwords, Proton's Bridge): headline + numbered steps + one
    /// `HoverLinkText` (the STYLEGUIDE's text-link treatment) in the quiet
    /// rounded box. Gmail's box predates this and keeps its `Link` for now.
    private func providerHelpBox(headline: String, steps: String,
                                 linkText: String, linkHelp: String, url: URL) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(headline, systemImage: "info.circle")
                .font(.caption.weight(.medium))
            Text(steps)
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HoverLinkText(text: linkText, font: .caption, help: linkHelp) {
                openURL(url)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Theme.radius).fill(Color.secondary.opacity(0.08)))
    }

    /// In-app guidance for the iCloud pane — Apple requires an app-specific
    /// password for third-party mail apps (there is no OAuth for IMAP/SMTP).
    private var icloudAppPasswordHelper: some View {
        providerHelpBox(
            headline: "Apple requires an app-specific password for mail apps like Vireo — your Apple Account password won't work here.",
            steps: """
            1.  Sign in at account.apple.com and open Sign-In and Security.
            2.  Choose App-Specific Passwords and create one named “Vireo”.
            3.  Paste it into the field above — keep the hyphens (xxxx-xxxx-xxxx-xxxx).
            """,
            linkText: "Generate an app-specific password",
            linkHelp: "Opens account.apple.com in your browser",
            url: Self.appleAccountURL)
    }

    /// Where Yahoo app passwords live (Account Security ▸ Generate and manage
    /// app passwords).
    private static let yahooSecurityURL = URL(string: "https://login.yahoo.com/account/security")!

    /// In-app guidance for the Yahoo pane — Yahoo requires an app password
    /// for third-party IMAP clients (the iCloud model).
    private var yahooAppPasswordHelper: some View {
        providerHelpBox(
            headline: "Yahoo requires an app password for mail apps like Vireo — your Yahoo password won't work here.",
            steps: """
            1.  Sign in at login.yahoo.com and open Account Security.
            2.  Choose Generate and manage app passwords and create one named “Vireo”.
            3.  Paste the code into the field above.
            """,
            linkText: "Generate a Yahoo app password",
            linkHelp: "Opens Yahoo Account Security in your browser",
            url: Self.yahooSecurityURL)
    }

    /// Where AOL app passwords live (same page shape as Yahoo — one company).
    private static let aolSecurityURL = URL(string: "https://login.aol.com/account/security")!

    /// In-app guidance for the AOL pane — AOL runs on Yahoo's infrastructure
    /// and uses the same app-password model.
    private var aolAppPasswordHelper: some View {
        providerHelpBox(
            headline: "AOL requires an app password for mail apps like Vireo — your AOL password won't work here.",
            steps: """
            1.  Sign in at login.aol.com and open Account Security.
            2.  Choose Generate and manage app passwords and create one named “Vireo”.
            3.  Paste the code into the field above.
            """,
            linkText: "Generate an AOL app password",
            linkHelp: "Opens AOL Account Security in your browser",
            url: Self.aolSecurityURL)
    }

    /// Proton's own guide for installing and configuring the Bridge app — the
    /// prerequisite for everything on this pane.
    private static let protonBridgeDocsURL = URL(string: "https://proton.me/support/protonmail-bridge-install")!

    /// In-app guidance for the Proton pane — Proton Mail has no public IMAP;
    /// the local Bridge app (included with paid Proton plans) is the supported
    /// path.
    private var protonBridgeHelper: some View {
        providerHelpBox(
            headline: "Proton Mail connects through the Proton Mail Bridge app — your Proton password won't work here.",
            steps: """
            1.  Install Proton Mail Bridge (included with paid Proton plans) and sign in.
            2.  Let Bridge install its certificate in your keychain when it asks — Vireo's secure connection to it depends on that.
            3.  In Bridge, open your account's Mailbox details and copy the Bridge password into the field above.
            4.  Keep Bridge running — it's the local relay Vireo syncs through.
            """,
            linkText: "Set up Proton Mail Bridge",
            linkHelp: "Opens Proton's Bridge installation guide in your browser",
            url: Self.protonBridgeDocsURL)
    }

    private var canSave: Bool {
        guard !draft.address.isEmpty else { return false }
        if accountType == .imap && serverChoice == Self.newServerTag {
            return !newServer.name.isEmpty && !newServer.imapHost.isEmpty
        }
        if accountType == .proton && !hasStoredProtonServer {
            return !protonServer.imapHost.isEmpty && !protonServer.smtpHost.isEmpty
        }
        return true
    }

    /// Dispatch the save to the store, which verifies auth and commits the
    /// account (plus any inline server + Keychain password) in one place. On
    /// failure we surface the reason and offer "Save Anyway" (→ `force`).
    private func save(force: Bool = false) {
        // Text sitting in the identities add row must never silently vanish:
        // valid → confirm adding it (the alert re-enters save after deciding);
        // invalid → block with the inline error visible. Both alert paths
        // clear or commit the row, so the re-entry (and a later "Save
        // Anyway" force pass) falls through to .proceed.
        switch Self.pendingIdentityDecision(pendingAddress: newIdentityAddress,
                                            ownAddress: draft.address,
                                            existing: draft.identities) {
        case .proceed:
            break
        case .prompt(let address):
            pendingIdentityPrompt = address
            return
        case .block(let error):
            identityError = error
            checking = .failure("Fix the send-as address above (or clear it) to save.")
            return
        }
        checking = .running(force ? "Saving…" : "Checking connectivity…")
        Task {
            let target: Target
            do { target = try resolveTarget() }
            catch { checking = .failure(error.localizedDescription); return }

            // Gmail + OAuth: run Google's consent flow now, as part of Save.
            // A failure returns to this still-open form with the reason rather
            // than saving an account that cannot authenticate.
            if accountType == .gmail && authMethod == .oauth {
                guard canUseGoogleOAuth else {
                    checking = .failure("Add your Google client ID and secret above, or switch to an app password.")
                    return
                }
                checking = .running("Waiting for Google…")
                do { try await performGoogleSignIn(server: target.server) }
                catch {
                    checking = .failure("Google sign-in failed: \(error.localizedDescription)")
                    return
                }
                checking = .running(force ? "Saving…" : "Checking connectivity…")
            }

            let (account, inlineServer) = finalize()
            let credential = Self.normalizedCredential(password, type: accountType)
            let pw = account.authMethod == .password ? credential : nil
            let auth = try? await resolveAuth(server: target.server, password: credential)

            switch await state.saveAccount(account, newServer: inlineServer, password: pw,
                                           verifyVia: (target.server, target.username),
                                           auth: auth, replacingID: isNew ? nil : original.id, force: force) {
            case .saved:
                checking = .success("Connected")
                try? await Task.sleep(nanoseconds: 300_000_000)
                onSaved(account)
                if presentation == .sheet { dismiss() }
            case .unverified(let reason, let localNetwork):
                checking = .failure(reason)
                if localNetwork { LocalNetwork.openPrivacySettings() }
                failConfirm = true
            }
        }
    }

    /// Apply server/maildir/Keychain defaults to produce the account to persist
    /// (and any inline-defined server). Pure — no state mutation happens here.
    private func finalize() -> (account: Account, newServer: MailServer?) {
        var a = draft
        if a.username.isEmpty { a.username = a.address }
        var inlineServer: MailServer?
        switch accountType {
        case .gmail:
            // One Gmail server, always under the reserved name, shared by every
            // Gmail account. Store it on first use; afterwards only write it
            // back when this form actually carries a client — never clobber
            // stored credentials with the empty prefill.
            var server = gmailServer
            server.name = MailServer.gmailName
            if storedGmailServer == nil {
                inlineServer = server
            } else if server.hasOAuthClient, server != storedGmailServer {
                inlineServer = server
            }
            a.server = MailServer.gmailName
            a.authMethod = authMethod
        case .icloud:
            a.server = "iCloud"         // implicit built-in server; not stored
            // Password-only: Apple offers no OAuth for third-party IMAP/SMTP.
            a.authMethod = .password
        case .yahoo:
            a.server = "Yahoo"          // implicit built-in server; not stored
            a.authMethod = .password    // app password — the iCloud model
        case .aol:
            a.server = "AOL"            // implicit built-in server; not stored
            a.authMethod = .password    // app password — the iCloud model
        case .proton:
            // First Proton account stores the (possibly port-edited) prefill
            // as a real user server; later ones cite it. The name is forced so
            // segment derivation and the citation can't drift apart.
            if !hasStoredProtonServer {
                var server = protonServer
                server.name = MailServer.protonBridgeName
                inlineServer = server
            }
            a.server = MailServer.protonBridgeName
            a.authMethod = .password    // Bridge-generated password; no OAuth
        case .imap:
            if serverChoice == Self.newServerTag {
                inlineServer = newServer
                a.server = newServer.name
            } else {
                a.server = serverChoice
            }
            a.authMethod = .password
        }
        if a.maildir.isEmpty { a.maildir = Self.slug(a.address) }
        if a.keychainService.isEmpty { a.keychainService = "Vireo" }
        // Hygiene: an identity can't be the account's own (possibly re-typed)
        // address, malformed, or a duplicate (the JSON editor can produce all
        // three; the add flow can't).
        a.identities = Account.Identity.sanitized(a.identities, ownAddress: a.address)
        return (a, inlineServer)
    }

    private struct Target { let server: MailServer; let username: String }

    private func resolveTarget() throws -> Target {
        let username = draft.username.isEmpty ? draft.address : draft.username
        switch accountType {
        case .gmail:
            // Prefer a client typed into this form, else the stored server,
            // else the bare prefill (app-password accounts need no client).
            let server = gmailServer.hasOAuthClient ? gmailServer : (storedGmailServer ?? gmailServer)
            return Target(server: server, username: username)
        case .icloud:
            // iCloud signs in with the FULL email address as the username —
            // that holds for @icloud.com/@me.com/@mac.com and for iCloud+
            // custom-domain addresses alike (the app-specific password is tied
            // to the Apple Account; the address routes to it). The pane shows
            // no Username field, so `username` is the address here.
            return Target(server: .icloud, username: username)
        case .yahoo:
            // Full address as username, same as iCloud (no Username field).
            return Target(server: .yahoo, username: username)
        case .aol:
            return Target(server: .aol, username: username)
        case .proton:
            // Bridge signs in with the full email address (no Username field
            // on the pane, so `username` is the address here). Verification
            // needs Bridge running — the "Save Anyway" fallback covers saving
            // before Bridge is set up.
            let server = state.servers.first { $0.name == MailServer.protonBridgeName } ?? protonServer
            return Target(server: server, username: username)
        case .imap:
            if serverChoice == Self.newServerTag { return Target(server: newServer, username: username) }
            guard let s = state.servers.first(where: { $0.name == serverChoice }) else {
                throw NSError(domain: "Vireo", code: 1, userInfo: [NSLocalizedDescriptionKey: "Pick a server."])
            }
            return Target(server: s, username: username)
        }
    }

    /// Save-time credential hygiene, pure (pinned in ICloudAccountFormTests /
    /// ProtonServerTests / YahooAolServerTests). App passwords (iCloud, Yahoo,
    /// AOL) and Proton Bridge passwords ride the clipboard with stray
    /// SURROUNDING whitespace, so those panes trim the edges — interior
    /// characters are never touched (iCloud's hyphens are part of the
    /// password; interior whitespace is left to `saveAccount`'s shared
    /// strip-and-retry, which exists for Google's space-grouped app
    /// passwords). Other account types pass through untouched.
    nonisolated static func normalizedCredential(_ raw: String, type: AccountType) -> String {
        switch type {
        case .icloud, .yahoo, .aol, .proton:
            return raw.trimmingCharacters(in: .whitespacesAndNewlines)
        case .gmail, .imap:
            return raw
        }
    }

    private func resolveAuth(server: MailServer, password: String) async throws -> SMTPClient.Auth {
        if accountType == .gmail && authMethod == .oauth {
            guard let creds = state.oauthClient(for: server) else {
                throw NSError(domain: "Vireo", code: 2, userInfo: [NSLocalizedDescriptionKey: "No OAuth client. Sign in first."])
            }
            let token = try await state.oauth.accessToken(email: draft.address, clientID: creds.id, clientSecret: creds.secret)
            return .xoauth2(accessToken: token)
        }
        let pw = password.isEmpty ? ((try? Keychain.get(account: draft.address, service: draft.keychainService)) ?? "") : password
        guard !pw.isEmpty else {
            throw NSError(domain: "Vireo", code: 3, userInfo: [NSLocalizedDescriptionKey: "Enter a password."])
        }
        return .login(password: pw)
    }

    private static func slug(_ email: String) -> String {
        let s = email.lowercased().map { ($0.isLetter || $0.isNumber) ? String($0) : "_" }.joined()
        return s.isEmpty ? "account" : s
    }

    /// Run Google's browser consent flow (PKCE + loopback — see OAuthService)
    /// against whichever client resolves for `server`: the user's own on the
    /// Gmail server, or an embedded one in an official build. Throws so `save`
    /// can surface the reason and keep the form open.
    private func performGoogleSignIn(server: MailServer) async throws {
        guard let creds = state.oauthClient(for: server) else {
            throw NSError(domain: "Vireo", code: 4, userInfo: [NSLocalizedDescriptionKey:
                "No Google OAuth client. Add a client ID and secret, or use an app password."])
        }
        _ = try await state.oauth.signIn(email: draft.address,
                                         clientID: creds.id, clientSecret: creds.secret)
    }
}
