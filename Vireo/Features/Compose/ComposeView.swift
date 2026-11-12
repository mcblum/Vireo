import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// An in-progress message. Reference type so the editor and the window edit it
/// in place. Body is the rich NSAttributedString the editor mutates.
final class ComposeDraft: ObservableObject, Identifiable {
    let id: UUID
    @Published var to: [EmailAddress]
    @Published var cc: [EmailAddress]
    @Published var bcc: [EmailAddress]
    /// Mailing-list chips (0.0.69), one array per field beside the address
    /// arrays — a "Book Club" chip IS the ref, and stays a ref until send:
    /// membership resolves at assembly time (`OutgoingContent.outgoing`), so
    /// roster edits reach every draft and scheduled send still carrying it.
    @Published var toLists: [MailingListRef] = []
    @Published var ccLists: [MailingListRef] = []
    @Published var bccLists: [MailingListRef] = []
    @Published var showCc: Bool
    @Published var showBcc: Bool
    @Published var subject: String { didSet { refreshAttachmentReminder() } }
    @Published var body: NSAttributedString { didSet { refreshAttachmentReminder() } }
    /// HTML MODE (0.0.81). Non-nil = this draft's body is raw HTML the user
    /// edits as source, not the constrained rich text in `body` — the escape
    /// hatch for a designed email (a template exported from a mail designer,
    /// or hand-written markup) that the editor's small vocabulary can't
    /// express. `body` is left alone and ignored while this is set, so
    /// clearing it returns the draft to the ordinary editor with whatever the
    /// rich body held.
    ///
    /// Deliberately NOT a second editor mode inside RichTextController: the
    /// compose vocabulary stays closed (DESIGN.md "Compose"), and HTML arrives
    /// as an opaque payload the composer previews rather than parses.
    @Published var htmlBody: String? { didSet { refreshAttachmentReminder() } }
    @Published var fromAddress: String?   // sending account (nil = default)
    /// The send-as identity address when the From picker chose one of the
    /// account's identities (see `Account.Identity`); nil = the account's own
    /// address. A stale value (identity deleted since the draft was saved)
    /// falls back to the account's own address at send (`outgoingFrom(as:)`).
    @Published var fromIdentity: String?
    @Published var attachments: [ComposeAttachment] = [] { didSet { refreshAttachmentReminder() } }
    /// A forwarded HTML original, carried opaquely — appended verbatim below
    /// the user's text at send, never flattened into the editor. Published so
    /// the composer's "forwarding the original" band tracks it. See
    /// ForwardedOriginal for the why.
    @Published var forwardedOriginal: ForwardedOriginal? { didSet { refreshAttachmentReminder() } }
    var inReplyTo: String?
    var references: [String]
    /// The server/maildir draft this session was opened from, when its
    /// Message-ID ISN'T ours (another client wrote it — see `DraftOpener`).
    /// Vireo re-saves under its own stable id, so the foreign original must be
    /// superseded — deleted from the server Drafts folder and the local
    /// maildir — after the first successful re-save and on send/discard
    /// (`AppState.supersedeOrigin`). Vireo-authored drafts don't need this:
    /// their embedded UUID makes every save/delete hit the same server copy.
    struct Origin {
        let messageID: String
        /// The account whose Drafts folder held it at open time — deletion
        /// targets THIS account even if the user switches From mid-edit.
        let accountAddress: String?
    }
    var origin: Origin?
    /// A send that failed after the composer closed (see `AppState.performSend`) —
    /// the composer reopens with this in its status line. Cleared on the next Send.
    @Published var sendError: String?

    // Transient drag-and-drop state, shared by both drop paths (the AppKit text
    // view in a standalone window, and the app-root SwiftUI target for the
    // slide-in panel — needed because an embedded NSViewRepresentable breaks
    // SwiftUI drop hit-testing inside an overlay). The compose overlay renders
    // from these; the drop targets write them.
    @Published var dragTargeted = false              // a file is over the editor
    @Published var dragOverBody = true               // current zone: body (inline) vs attach band
    @Published var dragIsImage = false               // dragged item is an image (→ offer inline)
    var dragSuppressed = false                        // ignore stray updates after a drop
    var editorFrame: CGRect = .zero                  // editor area, in "composeDrop" space
    var dropHandler: (([URL], CGPoint) -> Void)?     // set by ComposeView, called by the panel target
    /// A recipient pill being dragged between To / Cc / Bcc (RecipientDrag.swift).
    /// On the draft, not the view, because the drop lands on the panel / window
    /// surface, outside ComposeView.
    let recipientDrag = RecipientDragState()

    /// Nothing worth keeping — used to drop blank drafts on minimize. A carried
    /// forward original counts as content: it lives outside the body text.
    var isEmpty: Bool {
        to.isEmpty && cc.isEmpty && bcc.isEmpty && allListRefs.isEmpty && attachments.isEmpty &&
        forwardedOriginal == nil &&
        subject.trimmingCharacters(in: .whitespaces).isEmpty &&
        (htmlBody?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) &&
        body.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// True while the draft's body is raw HTML (see `htmlBody`). The composer
    /// swaps the editor for the source/preview pair; the send path takes the
    /// HTML verbatim.
    var isHTMLMode: Bool { htmlBody != nil }

    /// Every list chip on the draft, across all three fields.
    var allListRefs: [MailingListRef] { toLists + ccLists + bccLists }

    /// Plain text of the auto-inserted furniture — caret paragraphs, signature,
    /// and (reply/forward) the attribution + quoted history — captured at draft
    /// creation. The blank-send check compares against this. Nil = unknown
    /// (a draft resumed from disk): only a genuinely empty body reads as blank.
    var prefillFurniturePlain: String? { didSet { refreshAttachmentReminder() } }
    /// A template queued for insertion when the composer appears — the MCP
    /// compose-with-template path (`AppState.newDraft(applying:)`). Transient
    /// and non-Codable like `prefillFurniturePlain`: a draft saved and resumed
    /// mid-flight simply loses the pending insert. ComposeView's onAppear
    /// consumes it through the shipped `insertTemplate` path.
    var pendingTemplateID: UUID?
    /// Attachments staged by the prefill (a forward's carried files). Not "new"
    /// to the blank-send check — only user-added files rescue a textless send.
    var prefillAttachmentIDs: Set<UUID> = []

    /// Capture the just-assembled body as the prefill baseline. Call at draft
    /// creation, BEFORE the user can type.
    func markBodyAsPrefill() { prefillFurniturePlain = body.string }

    /// Deliberately-empty sends (the unsubscribe-by-mail compose) skip the
    /// blank-send confirmation.
    var allowsBlankSend = false

    // MARK: - Forgotten attachment (AttachmentIntent)

    /// The phrase in the user's own words that promised a file, while no file
    /// is staged — nil the moment one is, or when nothing promised. Drives BOTH
    /// the composer's reminder band and the send confirmation. Stored rather
    /// than computed: `body` republishes on every keystroke, and the view reads
    /// this on every render, so the scan runs once per edit instead of once per
    /// render. Kept current by the `didSet`s on every input it depends on.
    @Published private(set) var missingAttachmentPhrase: String?

    /// The user waved the reminder past at Send — don't ask twice for the same
    /// draft. Reset when the promise is newly kept and re-broken, so a second
    /// forgotten file in a long editing session still warns.
    var attachmentWarningAcknowledged = false

    // MARK: - Inline image metadata (privacy band)

    /// Ship inline images with their metadata intact instead of the default
    /// strip — the "Keep Metadata" choice on the composer's metadata band.
    /// Per-draft and off by default; threaded into OutgoingContent.assemble.
    @Published var preserveImageMetadata = false

    /// Send Later's fire date (0.0.55). Set = this draft is scheduled: it
    /// lives in ScheduledSendEngine (never pendingSends until fire time) and
    /// its DraftStore record routes to the Scheduled nest, not the pill tray.
    /// Cleared on cancel-back-to-draft and on edit (Gmail model: opening a
    /// scheduled draft cancels its schedule).
    @Published var scheduledAt: Date?

    /// Union of the identifying-metadata labels ("location", "camera details",
    /// "capture date") across the body's inline images — non-empty shows the
    /// band. Stored, not computed, for the same reason as
    /// `missingAttachmentPhrase`; per-cid cache so each image is inspected once,
    /// not once per keystroke.
    @Published private(set) var imageMetadataSummary: [String] = []
    private var metadataScanCache: [String: [String]] = [:]

    private func refreshImageMetadataSummary() {
        var labels: [String] = []
        body.enumerateAttribute(.pmInlineImage, in: NSRange(location: 0, length: body.length)) { value, _, _ in
            guard let img = value as? PMInlineImage else { return }
            let found = metadataScanCache[img.cid] ?? {
                let scanned = InlineImageSizing.metadataSummary(in: img.data)
                metadataScanCache[img.cid] = scanned
                return scanned
            }()
            for label in found where !labels.contains(label) { labels.append(label) }
        }
        if labels != imageMetadataSummary { imageMetadataSummary = labels }
    }

    /// Anything a recipient would see as an enclosure: a staged file, an image
    /// pasted into the body, or a forward's carried original.
    var carriesSomething: Bool {
        !attachments.isEmpty || forwardedOriginal != nil || hasInlineImage
    }

    private var hasInlineImage: Bool {
        var found = false
        body.enumerateAttribute(.pmInlineImage, in: NSRange(location: 0, length: body.length)) { value, _, stop in
            if value != nil { found = true; stop.pointee = true }
        }
        return found
    }

    /// Recompute the reminder. Called from the `didSet` of every input.
    func refreshAttachmentReminder() {
        refreshImageMetadataSummary()   // same trigger set; per-cid cached
        guard !carriesSomething else {
            if missingAttachmentPhrase != nil { attachmentWarningAcknowledged = false }
            missingAttachmentPhrase = nil
            return
        }
        let authored = AttachmentIntent.authoredText(in: body, furniture: prefillFurniturePlain)
        missingAttachmentPhrase = AttachmentIntent.promisedFile(in: subject + "\n" + authored)
    }

    /// TRUE when sending this draft would deliver nothing of the user's own:
    /// no attachments beyond the prefill's, and body text that is (ignoring
    /// whitespace) just the prefilled furniture or a trimmed-down remainder of
    /// it — quoted replies, signature, blank lines. Word-subsequence rather
    /// than equality, so deleting part of the quote doesn't read as authored
    /// text, while any typed word (or a pasted inline image) does.
    var isBlankSend: Bool {
        guard !allowsBlankSend else { return false }
        guard !attachments.contains(where: { !prefillAttachmentIDs.contains($0.id) }) else { return false }
        let bodyWords = Self.contentWords(body.string)
        if bodyWords.isEmpty { return true }
        guard let furniture = prefillFurniturePlain else { return false }
        return Self.isWordSubsequence(bodyWords, of: Self.contentWords(furniture))
    }

    static func contentWords(_ s: String) -> [String] {
        s.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }
    }

