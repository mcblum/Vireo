# Vireo Style Guide

The **canonical component catalog**. This is the "set list": every reusable UI
piece, what it looks like, and when to use it. It exists so we stop re-inventing
buttons, pills, and rows that already exist.

> Broader conventions (state/data flow, optimistic UI, context menus, destructive
> confirms) live in **[DESIGN.md](./DESIGN.md)**. This file is specifically about
> **components and their visual contracts**.
>
> The aesthetic north star — **modern, sparse, calm; the bird as a light touch,
> never a theme park** — is DESIGN.md → "Design principles". Read it before
> inventing any new visual treatment, and especially before adding any bird.

---

## 🚨 Rule #0 — every clickable thing has a hover state AND a pointer cursor

This is the single most-repeated mistake. **No exceptions, no excuses:**

- Any control the user can click — icon, pill, chip, text link, row, the `+` in a
  header — MUST show (a) a visible **hover background/affordance** and (b) the
  **pointing-hand cursor** on hover.
- **Never** use a bare `Button { } label: { Image(...) }` or `.buttonStyle(.plain)`
  for an icon. Use **`HoverIconButton`** (icon) — it bakes in both. For text links
  use **`HoverLinkText`** (`UI/HoverLinkText.swift`) — the hover-underline +
  `NSCursor.pointingHand` treatment as a component.
- A plain `Button`/`Text`/`Image` with an `onTapGesture` and no hover+cursor is a
  bug. If you're typing `NSCursor` by hand in a new place, you probably should have
  reached for `HoverIconButton` instead.
- Checklist before finishing ANY clickable UI: hover background ✅  hand cursor ✅.

## The three rules (every component must satisfy all three)

When you add or change any UI, it must be:

1. **Reusing an existing component.** Never inline a one-off button/pill/row/input.
   If a shape exists below, use it. `grep` this file first.
2. **Consistent.** The same element looks and behaves identically everywhere — same
   padding, radius, hover, cursor, colors. Pull values from `Theme`, not literals.
3. **Looks good.** Follow the visual spec below and the design tokens.

### Need something that doesn't exist yet? Spec it first. ⛔️

If none of the components fit, **do not just build a new one inline.** Instead:

1. **Add its spec to this file first** — name, file (`UI/<Name>.swift`), what it's
   for, and its visual contract (size, radius, fills, hover, cursor).