    static func isWordSubsequence(_ needle: [String], of haystack: [String]) -> Bool {
        var matched = 0
        for word in haystack where matched < needle.count {
            if needle[matched] == word { matched += 1 }
        }
        return matched == needle.count
    }

    init(id: UUID = UUID(), to: [EmailAddress] = [], cc: [EmailAddress] = [],
         bcc: [EmailAddress] = [], subject: String = "",
         body: NSAttributedString = NSAttributedString(string: ""),
         fromAddress: String? = nil, fromIdentity: String? = nil,
         inReplyTo: String? = nil, references: [String] = []) {
        self.id = id
        self.to = to
        self.cc = cc
        self.bcc = bcc
        self.showCc = !cc.isEmpty
        self.showBcc = !bcc.isEmpty
        self.subject = subject
        self.body = body
        self.fromAddress = fromAddress
        self.fromIdentity = fromIdentity
        self.inReplyTo = inReplyTo
        self.references = references
        // didSet doesn't fire for assignments in init — seed it once here so a
        // draft that arrives already promising a file (a mailto body, a resumed
        // draft) shows its reminder without waiting for the first keystroke.
        refreshAttachmentReminder()
    }
}

/// A file staged on an outgoing message (held in memory until send).
struct ComposeAttachment: Identifiable, Hashable {
    let id = UUID()
    let filename: String
    let mimeType: String
    let data: Data

    init(filename: String, mimeType: String, data: Data) {
        self.filename = filename; self.mimeType = mimeType; self.data = data
    }

    /// Best-effort MIME type from a file URL.
    init?(url: URL) {
        guard let data = try? Data(contentsOf: url) else { return nil }
        self.filename = url.lastPathComponent
        self.data = data
        self.mimeType = (try? url.resourceValues(forKeys: [.contentTypeKey]))?
            .contentType?.preferredMIMEType ?? "application/octet-stream"
    }
}

/// Anchor module 2. The compose surface: recipients, subject, the constrained
/// editor, and send. Presented as a sheet over the main window.
struct ComposeView: View {
    @EnvironmentObject var state: AppState
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var draft: ComposeDraft
    @StateObject private var editor: RichTextController
    /// Autosave-status caption in the top bar (design review, 0.0.76 — see
    /// ComposeSaveStatus.swift). Constructed alongside `editor` in `init`
    /// (same StateObject-from-init-param precedent); seeded honestly for a
    /// resumed draft in `onAppear`, where AppState is reachable.
    @StateObject private var saveStatus: ComposeSaveStatusModel
    @State private var status: String?
    // Typed-but-unchipped recipient text, one per field — owned here so Send
    // can fold a pasted address in without requiring a Return keypress.
    @State private var toInput = ""
    @State private var ccInput = ""
    @State private var bccInput = ""
    @ObservedObject private var recipientDrag: RecipientDragState
    @State private var confirmingDiscard = false
    @State private var confirmingBlankSend = false
    @State private var confirmingMissingAttachment = false
    /// Send Later (0.0.55): a chosen fire date rides here through the
    /// blank-send/missing-attachment confirm round-trips, so "Send Anyway"
    /// resumes the SCHEDULE, not an immediate send. Cleared on completion.
    @State private var pendingScheduleDate: Date?
    @State private var showingCustomSchedule = false
    /// The footer fill flow for a template's unresolved {{variables}} (the
    /// footer ruling — one field at a time, message pane locked). v2 (the
    /// Back ruling): the body REBUILDS from the session-start snapshot +
    /// committed values on every step, so Back and re-answering are pure
    /// recomputes — safe because the pane is locked for the whole session.
    @State private var fillSession: TemplateFillSession?
    @State private var fillIndex = 0
    @State private var fillValues: [String: String] = [:]   // committed, by field id
    @State private var fillDates: [String: Date] = [:]      // raw picks (Back prefill)
    @State private var fillBase = NSAttributedString()      // body at session start
    @State private var fillBaseSubject = ""
    @State private var confirmingPlaceholders = false
    /// Compose assist (writing help): per-composer engine, like the editor
    /// controller — a rewrite in this window must not surface in another.
    @StateObject private var assist = ComposeAssistEngine()
    /// The editor range a running verb was invoked over; Apply replaces it.
    @State private var assistRange: NSRange?
    /// Which free-form verb is collecting its instruction in the popover.
    @State private var assistPrompt: ComposeAssistPromptKind?
    @FocusState private var focusedField: Field?

    /// Height of the bottom "drop to attach" band (and the revealed drawer).
    static let attachBandHeight: CGFloat = 96

    /// Whether a reply/forward composer shows the carried original in a
    /// read-only pane beside the editor (OriginalMessagePane). Sticky across
    /// drafts and shared with the slide-in panel's width arithmetic
    /// (VireoApp reads the same key to widen the panel). Default ON — the
    /// pane exists because the panel covers the reader.
    static let showOriginalKey = "pmComposeShowOriginal"
    @AppStorage(ComposeView.showOriginalKey) private var showOriginalPane = true

    /// True when shown in its own window (no minimize-to-pill / pop-out controls).
    var windowed = false

    /// Dismisses a popped-out compose window from its own Save + Close control.
    /// Unused in the panel, where closing means minimizing to a pill instead.
    @Environment(\.dismissWindow) private var dismissWindow

    /// The original pane's DRAWER SLICE: the exact width the slide-in panel
    /// adds when the pane shows (ComposePanelFrame passes it, derived from
    /// the window). Gating the toggle on this — never on current geometry —
    /// is load-bearing: with the pane hidden the panel sits at column width,
    /// where a pane never fits, and geometry-gating made the toggle hide
    /// itself (pane off → narrow panel → no way back; owner repro
    /// 2026-08-07). nil = a fixed surface (pop-out window): the pane shares
    /// the window's own width instead.
    var paneSliceWidth: CGFloat? = nil

    /// The window this composer lives in, for the menu-routing key-window
    /// guard. Read from the view tree rather than the rich text view, which is
    /// unmounted in HTML mode (see HostWindowReader).
    @State private var hostWindow: NSWindow?

    /// Confirming the one-way trip out of HTML mode (see the alert).
    @State private var leaveHTMLMode = false

    enum Field: Hashable { case to, cc, bcc, subject }

    init(draft: ComposeDraft, windowed: Bool = false, paneSliceWidth: CGFloat? = nil) {
        self.draft = draft
        self.recipientDrag = draft.recipientDrag
        self.windowed = windowed
        self.paneSliceWidth = paneSliceWidth
        _editor = StateObject(wrappedValue: RichTextController(draft: draft))
        _saveStatus = StateObject(wrappedValue: ComposeSaveStatusModel(draft: draft))
    }

    var body: some View {
        // The original-message pane rides LEFT of the compose column when a
        // carried original exists, the toggle is on, and the surface is wide
        // enough that the editor keeps its floor (pure arithmetic in
        // ComposeOriginalPaneLayout — the panel may have widened for us, or
        // this may be a pop-out window at whatever size the user gave it).
        GeometryReader { geo in
            // The drawer slice: the panel passes the exact width it grows by
            // (the frame and this stay in lockstep — the compose column never
            // changes size on toggle); a pop-out window derives a share of
            // its own fixed width. The editor-floor guard keeps a mid-resize
            // frame from crushing the column.
            let slice = paneSliceWidth ?? ComposeOriginalPaneLayout.paneWidth(available: geo.size.width)
            HStack(spacing: 0) {
                if let fwd = draft.forwardedOriginal, showOriginalPane, let slice,
                   geo.size.width - slice - 1 >= ComposeOriginalPaneLayout.editorMin {
                    OriginalMessagePane(fwd: fwd)
                        .frame(width: slice)
                    Divider()
                }
                composeColumn(paneFits: slice != nil)
            }
        }
    }

    private func composeColumn(paneFits: Bool) -> some View {
        VStack(spacing: 0) {
            // Everything above the footer LOCKS during a template fill (the
            // footer ruling: the message pane shows the highlighted blank but
            // can't be clicked into — filling happens in the footer bar). A
            // dim scrim makes the focus shift VISIBLE (field find: without
            // it, the locked pane still read as the active surface).
            VStack(spacing: 0) {
                topBar(showsPaneToggle: draft.forwardedOriginal != nil && paneFits)
                Divider()
                headerFields
                    // The recipient autocomplete hangs BELOW this row as an
                    // overlay — without the lift, the editor's AppKit text
                    // view (a LATER sibling) composites over the dropdown's
                    // lower half and body text reads through it (the message
                    // list's listBar.zIndex lesson, same bug over
                    // ThreadTableView).
                    .zIndex(10)
                Divider()
                // maxWidth pins the row full-width. Without it the ZStack
                // sizes to its widest child, and in HTML mode — where FormatBar
                // is absent — that is the trailing control group, which the
                // parent VStack then centres: the buttons visibly slid to the
                // middle of the bar on switching modes (owner, 2026-09-19).
                ZStack(alignment: .trailing) {
                    // No FormatBar in HTML mode — the format vocabulary acts on
                    // the rich body, which HTML mode is not editing. The
                    // assist/attach controls on the trailing edge stay.
                    if !draft.isHTMLMode { FormatBar(controller: editor) }
                    HStack(spacing: 6) {
                        // The mode switch, in the editor rather than buried in
                        // the Message menu (owner, 2026-09-19 — the menu item
                        // was the only way in, which is no way to find it).
                        //
                        // One icon, not a labelled segmented pair: this is a
                        // rarely-used mode, and two always-lit text segments
                        // sat "a little front and center for something that
                        // doesn't get used that often" (owner, same day). It
                        // reads as the app's other icon actions until it is
                        // ON, when the accent says which mode you're in.
                        HoverIconButton(action: { bodyModeBinding.wrappedValue = !draft.isHTMLMode }) {
                            Image(systemName: "chevron.left.forwardslash.chevron.right")
                                .font(.body)
                                .foregroundStyle(draft.isHTMLMode ? Theme.accent : .secondary)
                        }
                        .help(draft.isHTMLMode
                              ? "Back to the ordinary editor"
                              : "Edit this message as HTML, with a live preview")
                        .accessibilityLabel(draft.isHTMLMode ? "Leave HTML mode" : "Edit as HTML")
                        .accessibilityIdentifier("compose.bodyMode")
                        // Assist rewrites the RICH body; in HTML mode that body
                        // isn't what's on screen, so offering it would edit
                        // something invisible.
                        if state.llm.isComposeConfigured, !draft.isHTMLMode {
                            ComposeAssistMenu(onVerb: runAssist,
                                              onPrompted: { assistPrompt = $0 })
                                .popover(item: $assistPrompt) { kind in
                                    ComposeAssistPromptSheet(kind: kind, onGo: { instruction in
                                        assistPrompt = nil
                                        runAssist(kind == .draft ? .draft(instruction)
                                                                 : .custom(instruction))
                                    }, onCancel: { assistPrompt = nil })
                                }
                        }
                        HoverIconButton(action: pickAttachments) {
                            Image(systemName: "paperclip").font(.body).foregroundStyle(.secondary)
                        }
                        .help("Attach files")
                    }
                    .padding(.trailing, 14)
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
                Divider()
                editorArea
                if assist.phase != .idle {
                    Divider()
                    ComposeAssistBand(engine: assist, onApply: applyAssist)
                }
                if let fwd = draft.forwardedOriginal {
                    Divider()
                    forwardedBand(fwd)
                }
                if !draft.attachments.isEmpty {
                    Divider()
                    attachmentDrawer
                }
                if !draft.imageMetadataSummary.isEmpty {
                    Divider()
                    imageMetadataBand(draft.imageMetadataSummary)
                }
                if let phrase = draft.missingAttachmentPhrase {
                    Divider()
                    missingAttachmentBand(phrase)
                }
            }
            .allowsHitTesting(fillSession == nil)
            .overlay {
                if fillSession != nil {
                    Color.black.opacity(0.22)
                        .transition(.opacity)
                        .allowsHitTesting(false)
                }
            }
            .animation(.easeInOut(duration: 0.15), value: fillSession == nil)
            Divider()
            if let session = fillSession {
                let fieldID = session.fields[fillIndex].id
                TemplateFillBar(session: session, index: fillIndex,
                                committedText: fillValues[fieldID],
                                committedDate: fillDates[fieldID],
                                onCommit: { commitFill($0, rawDate: $1) },
                                onBack: { backFill() },
                                onCancel: { endFill() })
                    // Identity keyed HERE, on the parent: the bar's @State
                    // (typed text, picked date, selection) must reset between
                    // steps — an inner .id can't reset state stored on the
                    // bar itself (field-find: the choice step showed the
                    // previous step's typed text as its "selection").
                    .id(session.fields[fillIndex].id)
                    .animation(.spring(response: 0.3, dampingFraction: 0.85), value: fillIndex)
            } else {
                footer
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear {
            // Honest starting caption for a RESUMED draft (a reopened pill, a
            // foreign/server draft this session was opened from) — it already
            // has a copy somewhere, so "Not saved yet" would be a lie the
            // instant the sheet appears. AppState is only reachable here
            // (onAppear), not from ComposeSaveStatusModel's own init.
            if draft.origin != nil || state.draftStore.exists(draft.id) {
                saveStatus.markAlreadyOnDisk()
            }
            // Start (or refresh) the sending account's writing-style sketch so
            // it's ready by the first sparkle — background lane, local only.
            if state.llm.isComposeConfigured {
                let account = state.accounts.first { $0.id == draft.fromAddress } ?? state.sendingAccount
                state.writingStyle.ensureSketch(for: account?.address)
            }
            // New message → cursor in To. Reply/Forward (To prefilled) → body.
            DispatchQueue.main.async {
                if draft.to.isEmpty { focusedField = .to } else { editor.focus() }
                // MCP compose-with-template (AppState.newDraft(applying:)):
                // the deferred insert runs HERE, after the focus hop and after
                // slashTemplateProvider injection below, through the SAME
                // insertTemplate path the slash menu uses — embeds, auto-vars,
                // only-empty prefill rules, and the footer fill flow all
                // apply. Deliberately NOT requestedTemplateInsertID: that
                // onChange demands the key window, racy for an MCP-opened
                // draft. Cleared first so a re-appear never double-inserts.
                if let pending = draft.pendingTemplateID {
                    draft.pendingTemplateID = nil
                    if let tpl = state.templates.first(where: { $0.id == pending }) {
                        insertTemplate(tpl, state: state, controller: editor)
                    }
                }
            }
            // Compose templates ride the slash menu (0.0.55) — injected HERE,
            // composer-only: the Signature/Template editors build their own
            // controllers and leave the provider nil (no recursion). Evaluated
            // at menu-open, so the list is always live. Variables (ruled
            // 2026-07-30): auto values resolve silently from the draft;
            // unresolved custom fields raise the fill-in sheet first.
            editor.slashTemplateProvider = { [weak state] in
                guard let state else { return [] }
                return state.templates.map { tpl in
                    // The subtitle slot carries a body preview instead of the
                    // literal word "Template" — the Templates group header
                    // already says what these rows are (design review,
                    // 0.0.76: preview longer templates; drop restated labels).
                    // Every body read goes through templateBody(id:) — it's
                    // the live in-session edit when the Templates pane is
                    // open, else the loaded copy (AppState convention).
                    let preview = TemplatePreview.preview(of: (state.templateBody(id: tpl.id) ?? tpl.body).string)
                    return SlashCommand(id: "template-\(tpl.id.uuidString)",
                                 title: tpl.name, subtitle: preview.isEmpty ? nil : preview,
                                 icon: "doc.text", group: .templates, keywords: tpl.slashKeywords,
                                 run: { controller in
                                     insertTemplate(tpl, state: state, controller: controller)
                                 })
                }
            }
        }
        // LIVE auto-variable resolution: a template inserted before the
        // recipient exists leaves {{to.first}}/{{to.name}} visible in the
        // body — the moment a recipient lands (or changes while tokens
        // remain), they become the actual text, so the user sees exactly
        // what will send. Once resolved they're plain text; later recipient
        // changes don't rewrite prose (replaceToken no-ops without tokens).
        .onChange(of: draft.to) { resolveAutoTokens() }
        // Message ▸ Insert Template: every live ComposeView sees the intent;
        // only the composer in the KEY window consumes it (panel = main
        // window; pop-outs = their own), so the menu always targets what the
        // user is looking at.
        .onChange(of: state.requestedTemplateInsertID) {
            guard let id = state.requestedTemplateInsertID,
                  let tpl = state.templates.first(where: { $0.id == id }),
                  hostWindow?.isKeyWindow == true,
                  windowed || state.composeDraft?.id == draft.id else { return }
            state.requestedTemplateInsertID = nil
            insertTemplate(tpl, state: state, controller: editor)
        }
        // Message ▸ Edit as HTML: same key-window routing. Seeds the source
        // from what the rich editor already holds, so the switch shows your own
        // message as markup rather than an empty pane — the serializer output
        // IS what would have gone out a moment ago.
        .onChange(of: state.requestedEditAsHTMLToken) {
            guard state.requestedEditAsHTMLToken != nil, !draft.isHTMLMode,
                  hostWindow?.isKeyWindow == true,
                  windowed || state.composeDraft?.id == draft.id else { return }
            state.requestedEditAsHTMLToken = nil
            draft.htmlBody = RichTextSerializer.html(from: draft.body)
        }
        // Leaving HTML mode reads the markup BACK into the rich editor, so
        // edits made as HTML aren't silently thrown away. It is lossy by
        // construction — the editor's vocabulary is closed, so a table or a
        // background colour has nowhere to land — hence the confirm, worded
        // like the quote-melt's one-way warning.
        .background(HostWindowReader { hostWindow = $0 }.frame(width: 0, height: 0))
        .alert("Go back to the rich text editor?", isPresented: $leaveHTMLMode) {
            Button("Cancel", role: .cancel) { }
            Button("Go Back") { returnToRichEditor() }
        } message: {
            Text("Your HTML comes back as editable text. Anything the editor can't express — tables, colours, custom spacing — won't survive the trip.")
        }
        // Message ▸ Add Mailing List: same key-window routing — the chip
        // lands in To (dedup by id; a chip you already placed stays put).
        .onChange(of: state.requestedMailingListInsertID) {
            guard let id = state.requestedMailingListInsertID,
                  let list = state.mailingLists.list(id: id),
                  hostWindow?.isKeyWindow == true,
                  windowed || state.composeDraft?.id == draft.id else { return }
            state.requestedMailingListInsertID = nil
            guard !draft.allListRefs.contains(where: { $0.id == list.id }) else { return }
            draft.toLists.append(list.ref)
        }
    }

    private var title: String {
        if draft.inReplyTo != nil { return "Reply" }
        if draft.subject.lowercased().hasPrefix("fwd:") { return "Forward" }
        return "New Message"
    }

    private func topBar(showsPaneToggle: Bool) -> some View {
        HStack(spacing: 14) {
            // The original-message pane's toggle — a sidebar-style control at
            // the bar's leading edge, right beside the pane it governs. THE
            // way back after hiding the pane (a band-level button below the
            // editor proved undiscoverable — owner, 2026-08-07). Only offered
            // when a pane would actually fit at the current width.
            if showsPaneToggle {
                HoverIconButton(action: { showOriginalPane.toggle() }) {
                    Image(systemName: "sidebar.left").font(.body)
                        .foregroundStyle(showOriginalPane ? Theme.accent : Color.secondary)
                }
                .help(showOriginalPane ? "Hide the original message" : "Show the original message")
                .accessibilityLabel(showOriginalPane ? "Hide the original message" : "Show the original message")
            }
            // Title and caption sit on ONE baseline. Centre-aligning two
            // different type sizes left the caption floating mid-cap beside
            // the headline (owner, 2026-09-19); their own HStack keeps the
            // outer row centred for the icon buttons, which a baseline
            // alignment would drag out of place.
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(title).font(.headline)
                // Draft-safety caption (design review, 0.0.76: "I don't see a
                // Saved to Drafts state... users should feel confident leaving
                // a half-written message"). Quiet secondary caption normally;
                // the rare failed-save case gets the same amber the rest of
                // the app uses for "worth a glance, not an error"
                // (missingAttachmentBand).
                Text(saveStatus.label())
                    .font(.caption)
                    .foregroundStyle(saveStatus.isFailed ? Theme.flag : Color.secondary)
                    .fixedSize()
                    .accessibilityIdentifier("compose.saveStatus")
            }
            Spacer()
            // Only the pop-out lives up here now (owner, 2026-09-19). Save +
            // Close moved down beside Send, where the decisions about what
            // happens to this draft belong together — it sat alone at the top
            // opposite the title, which read as window chrome rather than an
            // action on the message.
            if !windowed {
                HoverIconButton(action: {
                    if let id = state.popOutCompose() { openWindow(id: "compose", value: id) }
                }) {
                    // The standard opens-in-new glyph (up-forward arrow in a
                    // square) — "macwindow" read as a generic window, not as
                    // "this pops out" (owner request).
                    Image(systemName: "arrow.up.forward.square").font(.body).foregroundStyle(.secondary)
                }
                .help("Open in separate window")
                .accessibilityLabel("Open in separate window")
            }
        }
        .padding(.horizontal, 24)
        // Pinned to the app-wide bar height (the reader toolbar / list search
        // header height) so this bar and the original pane's header read as
        // ONE continuous bar across the divider (owner request 2026-08-07).
        .frame(height: Theme.toolbarHeight)
    }

    private var headerFields: some View {
        let fromOptions = FromOptions.options(for: state.accounts)
        return VStack(spacing: 0) {
            // One account with no identities = one option → no picker. Any
            // second option — another account OR a send-as identity — earns it.
            if fromOptions.count > 1 {
                HStack(spacing: 0) {
                    Text("From").foregroundStyle(.secondary).frame(width: 56, alignment: .leading)
                    Picker("", selection: Binding(
                        get: {
                            FromOptions.selected(in: fromOptions,
                                                 accountAddress: draft.fromAddress ?? state.sendingAccount?.address,
                                                 identityAddress: draft.fromIdentity)
                            ?? fromOptions[0]
                        },
                        set: { option in
                            draft.fromAddress = option.accountAddress
                            draft.fromIdentity = option.identityAddress
                        }
                    )) {
                        // Sections mirror the sidebar's ACCOUNT GROUPS, not one
                        // heading per account — per-account headings doubled
                        // every row and made ten accounts read as twenty lines
                        // (owner, 2026-07-29). No groups defined → one flat list.
                        if state.groups.isEmpty {
                            ForEach(fromOptions) { option in
                                Text(option.display).tag(option)
                            }
                        } else {
                            ForEach(state.groups) { group in
                                Section(group.name) {
                                    ForEach(FromOptions.options(for: state.accounts(in: group))) { option in
                                        Text(option.display).tag(option)
                                    }
                                }
                            }
                            let ungrouped = FromOptions.options(for: state.ungroupedAccounts)
                            if !ungrouped.isEmpty {
                                Section(state.groups.isEmpty ? "" : "Other") {
                                    ForEach(ungrouped) { option in
                                        Text(option.display).tag(option)
                                    }
                                }
                            }
                        }
                    }
                    .labelsHidden()
                    .fixedSize()           // size to content so it stays left, not centered
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 24).padding(.vertical, 11)
                Divider()
            }
            HStack(alignment: .top) {
                recipientField(.to, recipients: $draft.to, listRefs: $draft.toLists, input: $toInput)
                if !ccRowVisible {
                    Button("Cc") { draft.showCc = true }.buttonStyle(.link).font(.caption).padding(.top, 4)
                }
                if !bccRowVisible {
                    Button("Bcc") { draft.showBcc = true }.buttonStyle(.link).font(.caption).padding(.top, 4)
                }
            }
            .padding(.horizontal, 24).padding(.vertical, 9)
            .recipientDropTarget(.to, drag: recipientDrag)
            .fieldRowHitArea { focusedField = .to }
            .zIndex(3)   // keep the autocomplete dropdown above the rows below
            if ccRowVisible {
                Divider()
                recipientField(.cc, recipients: $draft.cc, listRefs: $draft.ccLists, input: $ccInput)
                    .padding(.horizontal, 24).padding(.vertical, 9)
                    .recipientDropTarget(.cc, drag: recipientDrag)
                    .fieldRowHitArea { focusedField = .cc }
                    .zIndex(2)
            }
            if bccRowVisible {
                Divider()
                recipientField(.bcc, recipients: $draft.bcc, listRefs: $draft.bccLists, input: $bccInput)
                    .padding(.horizontal, 24).padding(.vertical, 9)
                    .recipientDropTarget(.bcc, drag: recipientDrag)
                    .fieldRowHitArea { focusedField = .bcc }
                    .zIndex(1)
            }
            Divider()
            HStack {
                Text("Subject").foregroundStyle(.secondary).frame(width: 56, alignment: .leading)
                TextField("", text: $draft.subject).textFieldStyle(.plain).font(Theme.subject)
                    .focused($focusedField, equals: .subject)
            }
            .padding(.horizontal, 24).padding(.vertical, 11)
            .fieldRowHitArea { focusedField = .subject }
        }
        // FULL WIDTH — deliberately NOT capped (owner ruling, 2026-09-16).
        // 0.0.76's design review put the header under the same readable-width
        // cap as the body; that is a reading measure, and these are fields.
        // Recipients wrap, so a long To list needs every point the panel has
        // rather than stacking into extra rows beside empty space — and the
        // cap left the row RULES capped too, so Subject's full-width rule (the
        // chrome divider below) didn't line up with From's and To's. The cap
        // now applies to the editor body alone; see ComposeContentWidth.swift.
    }

    /// A hidden Cc / Bcc row opens while a pill is being dragged, so there is
    /// somewhere to drop it; it stays open only if the drop lands there.
    private var ccRowVisible: Bool { draft.showCc || recipientDrag.isActive }
    private var bccRowVisible: Bool { draft.showBcc || recipientDrag.isActive }

    private func recipientField(_ row: RecipientSlot, recipients: Binding<[EmailAddress]>,
                                listRefs: Binding<[MailingListRef]>,
                                input: Binding<String>) -> RecipientTokenField {
        RecipientTokenField(lists: state.mailingLists, label: row.label,
                            recipients: recipients, listRefs: listRefs,
                            input: input, focus: $focusedField, row: row,
                            drag: recipientDrag,
                            draftElsewhere: draft.recipientBuckets.recipients(outside: row),
                            onMove: { item, target in draft.move(item, to: target) })
    }

    /// Drives the toolbar's code-icon mode toggle. Entering HTML mode is
    /// immediate and seeded from what the rich editor holds; LEAVING is lossy
    /// against the closed vocabulary, so it raises a confirm and the icon
    /// stays lit until that is answered — a control that flipped back after a
    /// Cancel would read as a glitch.
    private var bodyModeBinding: Binding<Bool> {
        Binding(get: { draft.isHTMLMode },
                set: { wantsHTML in
                    guard wantsHTML != draft.isHTMLMode else { return }
                    if wantsHTML {
                        draft.htmlBody = RichTextSerializer.html(from: draft.body)
                    } else {
                        leaveHTMLMode = true
                    }
                })
    }

    /// HTML mode → rich editor. Reads the markup back through
    /// RichTextDeserializer (the same path a server-side draft resumes
    /// through) so HTML edits aren't discarded, then clears the mode. A body
    /// the deserializer can't parse at all leaves the rich body untouched
    /// rather than blanking the draft.
    private func returnToRichEditor() {
        if let html = draft.htmlBody,
           let parsed = RichTextDeserializer.attributedString(fromHTML: html) {
            draft.body = parsed
        }
        draft.htmlBody = nil
        // No explicit reload: leaving HTML mode rebuilds RichTextView, whose
        // makeNSView seeds the storage from `controller.initialBody` — the
        // draft body we just replaced.
    }

    private var editorArea: some View {
        Group {
            if draft.isHTMLMode {
                HTMLSourceEditor(draft: draft)
            } else {
                richEditorArea
            }
        }
    }

    private var richEditorArea: some View {
        ZStack(alignment: .topLeading) {
            RichTextView(
                controller: editor,
                attachBandHeight: Self.attachBandHeight,
                onDragChange: { active, body, isImage in
                    draft.dragTargeted = active; draft.dragOverBody = body; draft.dragIsImage = isImage
                },
                onInlineImage: { data, mime in editor.insertImage(data: data, mimeType: mime) },
                onAttach: { att in draft.attachments.append(att) },
                dropZones: draft.dragTargeted
                    ? .init(isImage: draft.dragIsImage, overBody: draft.dragOverBody,
                            attachBandHeight: Self.attachBandHeight)
                    : nil)
            // Placeholder only in the empty body state — once a block (code, quote,
            // a list…) is active the caret is styled/indented and the placeholder
            // would overlap it.
            if draft.body.length == 0 && editor.activeBlock == .body {
                // Discovery cue (design review, 0.0.76): the slash menu has no
                // other hint it exists — the empty state is the one moment
                // every composer session passes through, so it carries the tip.
                Text("Write your message… Type / for formatting, emoji and templates")
                    .foregroundStyle(.tertiary).font(Theme.body)
                    .padding(.horizontal, 25).padding(.vertical, 18)
                    .allowsHitTesting(false)
            }
            // Caret-anchored editor overlays. Origin matches the editor content's
            // top-leading, which is the coordinate space the controller reports
            // caret rects in.
            SlashCommandMenu(controller: editor)
            EmojiPickerMenu(controller: editor)
            LinkEntryField(controller: editor)
        }
        // Record the editor area's frame in the panel's coordinate space so the
        // app-root drop target (the only one that fires inside the overlay) can
        // tell whether a drop landed on the body (inline) or the attach band.
        .background(GeometryReader { g in
            Color.clear
                .onAppear { draft.editorFrame = g.frame(in: .named("composeDrop")) }
                .onChange(of: g.frame(in: .named("composeDrop"))) { draft.editorFrame = $0 }
        })
        .onAppear { installPanelDropHandler() }
        .animation(.easeOut(duration: 0.15), value: draft.dragTargeted)
        .animation(.easeOut(duration: 0.12), value: draft.dragOverBody)
        // Readable-width cap — the editor body ONLY; the header fields above
        // are full width (ComposeContentWidth.swift). Applied LAST, after the
        // drop-frame GeometryReader: `draft.editorFrame` then reports the
        // actual (narrower, flush-left) editor bounds, so the panel's drop
        // delegate and the text view's own drop-zone painting agree on where
        // "over the body" ends — no separate hit-test math to keep in sync.
        // The alignment rides through that for free: the GeometryReader
        // measures wherever the frame puts the editor, so moving the column
        // from centered to leading needs no change to the drop math.
        .frame(maxWidth: Theme.composeContentMaxWidth, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Routes a drop that the app-root target captured (slide-in panel case) back
    /// into this draft: images on the body go inline, everything else attaches.
    private func installPanelDropHandler() {
        draft.dropHandler = { [weak draft] urls, location in
            guard let draft else { return }
            let f = draft.editorFrame
            // Body = inside the editor area but above the bottom attach band.
            let toBody = f.contains(location) && location.y < f.maxY - Self.attachBandHeight
            // Read the dropped files off main (#21) — attachments run to MBs —
            // then insert them on main, in drop order.
            Task { @MainActor in
                let files = await Task.detached(priority: .userInitiated) { Self.readDroppedFiles(urls) }.value
                for file in files {
                    if toBody, file.mime.hasPrefix("image/") {
                        editor.insertImage(data: file.data, mimeType: file.mime)
                    } else {
                        draft.attachments.append(ComposeAttachment(filename: file.name,
                                                                   mimeType: file.mime, data: file.data))
                    }
                }
            }
        }
    }

    /// Bytes + MIME type of each readable dropped file, in order. Never on main.
    nonisolated private static func readDroppedFiles(_ urls: [URL]) -> [(name: String, mime: String, data: Data)] {
        urls.compactMap { url in
            guard let data = try? Data(contentsOf: url) else { return nil }
            let mime = (try? url.resourceValues(forKeys: [.contentTypeKey]))?
                .contentType?.preferredMIMEType ?? "application/octet-stream"
            return (url.lastPathComponent, mime, data)
        }
    }

    /// Stand-in for the carried original of a forward or reply. The message
    /// itself rides the draft verbatim (HTML + inline images — see
    /// ForwardedOriginal) and is appended below the user's text at send; it
    /// can't be rendered editable in the constrained editor, and a live web
    /// view inside the composer would reintroduce the WebKit cursor fight the
    /// reader-snapshot mechanism exists to avoid
    /// (MailWebView.setCoveredByOverlay). So: a quiet band that says what's
    /// going out. A reply quote additionally offers the one-way "Edit as text"
    /// melt (0.0.55 ruling) — trimming the quote costs its formatting and
    /// images, exactly like the search bar's chip melt.
    private func forwardedBand(_ fwd: ForwardedOriginal) -> some View {
        let isQuote = fwd.kind == .replyQuote
        return HStack(spacing: 10) {
            Image(systemName: isQuote ? "arrowshape.turn.up.left" : "arrowshape.turn.up.right")
                .font(.body).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(isQuote ? "Quoting the original message" : "Forwarding the original message")
                    .font(.callout)
                Text("\(fwd.subject.isEmpty ? "(no subject)" : fwd.subject) — \(fwd.fromDisplay), \(fwd.date.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            if isQuote {
                Button("Edit as Text") { meltQuote(fwd) }
                    .buttonStyle(.bordered)
                    .onContinuousHover { phase in
                        if case .active = phase { NSCursor.pointingHand.set() } else { NSCursor.arrow.set() }
                    }
                    .help("Turn the quote into editable text so you can trim it. One-way: the original's formatting and images won't be restored.")
            }
        }
        .padding(.horizontal, 24).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.05))
        .help(isQuote
              ? "The message you're replying to is quoted below your text exactly as you received it — formatting and images intact."
              : "The original email is included below your text exactly as you received it — formatting and images intact.")
    }

    /// The one-way melt: the carried original becomes an editable plain-text
    /// quote appended below the user's text, and the band disappears. Goes
    /// through the editor controller like every programmatic mutation (same
    /// undo posture as slash commands: not individually undoable).
    private func meltQuote(_ fwd: ForwardedOriginal) {
        editor.appendMeltedQuote(DraftBody.meltedQuote(from: fwd))
        draft.forwardedOriginal = nil
    }

    // MARK: - Compose assist

    /// Kick off a writing verb. Rewrites capture their target range NOW —
    /// the selection, or the whole draft body when nothing is selected — so
    /// the proposal knows what Apply replaces even if the caret moves while
    /// the model runs. Draft targets the caret.
    private func runAssist(_ verb: ComposeAssistEngine.Verb) {
        if verb.replacesInput {
            let ns = (editor.textView?.string ?? "") as NSString
            let range = RichTextController.clamped(editor.rewriteTargetRange(),
                                                   toLength: ns.length)
            let text = ns.substring(with: range)
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                status = "Nothing to work on yet — use Draft… to write from scratch."
                return
            }
            assistRange = range
            assist.run(verb, on: text, context: assistContext, config: state.llm)
        } else {
            assistRange = editor.textView.map { NSRange(location: $0.selectedRange().location, length: 0) }
            assist.run(verb, on: "", context: assistContext, config: state.llm)
        }
    }

    /// Apply the current proposal into the editor at the captured range
    /// (clamped inside the controller — the user may have edited meanwhile).
    private func applyAssist() {
        guard case .proposal(let p) = assist.phase else { return }
        let fallback = editor.textView?.selectedRange() ?? NSRange(location: 0, length: 0)
        editor.applyAssistText(p.text, in: assistRange ?? fallback)
        assist.clear()
        assistRange = nil
    }

    private var assistContext: ComposeAssistEngine.Context {
        // The sender is whoever this draft's From line says — the sending
        // account (or identity) resolved exactly as the Outbox resolves it,
        // so the model refers to the user by the name recipients will see.
        let account = state.accounts.first { $0.id == draft.fromAddress } ?? state.sendingAccount
        let sender = account?.outgoingFrom(as: draft.fromIdentity).name?
            .trimmingCharacters(in: .whitespaces)
        // The message being answered: the carried original's readable
        // flattening (replies AND forwards). Plain-text replies carry their
        // quote in the editor body instead — draftSoFar covers those.
        let original = draft.forwardedOriginal.map {
            "From: \($0.fromDisplay)\nSubject: \($0.subject)\n\n\($0.plain)"
        }
        let bodyText = editor.textView?.string.trimmingCharacters(in: .whitespacesAndNewlines)
        return .init(senderName: (sender?.isEmpty == false) ? sender : nil,
                     recipientName: draft.to.first.map { $0.name ?? String($0.address.prefix(while: { $0 != "@" })) },
                     subject: draft.subject.isEmpty ? nil : draft.subject,
                     original: original,
                     draftSoFar: (bodyText?.isEmpty == false) ? bodyText : nil,
                     styleSketch: state.writingStyle.sketchLine(for: account?.address))
    }

    /// Announces the default metadata strip whenever a body image carries
    /// identifying metadata, with "Keep Metadata" as the per-draft escape
    /// hatch (Matt's ruling 2026-07-29: stripping user data silently is wrong
    /// even when it's the right default — say so, and let them override).
    /// Quiet styling, not amber: this is disclosure, not a warning.
    private func imageMetadataBand(_ labels: [String]) -> some View {
        let summary = labels.joined(separator: ", ")
        return HStack(spacing: 10) {
            Image(systemName: draft.preserveImageMetadata ? "checkmark.shield" : "shield.slash")
                .font(.body).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(draft.preserveImageMetadata
                     ? "Image metadata will be kept"
                     : "Image metadata is removed when you send").font(.callout)
                Text(draft.preserveImageMetadata
                     ? "This message's images keep their \(summary)."
                     : "An image in this message carries \(summary) — stripped automatically before sending.")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer(minLength: 0)
            Button(draft.preserveImageMetadata ? "Remove Metadata" : "Keep Metadata") {
                draft.preserveImageMetadata.toggle()
            }
            .buttonStyle(.bordered)
            .onContinuousHover { phase in
                if case .active = phase { NSCursor.pointingHand.set() } else { NSCursor.arrow.set() }
            }
        }
        .padding(.horizontal, 24).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.05))
        .help("Vireo strips location and camera metadata from inline images by default. Keep Metadata sends this message's images exactly as they are.")
    }

    /// "You mentioned a file but haven't attached one." Sits directly above the
    /// footer so it's the last thing under the eye before Send, and disappears
    /// the moment a file is staged (`missingAttachmentPhrase` goes nil). Amber
    /// rather than red: this is a reminder, not an error — the send is still
    /// perfectly legal, and the user may well mean it.
    private func missingAttachmentBand(_ phrase: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "paperclip.badge.ellipsis")
                .font(.body).foregroundStyle(Theme.flag)
            VStack(alignment: .leading, spacing: 2) {
                Text("No file is attached").font(.callout)
                Text("You wrote \u{201C}\(phrase)\u{201D} — attach the file before sending, or ignore this.")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer(minLength: 0)
            // Actionable, not a dead label: the fix is one click away.
            Button("Attach Files\u{2026}", action: pickAttachments)
                .buttonStyle(.bordered)
                .onContinuousHover { phase in
                    if case .active = phase { NSCursor.pointingHand.set() } else { NSCursor.arrow.set() }
                }
        }
        .padding(.horizontal, 24).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.flag.opacity(0.12))
    }

    /// Staged attachments, each removable. Wraps to multiple rows when full.
    private var attachmentDrawer: some View {
        FlowLayout(spacing: 8) {
            ForEach(draft.attachments) { att in
                ComposeAttachmentChip(attachment: att) {
                    draft.attachments.removeAll { $0.id == att.id }
                }
            }
        }
        .padding(.horizontal, 24).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.05))
    }

    private var footer: some View {
        HStack {
            // Demoted (design review, 0.0.76): red text + a persistent chip
            // gave a destructive action the same visual weight as Send. Now a
            // quiet secondary control, same chrome as the labeled Close
            // button above — the RED is reserved for the confirmation
            // dialog's actual destructive button below (CLAUDE.md rule 8:
            // never delete without confirming; one `.alert`/confirmationDialog
            // presenter per node — this one is its own).
            ChipActionButton(title: "Discard", systemImage: "trash", showsRestingFill: false) {
                if draft.isEmpty { state.discard(draft) } else { confirmingDiscard = true }
            }
            .foregroundStyle(.secondary)
            // Esc lives on Save + Close while there is something to save, and
            // moves here when there isn't — otherwise disabling that button
            // would take the keyboard's way out of an empty composer with it.
            // The two do the same thing to an empty draft anyway: it leaves,
            // and nothing is kept either way.
            .modifier(CancelActionShortcut(enabled: !windowed && draft.isEmpty))
            .accessibilityIdentifier("compose.discard")
            .confirmationDialog("Discard this draft?", isPresented: $confirmingDiscard, titleVisibility: .visible) {
                Button("Discard Draft", role: .destructive) { state.discard(draft) }
                Button("Keep Editing", role: .cancel) {}
            } message: { Text("The saved draft will be deleted. This can't be undone.") }

            if let status = status ?? draft.sendError {
                Text(status).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
                // Its own node — stacked presenters on ONE view drop all but the
                // last on macOS, and the Send button already carries blank-send.
                .confirmationDialog("Send without the attachment?",
                                    isPresented: $confirmingMissingAttachment,
                                    titleVisibility: .visible) {
                    Button("Attach Files\u{2026}") { pendingScheduleDate = nil; pickAttachments() }
                    Button("Send Anyway") { send(confirmedMissingAttachment: true) }
                    Button("Keep Editing", role: .cancel) { pendingScheduleDate = nil }
                } message: {
                    Text(draft.missingAttachmentPhrase.map {
                        "You wrote \u{201C}\($0)\u{201D}, but nothing is attached."
                    } ?? "Nothing is attached.")
                }
            // A SCHEDULED draft (open without unscheduling — ruling
            // 2026-07-30): the footer says WHEN, offers the explicit outs.
            // Closing the composer just returns it to the Scheduled nest.
            // Design review, 0.0.76: this text — "Sends Tue 9:00 AM" — IS the
            // discoverable "scheduled sending" signal near Send once a draft
            // is booked, so the clock beside it doesn't also need a label.
            if let fireDate = draft.scheduledAt {
                Text("Sends \(SendSchedulePreset.sendsLabel(for: fireDate))")
                    .font(.callout).foregroundStyle(.secondary)
                Button("Cancel Send") { state.unscheduleOpenDraft(draft) }
                    .help("Unschedule — keeps the draft open as an ordinary draft")
            }
            // Save + Close, immediately left of the two send controls (owner,
            // 2026-09-19). It lived in the top bar until 0.0.81, opposite the
            // title, where it read as window chrome; the footer is where this
            // draft's outcomes already are — discard it, schedule it, send it,
            // or put it down and keep it.
            //
            // What it DOES differs by surface and always saves first: the
            // panel minimizes to a pill (`minimizeCompose` saves
            // unconditionally before clearing `composeDraft`), a pop-out
            // dismisses its window down the same path ⌘W takes
            // (ComposeWindowView's onDisappear → `windowClosed`). Esc stays
            // bound to the panel's, where it always was.
            ChipActionButton(title: "Save + Close", systemImage: "tray.and.arrow.down") {
                if windowed {
                    dismissWindow(id: "compose", value: draft.id)
                } else {
                    state.minimizeCompose()
                }
            }
            // An empty draft has nothing to save, and `minimizeCompose` drops
            // it — so pressing a button labelled Save + Close made the whole
            // thing evaporate, which reads as losing something rather than
            // never having had it (owner, 2026-09-20). Off until the draft is
            // worth keeping; Discard beside it is the honest way out of an
            // empty one, and it takes the Esc binding below while this is off.
            // Same ink as Discard at the other end of the footer: these are
            // the two quiet outs, and Save + Close sat brighter than its
            // sibling for no reason (owner, 2026-09-20). Send keeps the weight.
            .foregroundStyle(.secondary)
            .disabled(draft.isEmpty)
            .help(draft.isEmpty
                  ? "Nothing to save yet"
                  : (windowed ? "Save and close — this draft is kept (⌘W)"
                              : "Save and close — this draft is kept (Esc)"))
            .accessibilityLabel("Save and close draft")
            .modifier(CancelActionShortcut(enabled: !windowed && !draft.isEmpty))
            // UI-smoke hook (VireoUITests): Esc routing depends on field focus.
            .accessibilityIdentifier(windowed ? "compose.saveAndClose" : "compose.minimize")

            // Send Later (0.0.55): a TriageMenu (the blessed hover-bg + hand-
            // cursor menu component — Rule #0) beside Send. Presets from
            // SendSchedulePreset (clock-resolved, too-soon options drop out)
            // plus Custom… via the shared DateTimeForm (the Snooze/Remind
            // vocabulary). Local-only semantics stated where the choice is
            // made. On a scheduled draft it RESCHEDULES. Own node for the
            // custom-date popover. A "Schedule" text label rides beside the
            // clock while nothing is booked yet (design review, 0.0.76: an
            // icon-only clock beside Send is easy to miss if it means
            // scheduled sending) — once a draft IS scheduled the "Sends …"
            // text above already carries that job, so the label steps aside.
            TriageMenu(systemName: "clock",
                       help: draft.scheduledAt == nil ? "Send Later\u{2026}" : "Change send time\u{2026}",
                       side: 28,
                       label: draft.scheduledAt == nil ? "Schedule" : nil) {
                ForEach(SendSchedulePreset.available(), id: \.preset) { option in
                    Button("\(option.preset.label)  —  \(SendSchedulePreset.detail(for: option.date))") {
                        schedule(at: option.date)
                    }
                }
                Button("Custom\u{2026}") { showingCustomSchedule = true }
                Divider()
                Text("Sends while Vireo is running")
            }
            .accessibilityLabel(draft.scheduledAt == nil ? "Schedule send" : "Change scheduled send time")
            .popover(isPresented: $showingCustomSchedule, arrowEdge: .bottom) {
                DateTimeForm(
                    title: "Send at",
                    verb: "Schedule",
                    footnote: "Local only — the message sends while Vireo is running.",
                    onCancel: { showingCustomSchedule = false },
                    onPick: { picked in
                        showingCustomSchedule = false
                        schedule(at: picked)
                    })
            }
            // ONE primary-button node whichever state renders, so the
            // blank-send dialog always has its presenter (one per node).
            Group {
                if draft.scheduledAt != nil {
                    Button("Send Now") { sendNow() }
                        .keyboardShortcut(.return, modifiers: .command)
                        .buttonStyle(.borderedProminent)
                } else {
                    Button("Send") { send() }
                        .keyboardShortcut(.return, modifiers: .command)
                        .buttonStyle(.borderedProminent)
                }
            }
                // Own node — stacked presenters on one view drop all but the
                // last on macOS (the workflow-delete lesson).
                .confirmationDialog("Send an empty message?", isPresented: $confirmingBlankSend,
                                    titleVisibility: .visible) {
                    Button("Send Anyway") { send(confirmedBlank: true) }
                    Button("Keep Editing", role: .cancel) { pendingScheduleDate = nil }
                } message: { Text("It adds no text or attachments of its own.") }
        }
        .padding(.horizontal, 24).padding(.vertical, 14)
        // Own node (the one-presenter-per-node rule) — the footer HStack had
        // no presenter; Discard, Spacer, and Send each carry their own.
        .confirmationDialog("Send with unfilled placeholders?",
                            isPresented: $confirmingPlaceholders,
                            titleVisibility: .visible) {
            Button("Send Anyway") {
                send(confirmedBlank: true, confirmedPlaceholders: true)
            }
            Button("Keep Editing", role: .cancel) { pendingScheduleDate = nil }
        } message: {
            Text("The message still contains {{\u{2026}}} placeholders — they'll go out as literal text.")
        }
    }

    private func pickAttachments() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK else { return }
        draft.attachments.append(contentsOf: panel.urls.compactMap(ComposeAttachment.init(url:)))
    }

    private func send(confirmedBlank: Bool = false, confirmedMissingAttachment: Bool = false,
                      confirmedPlaceholders: Bool = false) {
        editor.syncToDraft()
        // Fold any typed-but-unchipped addresses in: pasting into To and hitting
        // Send without pressing Return must still send to that address.
        draft.to = Self.foldingPending(draft.to, pending: toInput); toInput = ""
        draft.cc = Self.foldingPending(draft.cc, pending: ccInput); ccInput = ""
        draft.bcc = Self.foldingPending(draft.bcc, pending: bccInput); bccInput = ""
        // Validate NOW, while the composer is open — never after the undo hold
        // (a post-hold "no recipients" is a lost message and a worse insult).
        // Send Later doubles down: for a scheduled send this is the LAST
        // moment the user can fix anything before the fire.
        // Every validation-failure return CLEARS the pending schedule date:
        // a stale one would silently turn the user's NEXT plain Send into a
        // schedule (review find — Send Later with no recipient, fix, ⌘↩,
        // and the mail they watched "send" sits in Scheduled overnight).
        let everyone = draft.to + draft.cc + draft.bcc
        let listRefs = draft.allListRefs
        guard !everyone.isEmpty || !listRefs.isEmpty else {
            pendingScheduleDate = nil
            status = "Add at least one recipient."
            focusedField = .to
            return
        }
        // Mailing-list chips resolve against the store NOW (and again at a
        // scheduled fire — rosters are live until the message assembles). A
        // deleted or empty list is a validation failure like any other:
        // caught while the composer is open, never after the hold.
        let resolveList: (UUID) -> [EmailAddress]? = { state.mailingLists.members(for: $0) }
        if let missing = MailingListExpansion.unresolved(listRefs, resolve: resolveList).first {
            pendingScheduleDate = nil
            status = "The mailing list \u{201C}\(missing.name)\u{201D} no longer exists \u{2014} remove its chip."
            focusedField = .to
            return
        }
        let expandedEveryone = MailingListExpansion.expand(everyone, refs: listRefs, resolve: resolveList)
        guard !expandedEveryone.isEmpty else {
            pendingScheduleDate = nil
            status = "\u{201C}\(listRefs.first?.name ?? "")\u{201D} has no members \u{2014} add some in Settings \u{25B8} Mailing Lists."
            return
        }
        if let bad = Self.firstInvalidRecipient(expandedEveryone) {
            pendingScheduleDate = nil
            status = "\u{201C}\(bad.address)\u{201D} doesn\u{2019}t look like an email address."
            focusedField = .to
            return
        }
        let account = state.accounts.first { $0.id == draft.fromAddress } ?? state.sendingAccount
        guard let account, state.mailServer(for: account) != nil else {
            pendingScheduleDate = nil
            status = "No account configured — add one in Settings (⌘,)."
            return
        }
        // An empty send — no text of the user's own, no new attachments, just
        // the quoted history / signature / blank lines — is usually a stray
        // ⌘↩. Confirm it while the composer is still open.
        if !confirmedBlank, draft.isBlankSend {
            confirmingBlankSend = true
            return
        }
        // The promised file never arrived. Asked once per broken promise — a
        // "Send Anyway" sticks for this draft unless the user attaches something
        // and then writes a NEW promise (see `attachmentWarningAcknowledged`).
        if confirmedMissingAttachment { draft.attachmentWarningAcknowledged = true }
        if !draft.attachmentWarningAcknowledged, draft.missingAttachmentPhrase != nil {
            confirmingMissingAttachment = true
            return
        }
        // Unfilled {{placeholders}} — a skipped template field or a hand-typed
        // token going out literal is almost never meant (the Superhuman warn-
        // before-send behavior; ruled 2026-07-30). A dismissible confirm, not
        // a block: bodies can legitimately contain braces (code, quoted mail).
        if !confirmedPlaceholders,
           TemplateVariables.containsUnfilledToken(draft.body.string)
            || TemplateVariables.containsUnfilledToken(draft.subject) {
            confirmingPlaceholders = true
            return
        }
        // Send Later: the validations above ran at SCHEDULE time (while the
        // user can fix things — the queueSend doctrine); assembly waits for
        // fire time so the draft record stays the single truth. The RESOLVED
        // account is stamped onto the draft — the fire path matches exactly,
        // never by fallback (it must park, not silently send through a
        // different account, if this one is later deleted).
        if let fireDate = pendingScheduleDate {
            pendingScheduleDate = nil
            draft.fromAddress = account.id
            state.scheduleSend(draft, at: fireDate)
            return
        }
        // One Outgoing constructor for Send and scheduled fires — the
        // identity/envelope commentary lives on OutgoingContent.outgoing.
        let outgoing = OutgoingContent.outgoing(from: draft, account: account,
                                                listMembers: resolveList)
        // The composer closes immediately; the message rides a short undo hold
        // (the "sent!" toast — AppState.sendHoldDuration) before SMTP fires.
        state.queueSend(outgoing, account: account, draft: draft)
    }

    /// Send Later entry: stamp the chosen date, then run the SAME validation
    /// gauntlet as Send — the confirm dialogs resume the schedule through
    /// `pendingScheduleDate`. On an already-scheduled draft this RESCHEDULES
    /// (the engine re-stamps and re-arms).
    private func schedule(at date: Date) {
        pendingScheduleDate = date
        send()
    }

    /// A scheduled draft's "Send Now": unbook it, then ride the ordinary
    /// send path — validation, confirms, the 5s hold, everything.
    private func sendNow() {
        state.scheduledSends.forget(draft.id)
        draft.scheduledAt = nil
        send()
    }

    /// Template insertion with variables (0.0.55): auto values resolve from
    /// the draft NOW ({{to.first}}, {{my.name}}, {{date}}); the body inserts
    /// IMMEDIATELY with any custom tokens still literal, and remaining fields
    /// walk the FOOTER fill flow (Matt's ruling: highlighted blank in the
    /// locked message pane, Typeform-style advance below). The template's
    /// optional subject fills the subject field only when empty.
    /// A template's To/Cc/subject prefill — shared by the rich and HTML insert
    /// paths. Mimestream parity (ruled 2026-07-30): only fields still EMPTY
    /// fill, so a template never overwrites what the user already chose.
    /// Returns the subject template it applied, if any (the fill flow needs it).
    @discardableResult
    private func applyTemplateFieldPrefill(_ tpl: Template, state: AppState) -> String? {
        let account = state.accounts.first { $0.id == draft.fromAddress } ?? state.sendingAccount
        let auto = TemplateVariables.autoValues(to: draft.to, myName: account?.displayName)
        if draft.to.isEmpty, let toList = tpl.to {
            draft.to = Self.parsedRecipientList(toList)
        }
        if draft.cc.isEmpty, let ccList = tpl.cc {
            draft.cc = Self.parsedRecipientList(ccList)
            if !draft.cc.isEmpty { draft.showCc = true }
        }
        guard let subjectTemplate = tpl.subject,
              !subjectTemplate.trimmingCharacters(in: .whitespaces).isEmpty,
              draft.subject.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        draft.subject = TemplateVariables.renderString(subjectTemplate, values: auto)
        return tpl.subject
    }

    private func insertTemplate(_ tpl: Template, state: AppState, controller: RichTextController) {
        // An HTML template is a whole document, not a snippet: it REPLACES the
        // body and puts the draft into HTML mode, rather than splicing at a
        // caret that doesn't exist in markup. Recipient/subject prefill is
        // unchanged — those fields are the same fields. Template variables
        // don't apply: {{…}} rendering walks an attributed string, and the
        // fill flow highlights runs in the rich editor.
        if tpl.isHTML {
            draft.htmlBody = state.templateHTML(id: tpl.id) ?? tpl.htmlBody ?? ""
            applyTemplateFieldPrefill(tpl, state: state)
            return
        }
        // Partials expand FIRST ({{embed:Name}} → that template's rich body,
        // recursive, cycle-safe), so embedded blanks join the fill flow
        // exactly like inline ones (ruled 2026-07-30).
        let raw = state.templateBody(id: tpl.id) ?? NSAttributedString()
        let body = TemplateVariables.expandingEmbeds(in: raw, lookup: { [weak state] name in
            guard let state,
                  let match = state.templates.first(where: {
                      $0.name.caseInsensitiveCompare(name) == .orderedSame
                  }) else { return nil }
            return state.templateBody(id: match.id)
        }, visited: [tpl.name.lowercased()])   // the root seeds the cycle guard
        let account = state.accounts.first { $0.id == draft.fromAddress } ?? state.sendingAccount
        let auto = TemplateVariables.autoValues(to: draft.to, myName: account?.displayName)
        controller.insertTemplate(TemplateVariables.render(body, values: auto,
                                                           liveNames: Set(TemplateVariables.autoNames)))
        let appliedSubject = applyTemplateFieldPrefill(tpl, state: state)
        let fields = TemplateVariables.customFields(subject: appliedSubject,
                                                    body: body.string, auto: auto)
        guard !fields.isEmpty else { return }
        fillIndex = 0
        fillValues = [:]
        fillDates = [:]
        // The rebuild base: the body/subject AS INSERTED (auto resolved +
        // live-tagged, customs literal). Every commit re-renders from here.
        fillBase = draft.body.copy() as? NSAttributedString ?? draft.body
        fillBaseSubject = draft.subject
        fillSession = TemplateFillSession(templateName: tpl.name, fields: fields)
        controller.highlightToken(named: fields[0].name)
        // The slash commit refocuses the EDITOR after run() returns —
        // keyboard focus must land in the fill bar instead (field find: the
        // locked pane kept focus, typing went into the body/To field and even
        // popped the recipient autocomplete over the scrim). Resign on the
        // next runloop turn, after commitSlash's makeFirstResponder fires;
        // the bar's own autofocus then wins.
        DispatchQueue.main.async {
            controller.textView?.window?.makeFirstResponder(nil)
        }
    }

    /// One footer-fill commit: store (or clear) the value, REBUILD body and
    /// subject from the session base, advance. nil/empty = skip — the token
    /// stays literal (the send-time placeholder confirm backstops).
    private func commitFill(_ value: String?, rawDate: Date? = nil) {
        guard let session = fillSession, fillIndex < session.fields.count else { return }
        let field = session.fields[fillIndex]
        if let value, !value.isEmpty {
            fillValues[field.id] = value
            if let rawDate { fillDates[field.id] = rawDate }
        } else {
            fillValues.removeValue(forKey: field.id)
            fillDates.removeValue(forKey: field.id)
        }
        rebuildFill()
        if fillIndex + 1 < session.fields.count {
            fillIndex += 1
            editor.highlightToken(named: session.fields[fillIndex].name)
        } else {
            endFill()
        }
    }

    /// Step back one field (the Typeform Back, ruled 2026-07-30). The bar
    /// prefills the previously committed answer; changing it re-renders on
    /// the next commit, and everything after keeps its answers.
    private func backFill() {
        guard fillSession != nil, fillIndex > 0 else { return }
        fillIndex -= 1
        if let session = fillSession {
            editor.highlightToken(named: session.fields[fillIndex].name)
        }
    }

    /// Re-render body + subject from the session base with every committed
    /// value. Values keyed by field id match tokens by parsed name, so all
    /// decorations of one name fill together; unanswered names stay literal.
    private func rebuildFill() {
        editor.setFillBody(TemplateVariables.render(fillBase, values: fillValues))
        draft.subject = TemplateVariables.renderString(fillBaseSubject, values: fillValues)
    }

    /// The fill flow ends (finished or Esc): highlights clear, the pane
    /// unlocks, the caret returns to the editor. Skipped tokens stay visible.
    private func endFill() {
        editor.clearTokenHighlight()
        fillSession = nil
        fillIndex = 0
        fillValues = [:]
        fillDates = [:]
        fillBase = NSAttributedString()
        fillBaseSubject = ""
        editor.focus()
    }

    /// Resolve any auto tokens the draft can now answer ({{to.first}},
    /// {{to.name}}, {{my.name}}, {{date}}) in the body AND subject, and
    /// RE-resolve live runs whose recipient changed (untouched runs update to
    /// the new name; edited runs demote to prose — the user's words win).
    private func resolveAutoTokens() {
        let account = state.accounts.first { $0.id == draft.fromAddress } ?? state.sendingAccount
        let auto = TemplateVariables.autoValues(to: draft.to, myName: account?.displayName)
        editor.refreshAutoVars(auto)
        if draft.body.string.contains("{{") {
            for name in TemplateVariables.autoNames {
                guard let value = auto[name] else { continue }
                editor.replaceToken(named: name, with: value, liveAs: name)
            }
        }
        if TemplateVariables.containsUnfilledToken(draft.subject) {
            draft.subject = TemplateVariables.renderString(draft.subject, values: auto)
        }
    }

    /// A template's comma-separated To/Cc prefill, parsed to chips. Pure.
    static func parsedRecipientList(_ list: String) -> [EmailAddress] {
        list.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .map(EmailAddress.parse)
    }

    /// Fold typed-but-unchipped text into a recipient list. Whitespace/commas
    /// trim away; empty pending text is a no-op. Pure for tests.
    static func foldingPending(_ list: [EmailAddress], pending: String) -> [EmailAddress] {
        let trimmed = pending.trimmingCharacters(in: CharacterSet(charactersIn: ", \t\n"))
        guard !trimmed.isEmpty else { return list }
        return list + [EmailAddress.parse(trimmed)]
    }

    /// The first recipient that can't be a deliverable address (no "@", or
    /// nothing around it) — caught before the undo hold, not after.
    static func firstInvalidRecipient(_ recipients: [EmailAddress]) -> EmailAddress? {
        recipients.first { !EmailAddress.isValidShape($0.address) }
    }
}