2. Build it as a reusable `View` in `UI/` (or the feature's folder if truly local).
3. Use it everywhere that shape appears — never a second copy.

A new visual treatment without an entry here is a bug, the same as inlining one.

---

## Design tokens — `App/Theme.swift`

Never hard-code these; reference `Theme`.

| Token | Value | Use |
|-------|-------|-----|
| `Theme.gutter` | 16 | Standard content padding (reader metadata, compose fields). |
| `Theme.controlRadius` | 6 | Corner radius for **buttons, rows, inputs, small chips**. |
| `Theme.radius` | 8 | Corner radius for **larger container surfaces** (incl. floating cards: slash palette, autocomplete). |
| `Theme.cardRadius` | 12 | Corner radius for **large content cards** (conversation message blocks). |
| `Theme.toolbarHeight` | 48 | Top toolbars (list search bar, reader action bar) — keeps cross-column dividers aligned. |
| `Theme.bottomBarHeight` | 40 | Bottom bars (sidebar Settings row, list footer). |
| `Theme.sidebarBottomInset` | 8 | Compensates for the Tahoe floating-sidebar inset. |
| `Theme.body` | system 14 | Body text. |
| `Theme.subject` | system 14 semibold | Subjects / emphasized row text. |
| `Theme.title` | system 20 semibold | Reader subject, large titles. |
| `Theme.listBody/listSender/listDetail/listSummary/listCaption(ts)` | bases 14/15/11/12/10, × Text Size | Message-list row type, scaled by the user's Text Size setting (`TextSize`, 0.85/1.0/1.15). `listSender` takes an `unread:` flag (semibold only when unread). Row height scales in step via `Theme.listRowHeight`. |
| `Theme.cssVariables(for:textSize:)` | ink/muted/surface/line/accent + `--body-size` | The reader HTML color ramp + body type size (`reader.css`). |

**Color conventions:** accent = **`Theme.accent`** (selection, active, focus) — the
brand violet/raspberry, **never `Color.accentColor`** (macOS overrides the system
accent with the user's pick; `Theme.accentNSColor` is the AppKit form). Flag/star =
`Theme.flag` (amber). Neutrals = `Color.secondary` at low opacity for fills/hover.
White foreground only on an accent-filled surface. See `DESIGN.md` `## Typography &
color`.

**Corner radii are fully tokenized** — there are no hardcoded `cornerRadius:`
literals in the app (re-trued 2026-07-31: a 19-literal drift was swept back to
tokens). Every control uses `Theme.controlRadius` (6); larger container boxes
and floating cards use `Theme.radius` (8); large content cards use
`Theme.cardRadius` (12). Add a new radius value only by adding a named token
here first.

---

## Component catalog

### Buttons & icons

| Component | File | Use it for |
|-----------|------|-----------|
| **`HoverIconButton`** | `UI/HoverIconButton.swift` | Any **icon-only action button** in a toolbar. The default. |
| **`HoverIconMenu`** | `UI/HoverIconMenu.swift` | A **pull-down with the `HoverIconButton` contract** (faint box, hover deepen, hand cursor) so a menu sits flush in a toolbar cluster (search bar save/overflow menus). Gotchas baked in: `.menuStyle(.button)` + `.buttonStyle(.plain)` render the label verbatim, and an explicit `.tint(Color.secondary)` counters the app root's accent tint. |
| **`TriageButton`** | `UI/TriageButton.swift` | **Compact icon actions in a tight cluster** (message triage; the reader's right-side icon row). |
| **`TriageMenu`** | `UI/TriageButton.swift` | A **pull-down with the `TriageButton` contract** (same faint chip, hover deepen, hand cursor) so a menu sits flush in a triage cluster (reader toolbar folding, `CalendarInviteCard` RSVP change). Gotcha baked in: the menu's `.tint` must match `activeTint`. |
| **`FilterChip`** | `UI/FilterChip.swift` | A **toggleable pill** (icon + label) for filters. |
| **`TextPillButton`** | `UI/TextPillButton.swift` | A **small text pill action** (filled/unfilled variants) — RSVP rows, toasts, settings, and the reader's **label chips** (0.0.74). |
| **`HoverLinkText`** | `UI/HoverLinkText.swift` | An **inline text link** — plain text, no fill/chip; hover = underline + hand cursor. |

**`HoverIconButton`** — configurable size (default 34×32), `RoundedRectangle`
`Theme.controlRadius` fill `secondary` 0.08 idle → 0.20 hover, full-frame hit target,
pointing-hand cursor. *Examples: list refresh & compose, message-list sort toggle,
compose minimize / pop-out.*

**`TriageButton`** — 24×24, `RoundedRectangle` `Theme.controlRadius` fill `secondary` 0.06 →
0.18 hover; `active:` renders the icon in accent; `onAccent:` renders white with a
translucent-white hover (for use on an accent-filled row). Pointer cursor.
*Examples: flag / mark-unread / archive / trash, reader "open in new window".*

> **HoverIconButton vs TriageButton:** both are hover-chip icon buttons with a
> pointer. Use **TriageButton** when it sits in a dense row of sibling icons that
> should read as one cluster (24px, tighter chip). Use **HoverIconButton**
> everywhere else (sizable, slightly larger faint box). Don't introduce a third.

**`HoverLinkText`** — plain `Text` (default `.callout`, tint `Theme.accent`;
pass `tint: .secondary` for quiet metadata affordances), NO background fill —
hover underlines it and shows the pointing-hand cursor; optional `help:`
tooltip. Use where a pill/chip would read as a badge or an identity chip
(field find 2026-07-19: an Unsubscribe pill flowed beside the reader's sender
chip read as a second sender). *Examples: contact-card email links, the
reader header's Unsubscribe beside the sender chip.*

**`FilterChip`** — `Capsule`, icon + `.fixedSize()` label (never wraps), padding
9×4. Off = `secondary` 0.08 (0.16 hover), secondary text. Active = `Theme.accent`
fill, white text. Pointer cursor. Below `ListColumnLayout.compactWidth` pass
`iconOnly: true`: the label drops, the icon steps up to `.caption`, and the
`.help` tooltip carries the filter name — hover/active/cursor unchanged. The
pill row stays ONE row at any column width.

### Rows (anything in a list)

| Component | File | Use it for |
|-----------|------|-----------|
| **`HoverRow`** | `UI/HoverRow.swift` | Every settings/list row. Full-row hit target, hover bg, hover-revealed trailing controls. |
| **`SidebarRow`** | `Features/Sidebar/SidebarView.swift` | Sidebar rows (smart mailboxes, accounts, groups). Full-bleed selection, indent, chevron, ⋯ menu. |
| `ThreadRow` / `ThreadChildRow` | `Features/MessageList/MessageListView.swift` | Message-list rows (and expanded-thread sub-rows). Feature-local; not for reuse elsewhere. |

### Toasts (transient bottom-of-list capsules)

| Component | File | Use it for |
|-----------|------|-----------|
| **`UndoToast`** | `UI/UndoToast.swift` | The "· Undo" capsule after a reversible triage action (driven by `UndoModel.toast`). Auto-dismisses ~6s. |
| **`NoticeToast`** | `UI/UndoToast.swift` | A failure notice — an op that could NOT be applied (driven by `UndoModel.notice` via `showNotice`). Ops must never end in silence. Orange warning glyph, no action button, auto-dismisses ~9s. |
| **`ScheduledSendToast`** | `UI/SendToast.swift` | The **Send Later booking ceremony** ("Sending later — 5:00 PM"): same capsule chrome as `SendToast`, but its check is a `CheckmarkDraw` that strokes on as the toast lands (the composer closes with no other confirmation). Driven by `AppState.scheduledToast`; auto-dismisses ~2.5s; no action button. |

Both share the capsule treatment: `.regularMaterial` fill, hairline
`separatorColor` stroke, soft shadow, dismiss `HoverIconButton` (Rule #0). They
stack (notice above undo) in the message list's bottom overlay slot.

**`HoverRow`** — `RoundedRectangle` `Theme.controlRadius`; selected = neutral grey
`secondary` 0.30 + semibold content in the caller (DESIGN.md rule 4 — never an
accent fill); hover = `secondary` ~0.12; trailing controls fade in on hover only
(reserve their space); pointer cursor when tappable.

**`SidebarRow`** — full-bleed neutral-grey selection (no side margin): `secondary`
0.30 (0.36 hovered; soft/active-context 0.18), with semibold text + accent-tinted
icon carrying the "you are here". Deliberately NOT an accent fill — custom icon
colors and the accent unread pill must stay legible on the selected row. Hover
`secondary` 0.14, content leads at 16 + indent, optional disclosure chevron and
hover ⋯ menu, pointer cursor. The disclosure chevron TRAILS the label
("Personal ›", tertiary caption) — never a leading slot — so every row's icon
starts at the same left edge; group members sit one `indent` deeper
(`Theme.sidebarMemberIndent`, 10 — a subtle Notion-style step, not a full
column).

**Sidebar sections & Flocks** — the strip is an ordered, individually-collapsible
set: `accounts`, `folders`, `nests`, `flocks` (`SidebarView.canonicalSections`;
order + collapse persist via `@AppStorage`, tolerant-merged so a new section slots
in without migration). **Flocks** are the AI mail-kind nests — `MailKind.flocks`
rendered as `kind:<slug>` selections over `kind/<slug>` notmuch tags — shown only
when `state.llm.isConfigured`. Each is a plain `SidebarRow` (neutral glyph from
`MailKind.icon`, unread pill from `UnreadCounter.kindUnread`); **no new component**.
Individually hideable from the row's context menu (persisted in
`@AppStorage("hiddenFlocks")`), with a "Show N hidden" reveal row reusing the
Folders `eye`/`eye.slash` pattern. `.other` is never a Flock. Naming: "Flocks" is
a feature-noun (like Nests/Fallen), the product's taxonomy — not the decorative
bird wordplay DESIGN rule 4 bars from everyday copy.

**Correcting a Flock** — `ChangeFlockItems` (`UI/ChangeFlockItems.swift`, embed in a
`Menu`; cloned from `MoveToFolderItems`, so it takes `state`/inputs explicitly, never
`@EnvironmentObject`) is the "Change Flock" submenu in the reader overflow (`…`) and the
list context menu, gated on `MessageActions.showsChangeFlock`. Picking a Flock re-files
THIS message via `AppState.setMessageKind` — an interactive-lane `kind/<slug>` write
stamped `kind-user`, the ground-truth marker that mirrors `llm-user` (no automatic pass
overwrites it; heal/reset/backfill all respect it). The nested "Always File … Here" writes
a `SenderKindStore` rule that deterministically overrides the model's kind for that sender
on future mail (the kind analog of the spam `SenderRuleStore`). Action icon is
`square.grid.2x2` — never a bird (DESIGN rule 4). Prompt rule: a message is `receipt` only
when it states a specific money amount; an amount-less order/shipping update is `notification`.

### Inputs (forms)

| Component | File | Use it for |
|-----------|------|-----------|
| **`FieldRowHitArea`** (`.fieldRowHitArea`) | `UI/FieldRowHitArea.swift` | Wrap any label-left text-input ROW (compose To/Cc/Bcc/Subject): the whole band — label, padding, trailing space — focuses the field on click, with a row-wide I-beam so the target reads before the click. Apply AFTER the row's padding. Clickable children (pills, buttons) keep precedence and show their own pointing hand. |
| **`LabeledField`** | `UI/LabeledField.swift` | Every form text/secure field. Label-left, input right-justified in a rounded box. |
| **`LabeledPicker`** | `UI/LabeledField.swift` | The dropdown row, matching `LabeledField`'s layout (optional `help:` ⓘ, like `LabeledField`). |
| **`DateTimeForm`** | `UI/DateTimeForm.swift` | The app's ONE pick-a-date-and-time form (Snooze/Remind Me custom, Send Later custom): `CalendarMonthView` day + stepper time field + past-time validation + Cancel/verb footer, 340pt wide, optional footnote. Never build a per-surface date picker. |
| `RecipientTokenField` | `Features/Compose/RecipientTokenField.swift` | Compose To/Cc recipient pills + entry. Compose-local. |
| **`CapsulePicker`** | `UI/CapsulePicker.swift` | **Every few-options mode switch** (Reader/Original, drawer tabs, filter scopes, Trusted/Spam, account type) — the app's replacement for `.pickerStyle(.segmented)`. Never add a new segmented `Picker`. |
| **`CapsuleActionButton`** | `UI/CapsulePicker.swift` | The `CapsulePicker` silhouette as a single ACTION: accent-filled capsule, white label, hover deepen + hand cursor. For the one primary action sitting flush beside a picker in a control cluster (the reader's Load Images). `title: nil` = icon-only. |

**`CapsulePicker`** — a capsule track (`secondary` 0.10) holding one text or icon
segment per option; ONE raised capsule thumb (`controlColor` fill, hairline
`separatorColor` stroke, soft shadow) sits behind the labels and **slides** to
the selected segment on `Theme.spring` (instant under reduced motion). The
slide is measured-frames + animated `.offset` — NOT `matchedGeometryEffect`,
which rendered as an instant swap on AppKit-backed SwiftUI in two different
arrangements (2026-08-03); plain layout properties always interpolate. Selected label = `.primary` semibold;
others `.secondary`, hover = `secondary` 0.12 capsule + pointer cursor
(Rule #0 per segment). Sizes from `@Environment(\.controlSize)` (`.small` =
caption font, tighter padding). `.fixedSize()` by nature — never wraps; fold
the surrounding cluster instead (the reader header contract).

**`LabeledField`** — left label (no bg); input inside `RoundedRectangle` `Theme.controlRadius`
fill `secondary` 0.10 → 0.20 focused, accent border when focused; whole box focuses
the field; I-beam cursor on hover. Input box min-width defaults to 150
(`inputMinWidth`); dense multi-field rows (the template header's Trigger/To/Cc)
pass a smaller floor so the row compresses instead of pushing split-view columns
off-window. Never use a bare `TextField` whose placeholder
doubles as the label.

### Layout & affordances

| Component | File | Use it for |
|-----------|------|-----------|
| **`AttachmentChip`** | `UI/AttachmentChip.swift` | A file attachment (icon + filename + size). Tap opens; context menu Save As; draggable out to the Desktop/Finder/another app (lazy file promise via `AttachmentDragItem`). Hover chip + pointer. Lay out in a `FlowLayout` so they wrap. |
| **`AddressChipMenu`** | `UI/AddressChipMenu.swift` | The **shared right-click verb set for ANY email-address chip** (compose recipient pill, reader header chip): Copy Address / Copy Name and Address / New Message / Filter Mail Involving Them. Surface-specific verbs go AFTER it (compose adds Remove, reader adds Show Contact Card); actions route through the contact card's AppState intents. |
| **`CalendarInviteCard`** | `Features/Reader/CalendarInviteBar.swift` | The reader's calendar EVENT CARD for a message's `text/calendar`/.ics part: date tile + title/when/where/notes + RSVP. Feature-local (one mount, the reader). |
| **`FlowLayout`** | `UI/FlowLayout.swift` | Pills/tokens that should **wrap as whole items** when space is tight (filter chips, recipient tokens, attachment chips). Children keep natural size; text never wraps inside. `fitsWidth: true` (the chip strips) additionally measures children against the container width — so a nested `FlowLayout` "field group" box wraps internally instead of bleeding off the edge — and hugs the used width. Leave it off where a child stretches under a width proposal (the compose header's input field). |
| **`PaneResizeHandle`** | `UI/PaneResizeHandle.swift` | The **drag handle between any two sibling panes**: an AppKit cursor-rect resize view (SwiftUI `onHover` push/pop is unreliable beside a `WKWebView` — the 0.0.37 layout-saga lesson) that writes the persisted size clamped to bounds. `.width` = a right-side panel/column (assistant inspector, template builder, the compact list's Date column; drag left → wider); `.leadingWidth` = a left-side column (the compact list's From column; drag right → wider); `.height` = the pane above a horizontal divider (the message list in the bottom reading-pane layout; drag down → taller). Mount as a zero-layout-size overlay straddling the hand-drawn hairline (12pt band, ±6.5 offset) so the panes sit flush. Reuse for any future resizable pane. |
| **`VireoBirdMark`** | `UI/VireoBird.swift` | The brand bird — the app icon's line art as vector strokes, traced on as one continuous looping stroke (body → wing → legs → twig → leaf; beak/eye fade in mid-trace; hold, fade, repeat). Core Animation (`strokeEnd` in the render server) on purpose — a main-thread Canvas stutters exactly when this shows (launch). Any size (keep ~458:406 aspect), any color, `weight:` <1 for lighter line work, `animated: false` = static mark. Decorative, non-interactive (Rule #0 n/a). Use for long-running waits, not instant ones. |
| **`BirdOnWireEmptyState`** | `UI/BirdOnWire.swift` | **The reader pane's empty state** (nothing selected / multi-select). One per window — the list uses `NestEmptyState` so two panes never show the same art side by side. The perchless brand bird (`VireoBirdMark(perch: false)`, `.secondary`, 42pt) on a 1px wire (`secondary.opacity(0.35)`) that sits in the **bottom fifth** of the pane and runs in from the pane's **right border** — the bird perches near the free end, a **third of the pane** out, with a stroked `Theme.radius` speech bubble (tail over the beak) carrying a short factual `message`; optional `detail` line centered below the wire. Easter egg: hover tints the bird `Theme.accent` + a two-bounce hop (skipped under reduced motion). Decorative, non-interactive (Rule #0 n/a — no pointer cursor). NOT for setup prompts with buttons ("No mail accounts", "AI assistant is off") — those stay `ContentUnavailableView` with actions. Keep bubble copy short and plain; the cuteness is the bird, not the writing. |
| **`NestEmptyState`** | `UI/EmptyNest.swift` | **The message list's empty state** ("No messages", "No matching messages"). A small line-art empty nest (96×60, `NestArt` on a 448×280 grid, 2.4pt round-cap `.secondary` strokes — same vocabulary as the bird), centered in the pane, `message` below it (`Theme.body`, `.secondary`), optional `detail` under that (`.callout`, `.tertiary`). Decorative, non-interactive (Rule #0 n/a). Same carve-out as the bird: setup prompts with buttons stay `ContentUnavailableView` with actions. |
| `LaunchOverlay` | `Features/Launch/LaunchOverlay.swift` | Full-window branded loading screen: the icon gradient (`Theme.iconGradientTop/Bottom`) + white animated `VireoBirdMark` + wordmark. Shown from launch until the first list load commits (`AppState.showLaunchOverlay` / `dismissLaunchOverlayWhenReady()`); reusable over any full surface that needs a branded wait. |
| **`CheckmarkDraw`** | `UI/CheckmarkDraw.swift` | The **stroke-drawn check** for small ceremonies — a moment the user just caused coming back as done ("Copied" in the MCP snippet, a Send Later booking). SwiftUI `Shape` + `.trim` animating 0→1 over `Theme.draw` (instant under reduced motion); round caps, 2pt-class line, tint from the caller. Decorative, non-interactive (Rule #0 n/a). NOT a status indicator — never mount it on state the user didn't just change. |
| `OnboardingView` | `Features/Onboarding/OnboardingView.swift` | Full-window **setup overlay**: the launch splash's icon gradient (`Theme.iconGradientTop/Bottom`) as backdrop — so the splash fades into it on an unchanging canvas — + one centered `Theme.radius` card (max 560pt, inner `ScrollView`) + footer nav (Back `.link` · step dots · Skip/Continue). Navigation lives in the footer; a step's real action (verify account, enable assistant) is a `.borderedProminent` in the pane body. Steps slide trailing→leading with the compose spring; show/hide is an `.opacity` fade like `LaunchOverlay`. Gate: `AppState.showOnboarding`. |
| Step dots | `Features/Onboarding/OnboardingView.swift` | Wizard progress: 6pt circles, 8pt spacing, `Theme.accent` current / `secondary.opacity(0.25)` rest. Decorative, non-interactive (Rule #0 n/a, same category as `VireoBirdMark`). |
| `ShortcutsView` | `Features/Shortcuts/ShortcutsView.swift` | The **Keyboard Shortcuts reference** (Edit ▸ Keyboard Shortcuts…, ⌘/): a fixed-size window rendering `ShortcutCatalog` as quiet-headed sections of two-column rows — action label left (`Theme.body`), key combo right as **plain styled text** (`Theme.body` medium, `.secondary`; no keycap chrome, DESIGN.md sparse rule). Static reference content, so a sectioned VStack in a ScrollView — NOT a data table (the NSTableView rule is for scrollable data lists). Non-interactive rows (Rule #0 n/a). The catalog cites, per entry, the code that implements the binding — keep both in step. |
| `DraftPill` | `Features/Compose/ComposeView.swift` | A minimized compose draft. |
| `OriginalMessagePane` | `Features/Compose/OriginalMessagePane.swift` | The reply/forward composer's **reference pane**: the carried original (`ForwardedOriginal`), read-only and scrollable, LEFT of the compose column — because the slide-in panel covers the reader, and reading what you're answering shouldn't require closing the composer. Reader-mode treatment through the shared `MailWebView` (sanitize, remote images blocked with the standard placeholders + a Load Images escape hatch, `cid:` from the draft's staged bytes, JS off). Quiet header band (subject / from+date), pinned to `Theme.toolbarHeight` so it and the compose top bar read as one continuous bar across the divider. The ONE show/hide control is a sidebar-style `HoverIconButton` (`sidebar.left`, accent-tinted while shown) at the compose top bar's leading edge — a band-level button below the editor proved undiscoverable (owner, 2026-08-07). Show/hide is sticky (`ComposeView.showOriginalKey`). Width arithmetic is PURE (`ComposeOriginalPaneLayout`, tests pin it) and follows the **drawer model**: the compose COLUMN is the stable element — toggling the pane never resizes the editor; the panel widens by exactly pane+divider when the drawer opens and collapses that much back when it closes (column ≥ its 560pt floor, scrim never below 120pt; pop-out windows share their fixed width instead). Melting the quote removes the pane with the band (the melted quote **is** the readable original). |
| `ReaderNoContentView` | `Features/Reader/ReaderView.swift` | Replaces the Reader-mode web view when sanitization leaves nothing visible (image-only mail, remote images blocked): centered box-free `Theme.body` `.secondary` message + a grey-filled `TextPillButton` ("Show Original"). Feature-local; NOT a bird moment (it carries an action). |
| `TokenBuilderCard` | `Features/Compose/TokenBuilderCard.swift` | Structural editor card for a clicked `{{token}}` in the template editor: name field, type picker, option-list editor (reuses the sidebar insertion-line drag pattern). Feature-local. |
| `TemplateFillBar` | `Features/Compose/TemplateFillBar.swift` | The compose-footer template fill session bar: progress + typed inputs per field kind; Return advances, Back revisits, Esc bows out. Feature-local. |
| `ComposeAssistMenu` | `Features/Compose/ComposeAssistUI.swift` | The composer's **writing-help sparkles menu** beside the paperclip (format-bar row): Draft…, Proofread (its own item — it fixes errors, it is not a tone), Translate ▸ (Apple Translate's language set), then the Rewrite section (Friendlier/Firmer/Shorter/Custom…). Format-bar borderless-menu idiom + pointer cursor. Rendered only when `LLMConfig.isComposeConfigured` (the dormancy gate). Proofread + rewrites resolve their target at CLICK time — selection, else the whole draft — so the menu never goes stale. Feature-local. |
| `ComposeAssistBand` | `Features/Compose/ComposeAssistUI.swift` | The **proposal band** under the editor (metadata-band styling: `secondary.opacity(0.05)`, 24/10 padding). Running = spinner + verb + Cancel; proposal = scrollable preview (max 140pt) + engine·latency caption ("cached" at 0ms — the SQLite result cache answered) + Replace/Insert (accent-tinted) and Discard; failure explains itself + Dismiss. THE contract: assist output is always a proposal — never a silent mutation; Apply is one undoable edit (`applyAssistText` goes through `shouldChangeText`). Feature-local. |
| `TranslationStrip` | `Features/Reader/MessageTranslation.swift` | The slim per-message strip between a block's header and body when that message has a translation: "Translated to X · engine — **Show original**", or after a revert "X translation saved — **Show translation**" — never a dead end. The translation itself renders **inline as the block's body** (a text swap at the `htmlFor` seam — `displayTranslation`/`swappedHTML`; the render pipeline is untouched and the swap is view-only). Stored translations auto-show on any visit, thread view included; reverts are remembered per session. Feature-local. |
| `TranslationBand` | `Features/Reader/MessageTranslation.swift` | The band above the conversation, now TRANSIENT-only: an in-flight translation (spinner + Cancel) or a failure (+ Dismiss). Fed by the toolbar's translate menu (`isTranslateConfigured`-gated). Results persist per (message, language) in `assist.sqlite`. Feature-local. |
| `ComposeAssistPromptSheet` | `Features/Compose/ComposeAssistUI.swift` | The one-field instruction popover for Draft…/Custom… — Return runs, Esc cancels. Feature-local. |
| Thread-count pill | `Features/MessageList/MessageListView.swift` | The "› N" expand control on a thread row (feature-local one-off). |
| `HoverChipButton` | `Features/Reader/ReaderView.swift` | A LABELED toolbar action with `TriageButton`'s hover contract — faint chip hit area, hover deepen, pointing hand — sized by its label. The reader's Reply / Reply All / Forward cluster; `iconOnly` collapses on narrow panes. Feature-local; promote to `UI/` on second use. |
| Suspected-spam chip ("Spam?") | `Features/MessageList/MessageListView.swift` (ThreadRow) | The **heuristic spam question** on an inbox row: a `suspected-spam`-tag-driven orange capsule in `AssistantPill`'s verdict-pill silhouette (9pt semibold text, `.orange.opacity(0.18)` fill, explanation on hover). Independent of the assistant — it shows when the deterministic layers (rules/bogofilter) suspect a message, which by the 0.0.63 posture stays IN the inbox. Decorative, non-interactive (Rule #0 n/a) — the answer verbs are the context menu's spam pair and the reader's suspected-spam banner (`assistantBanner`'s deterministic twin, orange). |
| `AssistantPill` | `Features/MessageList/AssistantBadge.swift` | The mark beside a list row's subject. Three shapes for three categories: a **verdict capsule** (OK / Trusted / Flag? / Spam / Error / sparkles, `display.color.opacity(0.18)` fill, reason on hover); a **waiting dot** (7pt hollow circle, `secondary.opacity(0.45)` 1pt stroke, no capsule) while the message sits in the assistant's queue; and a **working glyph** (bare pulsing `sparkles`, 0.8s ease-in-out) while a call is in flight. Decorative, non-interactive (Rule #0 n/a). **Only live or actionable states get a mark** — *done* and *skipped* deliberately render nothing (the summary line is the success signal, and mail past the backlog cap is skipped forever, so a permanent dot on most of a mailbox would be unactionable noise). Precedence lives in `AssistantBadge.forRow`, not in the view. |

**`CalendarInviteCard`** — the reader's event card for a calendar-invite mail
(owner rulings 2026-07-19: an invite is the message's whole point, so it gets
a rich card layout — but as a **full-width flat band** in the strip stack, NOT
a floating inset box: no border, no corner radius, edge-to-edge like the
summary strip). Background `Theme.accent` 0.10 — deliberately stronger than
the summary strip's 0.05 accent wash so the two read as different surfaces in
both light and dark. Content padding `Theme.gutter` horizontal / 10 vertical,
which lands the date tile's left edge exactly under the summary strip's ✳.
Leading **date tile** (44×46): `MMM` month in `.caption2` accent caps over the
`Theme.title` day number, on a `.background` fill (`Theme.controlRadius`,
accent 0.35 hairline) so it reads as a calendar page in both appearances.
Text column: `Theme.subject` title (struck through on a CANCEL), `.callout`
`.secondary` when + where lines (location middle-truncated), 2-line `.callout`
`.tertiary` notes preview, optional `.caption` `.secondary` header line above
the title ("Invitation from Jane Doe" / "Your event" / "Bob accepted" /
"Cancelled"). RSVP row (METHOD:REQUEST, not self-organized): `TextPillButton`s
in a `FlowLayout` — Accept accent-filled, Tentative/Decline grey-filled, Open
in Calendar unfilled; after responding, quiet "Accepted ✓" text + a
`TriageMenu` (ellipsis, 22) to change it. Informational variants keep only the
Open in Calendar pill (grey-FILLED everywhere — unfilled read as floating
text). No bird, no icons in the text column — hierarchy is weight/color only.
While the card shows, the invite's own .ics chip is suppressed from the
attachment bar (the card IS that attachment's presentation; an unparseable
.ics keeps its chip as the fallback). The message LIST marks event-bearing
rows with a small `.caption2` `.secondary` `calendar` glyph beside the
paperclip, driven by the `event` tag (post-index retag pass).


### Folders (0.0.74) — nesting, membership chips

Gmail labels are IMAP folders, so they reuse the folder vocabulary rather than
inventing one.

- **Sidebar nesting.** `SidebarRow` already carries `indent` and a trailing
  chevron, so the folder tree needs no new component: indent by
  `depth * Theme.sidebarMemberIndent`, chevron on any row with children, click
  both selects and toggles — the account-group / nest-group behavior, so
  adjacent sections read identically. A **synthetic parent** (an IMAP
  `\Noselect` container with no maildir of its own) keeps the plain `folder`
  glyph and offers only Expand/Collapse and New Subfolder.
- **Folder-membership pills are COLOURED**, from `NestStyle.palette` (the appearance-aware
  7-colour set Nests already use), tinted 0.22 behind the leaf name. Two grey
  treatments were tried and both read as invisible on a dark row — a 9pt
  capsule has too little area for a subtle tint. This is not a new exception to
  the one-accent rule: Nests, the other user-created organisational object,
  already carry per-object palette colours. The colour comes from
  `NestStyle.stableColor(for:)` — an FNV hash of the label path, NOT
  `hashValue` (Swift seeds that per process, so a folder would change colour on
  every relaunch) — so nothing needs configuring and a folder looks the same in
  the list and the reader. On a SELECTED row the accent fill owns the colour,
  so the pill goes white-on-white rather than fighting it.
- **Only user folders take membership.** `MailFolder.isUserFolder` is the single
  definition: not a role folder (Inbox/Sent/Trash/… are where mail LIVES), and
  not the provider's namespace. That second test is a PREFIX match on
  `[Gmail]`/`[Google Mail]`, which catches malformed siblings like
  `[Gmail]Trash` — and is deliberately not "starts with a bracket", because
  `[Notion]` is a real user folder. It also excludes role-NAMED folders that
  never claimed a role: servers with an INBOX. namespace put their real
  Trash/Sent/Drafts under `INBOX/`, and those are server machinery, not
  labels. Keyed on the LEAF, so a genuine `INBOX/Receipts` still works.
- **The reader's membership chips.** Under `metadataBox`, styled exactly like
  `attachmentBar` (`FlowLayout`, `Theme.gutter`/10 padding,
  `secondary.opacity(0.04)`), rendered ONLY when the message carries a label —
  most mail carries none, and a new band starts from "no". Chips are
  **unfilled `TextPillButton`s**, not a new `LabelChip`: that component is
  already caption-medium text in a capsule with the hover fill and pointing
  hand, so a second one would be duplication. The chip shows the **leaf**, its
  tooltip the full path; removal is on its **context menu** (the most specific
  menu wins) rather than a hover ⨯ — that would mean growing a new affordance
  on a shared component for one caller. If hover-⨯ is ever wanted, add it as an
  optional trailing affordance ON `TextPillButton`, used everywhere.
- **Removal is always offered.** There is no disabled state and no copy-count
  concept in the UI: when unlabelling would expunge a message's only copy,
  `TriageEngine` moves the message to the archive instead. The undo toast
  carries the disclosure ("Removed label Receipts · moved to Archive") — the
  one place it belongs, since it is only interesting for the seconds after.

---

## Button taxonomy — which control for which job

| Job | Use |
|-----|-----|
| Icon-only action in a toolbar | `HoverIconButton` (or `TriageButton` in a dense triage cluster) |
| Toggleable filter | `FilterChip` |
| Primary action in a form/compose | native `Button(...).buttonStyle(.borderedProminent)` (e.g. **Send**, **Save**) |
| Secondary / inline text action | native `Button(...).buttonStyle(.link)` or `.bordered` |
| Alert / sheet / confirmation buttons | native `Button(..., role:)` — system styling, **no** custom component |
| Menu / context-menu items | native `Button` inside `Menu` / `.contextMenu` — system styling |
| Destructive action | confirm first (see DESIGN.md → Destructive actions) before deleting |

Native system buttons (alerts, menus, form Save/Send/Add) are **correct as-is** —
don't wrap them in hover components. The hover-chip components are only for
**icon buttons and pills** that live in our custom chrome.

---

## Cross-component interaction patterns

- **Pointer cursor:** anything that does something on click switches to
  `NSCursor.pointingHand` on hover. Built into every component above. (Text inputs
  use the I-beam instead.) A bare `Button`/`Image` you add yourself won't have it —
  another reason to use a component.
- **Selection:** message list = solid `Theme.accentNSColor` full-width fill,
  drawn by the NSTableView row view (`BrandSelectionRowView`; dimmed to 0.5
  alpha when not key). Sidebar = full-bleed neutral grey via `SidebarRow`.
  Settings/utility rows = `HoverRow`'s grey 0.30. One selection highlight per
  list.
- **Hover background:** subtle `secondary` fill, fading in ~0.12s.
- **Motion (the sweetness-pass doctrine, 0.0.57):** motion is only ever a
  **response to the user's own action** — never ambient, no shimmer/skeletons,
  no morphing transitions (ROADMAP's aesthetic north star). Tokens:
  `Theme.spring` (0.28/0.85 — capsule slide, star pop, toast entry; the
  sidebar chevron's curve promoted app-wide) and `Theme.draw` (0.35s easeOut —
  one-shot stroke draws). Every animation checks
  `accessibilityDisplayShouldReduceMotion` and degrades to the instant state
  (the `BirdOnWire` precedent). Interaction-gating is load-bearing: a re-render
  (selection change, list reload) must never replay a gesture's animation —
  key the trigger to the gesture, not to the state it produced.
- **Narrow list column (compact header):** below `ListColumnLayout.compactWidth`
  (440pt of *column* width, measured on the column — never the window) the list
  header folds: the search bar's auxiliary buttons collapse into one
  `HoverIconMenu` overflow (every action stays reachable; ⇧⌘F keeps working) and
  the quick-filter pills go icon-only with `.help` carrying the label. The search
  field compresses with the column but never below
  `ListColumnLayout.searchFieldMinWidth` (140pt). Nothing in the header may ever
  render wider than the column — an overflowing HStack clips under the sidebar.
- **Narrow reader column (toolbar folding):** the same pattern for the reader's
  action toolbar, through `ReaderColumnLayout` (measured on the reader column —
  never the window). Below `compactWidth` (740pt) the labeled Reply / Reply All /
  Forward buttons and the Load Images pill go icon-only with `.help` carrying
  the label (the reply group keeps its documented borderless treatment — same
  buttons, just icon-only); below `overflowWidth` (560pt) the triage cluster
  folds into one named "…" `TriageMenu`. Every label-bearing toolbar control is
  `.fixedSize()` — **nothing in the toolbar may ever wrap onto two lines or
  truncate a label**; fold earlier instead. Thresholds and the no-dead-zone
  arithmetic are pinned in `ReaderColumnLayoutTests`.
- **Drag & drop (reorder):** show an **insertion line** (2px accent capsule) at the
  exact drop slot, plus a **drop-into ring** for whole-container targets. See
  `Features/Sidebar/SidebarDnD.swift` (`AccountReorderDelegate`,
  `ContainerDropDelegate`). Reuse this pattern for any future reorderable list —
  never ship position-less drag with only the system "+" cursor.

---

## Documented exceptions (intentional, not deviations to "fix")

- **Inline search-clear "✕"** in the list search field is a plain `Button`
  (tertiary, lives *inside* the input box) — adding a hover chip there would look
  wrong. Inline field affordances may stay native.
- **Reader reply / reply-all / forward** are borderless **labeled** toolbar buttons
  (text + icon), a deliberately different treatment from the right-side
  `TriageButton` icon cluster. Two groups, two styles, on purpose.

If you add a new exception, list it here with the reason — otherwise it reads as an
accidental inconsistency.

---

## Checklist before adding/merging UI

- [ ] Reused an existing component (didn't inline a button/pill/row/input).
- [ ] If new, its spec is written in this file **and** it's a reusable `View` in `UI/`.
- [ ] Sizes/radii/colors come from `Theme` or match the component's cluster.
- [ ] Clickable → pointer cursor; hover → subtle highlight; selectable → accent.
- [ ] No new one-off that duplicates an existing shape.