/// A minimized draft, shown as a tab/pill at the bottom of the window. Click to
/// reopen (content intact); the × discards it.
struct DraftPill: View {
    @EnvironmentObject var state: AppState
    @ObservedObject var draft: ComposeDraft

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "square.and.pencil").font(.caption)
            Text(DraftPillTitle.text(for: draft.subject))
                .font(.callout).lineLimit(1)
            Button { state.discard(draft) } label: {
                Image(systemName: "xmark").font(.caption2)
            }
            .buttonStyle(.plain).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(.quaternary))
        .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
        // Hug the content. The old `.frame(maxWidth: 260)` sat AFTER the
        // capsule background, so the capsule floated inside a wider flexible
        // box whose width depended on whether the content hit the cap — which
        // is what made the gaps between pills uneven. The title is capped in
        // DraftPillTitle instead.
        .fixedSize()
        .contentShape(Capsule())
        .onTapGesture { state.reopen(draft) }
    }
}

/// Binds Esc to the footer's Save + Close on the panel only. The pop-out
/// window has ⌘W for the same job and must NOT take Esc — Esc in a window is
/// cancel-the-field, not close-the-window.
///
/// `.keyboardShortcut` has no "no shortcut" argument, so this branches. That
/// costs a `_ConditionalContent` around the button, which is fine here for the
/// reason it usually isn't: `enabled` is `!windowed`, fixed for the life of the
/// view, so the branch is chosen once and never flips.
private struct CancelActionShortcut: ViewModifier {
    let enabled: Bool
    @ViewBuilder func body(content: Content) -> some View {
        if enabled {
            content.keyboardShortcut(.escape, modifiers: [])
        } else {
            content
        }
    }
}

/// Hosts a popped-out compose draft in its own window. Looks the draft up by id; when it's
/// sent or discarded (removed from `windowedDrafts`) the window dismisses itself. Closing the
/// window by hand keeps a non-empty draft as a minimized pill so nothing is lost.
///
/// No custom NSWindowDelegate here on purpose: a previous version swizzled the window's
/// delegate to confirm-on-close, which fought SwiftUI's own window management — discarding a
/// popped-out draft then wedged the window open and corrupted the app's window/responder state.
struct ComposeWindowView: View {
    @EnvironmentObject var state: AppState
    // Observes ComposeModel directly — this window's whole existence depends
    // on `windowedDrafts`, which is a non-published forwarder on AppState
    // (see ComposeModel); reading it via `state` here would never re-render.
    @EnvironmentObject var compose: ComposeModel
    @Environment(\.dismissWindow) private var dismissWindow
    let draftID: UUID

    var body: some View {
        Group {
            if let draft = compose.windowedDrafts[draftID] {
                ComposeView(draft: draft, windowed: true)
                    .coordinateSpace(name: RecipientDragState.coordinateSpace)
                    .onDrop(of: [.vireoRecipientChip], delegate: RecipientChipDropDelegate(draft: draft))
            } else {
                // Sent or discarded → the draft is gone; close this window. Deferred so the
                // dismiss isn't dropped during the state-driven re-render that removed it.
                Color.clear.onAppear {
                    DispatchQueue.main.async { dismissWindow(id: "compose", value: draftID) }
                }
            }
        }
        // Closed by hand (red ✕ / ⌘W): keep a non-empty draft as a pill. After a discard or
        // send the draft is already gone from windowedDrafts, so this no-ops then.
        .onDisappear { state.windowClosed(draftID: draftID) }
    }
}

/// The slide-in panel's drop target. It lives in the app root (outside the
/// compose subtree, the only place drops land in an overlay) and drives the
/// draft's drag state live: continuous location → which zone highlights, and the
/// dragged item's type → whether the inline zone is offered at all.
/// Sizes the slide-in composer for VireoApp's overlay. A separate view so it
/// can OBSERVE the draft: melting the quote clears `forwardedOriginal`
/// mid-session (nothing on AppState republishes), and the panel must narrow
/// back the moment the pane loses its reason to exist. Width arithmetic
/// lives in `ComposeOriginalPaneLayout`; the pane itself is ComposeView's.
struct ComposePanelFrame: View {
    @ObservedObject var draft: ComposeDraft
    let size: CGSize
    @AppStorage(ComposeView.showOriginalKey) private var showOriginalPane = true

    var body: some View {
        // The DRAWER model (owner rulings 2026-08-07, both directions tried
        // and rejected): the compose column's width never changes on toggle —
        // the panel widens by exactly pane+divider when the drawer opens and
        // collapses exactly that much when it closes. All arithmetic in
        // ComposeOriginalPaneLayout; the slice passed down and the frame
        // width here are derived from the same window size, so the column is
        // stable by construction.
        let paneInPlay = draft.forwardedOriginal != nil
        ComposeView(draft: draft,
                    paneSliceWidth: ComposeOriginalPaneLayout.paneWidth(window: size.width))
            .frame(width: ComposeOriginalPaneLayout.panelWidth(window: size.width,
                                                               paneInPlay: paneInPlay,
                                                               paneShown: paneInPlay && showOriginalPane),
                   height: size.height)
            // ONE opaque slab under the whole panel: the pooled web views draw
            // transparent (WebViewPool "transparent → themed") and a hairline
            // layout seam between pane / divider / column otherwise lets the
            // dimmed reader behind bleed through (owner screenshot 2026-08-07).
            .background(Color(nsColor: .windowBackgroundColor))
            .frame(maxWidth: .infinity, alignment: .trailing)
            .shadow(color: .black.opacity(0.28), radius: 20, x: -6, y: 0)
    }
}

struct ComposePanelDropDelegate: DropDelegate {
    let draft: ComposeDraft

    /// A recipient pill drag also looks like a file (SwiftUI ships it as a
    /// file promise) — check for it FIRST and hand it to the row resolver, or
    /// a pill dropped on the body becomes an attachment.
    private func isChip(_ info: DropInfo) -> Bool { info.hasItemsConforming(to: [.vireoRecipientChip]) }
    private var chips: RecipientChipDropDelegate { RecipientChipDropDelegate(draft: draft) }

    func validateDrop(info: DropInfo) -> Bool {
        isChip(info) ? chips.validateDrop(info: info) : info.hasItemsConforming(to: [.fileURL])
    }
    func dropEntered(info: DropInfo) {
        if isChip(info) { chips.dropEntered(info: info); return }
        draft.dragSuppressed = false; update(info)
    }
    func dropUpdated(info: DropInfo) -> DropProposal? {
        if isChip(info) { return chips.dropUpdated(info: info) }
        update(info); return DropProposal(operation: .copy)
    }
    func dropExited(info: DropInfo) {
        if isChip(info) { chips.dropExited(info: info); return }
        draft.dragTargeted = false
    }

    private func update(_ info: DropInfo) {
        // After a drop, SwiftUI can deliver stray updates that would re-show the
        // hint; ignore them until the next genuine drag begins (dropEntered).
        if draft.dragSuppressed { return }
        draft.dragTargeted = true
        draft.dragIsImage = info.hasItemsConforming(to: [.image])
        let f = draft.editorFrame
        let loc = info.location
        draft.dragOverBody = f.contains(loc) && loc.y < f.maxY - ComposeView.attachBandHeight
    }

    func performDrop(info: DropInfo) -> Bool {
        if isChip(info) { return chips.performDrop(info: info) }
        draft.dragSuppressed = true
        let location = info.location
        let providers = info.itemProviders(for: [.fileURL])
        var urls: [URL] = []
        let lock = NSLock()
        let group = DispatchGroup()
        for p in providers {
            group.enter()
            p.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                if let url = (item as? URL)
                    ?? (item as? Data).flatMap({ URL(dataRepresentation: $0, relativeTo: nil) }) {
                    lock.lock(); urls.append(url); lock.unlock()
                }
                group.leave()
            }
        }
        // Clear the hint AFTER handling — SwiftUI can deliver a trailing
        // dropUpdated around the drop that would re-show it if cleared too early.
        group.notify(queue: .main) {
            draft.dropHandler?(urls, location)
            draft.dragTargeted = false
            draft.dragIsImage = false
            draft.dragOverBody = true
        }
        return true
    }
}
