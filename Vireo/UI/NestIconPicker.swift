import SwiftUI
import AppKit

/// The Nest icon/color vocabulary (Notion-style page icons): a curated,
/// categorized set of line-weight SF Symbols plus a short theme-derived palette.
/// Stored on `SavedSearch` as the symbol name and a palette KEY (never a raw
/// color value), so the rendered color can stay light/dark aware here.
///
/// Every symbol name is verified by `NestStyleTests` — an invalid SF Symbol
/// renders as a silent blank cell, so additions must pass the resolve test.
enum NestStyle {
    /// The default nest icon — a vireo keeps its mail in nests.
    static let defaultIcon = "bird"

    struct SymbolCategory: Identifiable {
        let name: String
        let symbols: [String]
        var id: String { name }
    }

    /// Notion-inspired categories, most-mail-relevant first.
    static let categories: [SymbolCategory] = [
        SymbolCategory(name: "Mail", symbols: [
            "bird", "tray", "tray.2", "tray.full", "envelope", "envelope.open",
            "envelope.badge", "paperplane", "archivebox", "shippingbox", "xmark.bin",
        ]),
        SymbolCategory(name: "Marks", symbols: [
            "flag", "star", "heart", "tag", "bookmark", "pin", "bell", "sparkles",
            "bolt", "flame", "drop", "snowflake", "moon", "sun.max", "cloud",
            "cloud.rain", "rainbow", "eye", "checkmark.circle",
            "exclamationmark.triangle", "questionmark.circle", "number", "infinity",
        ]),
        SymbolCategory(name: "People", symbols: [
            "person", "person.2", "person.3", "person.crop.circle",
            "person.wave.2", "figure.wave", "figure.2.arms.open",
            "figure.2.and.child.holdinghands", "figure.child", "figure.walk",
            "figure.run", "hand.raised", "hand.thumbsup", "face.smiling",
            "brain", "crown",
        ]),
        SymbolCategory(name: "Work & School", symbols: [
            "briefcase", "graduationcap", "book", "books.vertical", "doc.text",
            "folder", "newspaper", "magazine", "pencil", "paperclip", "calendar",
            "clock", "alarm", "hourglass", "chart.bar", "chart.pie",
            "chart.line.uptrend.xyaxis", "list.bullet", "checklist", "printer",
            "ruler", "lightbulb",
        ]),
        SymbolCategory(name: "Money & Shopping", symbols: [
            "banknote", "creditcard", "cart", "bag", "basket", "gift",
            "dollarsign.circle", "percent", "building.columns",
        ]),
        SymbolCategory(name: "Home & Food", symbols: [
            "house", "building.2", "building", "key", "lock", "bed.double", "sofa",
            "chair", "washer", "trash", "wrench.and.screwdriver", "hammer",
            "paintbrush", "scissors", "fork.knife", "cup.and.saucer", "wineglass",
            "birthday.cake", "carrot",
        ]),
        SymbolCategory(name: "Travel & Places", symbols: [
            "airplane", "car", "bus", "tram", "bicycle", "scooter", "fuelpump",
            "mappin.and.ellipse", "map", "globe", "mountain.2", "beach.umbrella",
            "tent", "sailboat", "ferry", "suitcase", "signpost.right",
        ]),
        SymbolCategory(name: "Nature & Animals", symbols: [
            "leaf", "tree", "pawprint", "tortoise", "hare", "ant", "ladybug",
            "fish", "lizard", "dog", "cat", "water.waves", "wind", "camera.macro",
            "atom",
        ]),
        SymbolCategory(name: "Tech & Media", symbols: [
            "laptopcomputer", "desktopcomputer", "iphone", "gamecontroller",
            "headphones", "music.note", "mic", "camera", "photo", "film", "tv",
            "play.circle", "speaker.wave.2", "wifi",
            "antenna.radiowaves.left.and.right", "network", "apple.terminal",
            "curlybraces", "chevron.left.forwardslash.chevron.right", "cpu",
            "externaldrive", "server.rack", "keyboard", "puzzlepiece",
        ]),
        SymbolCategory(name: "Activities & Health", symbols: [
            "trophy", "medal", "dumbbell", "sportscourt", "football", "basketball",
            "baseball", "soccerball", "tennis.racket", "cross.case", "pills",
            "bandage", "stethoscope", "lungs", "dice", "guitars", "theatermasks",
            "balloon", "party.popper",
        ]),
        SymbolCategory(name: "Symbols & Shapes", symbols: [
            "checkmark", "checkmark.seal", "xmark", "xmark.circle",
            "plus.circle", "minus.circle", "asterisk", "at", "info.circle",
            "star.circle", "seal", "shield", "circle", "square", "triangle",
            "diamond", "hexagon",
        ]),
        SymbolCategory(name: "Numbers", symbols: [
            "0.circle", "1.circle", "2.circle", "3.circle", "4.circle",
            "5.circle", "6.circle", "7.circle", "8.circle", "9.circle",
        ]),
        SymbolCategory(name: "Letters", symbols: [
            "a.circle", "b.circle", "c.circle", "d.circle", "e.circle",
            "f.circle", "g.circle", "h.circle", "i.circle", "j.circle",
            "k.circle", "l.circle", "m.circle", "n.circle", "o.circle",
            "p.circle", "q.circle", "r.circle", "s.circle", "t.circle",
            "u.circle", "v.circle", "w.circle", "x.circle", "y.circle",
            "z.circle",
        ]),
    ]

    /// Flat list (test surface + anything that needs "all symbols").
    static var symbols: [String] { categories.flatMap(\.symbols) }

    /// Search aliases — plain words people actually type, mapped to symbols
    /// whose SF names wouldn't match them ("puppy" → dog, "money" → banknote).
    /// Symbol-name substrings already match without an entry here.
    static let keywords: [String: [String]] = [
        "money": ["banknote", "creditcard", "dollarsign.circle", "building.columns"],
        "cash": ["banknote", "dollarsign.circle"],
        "bank": ["building.columns", "banknote"],
        "shopping": ["cart", "bag", "basket", "creditcard"],
        "store": ["cart", "bag", "basket"],
        "pets": ["pawprint", "dog", "cat", "fish", "lizard", "tortoise", "hare"],
        "puppy": ["dog"],
        "kitten": ["cat"],
        "animal": ["pawprint", "dog", "cat", "fish", "lizard", "tortoise", "hare",
                   "ant", "ladybug", "bird"],
        "food": ["fork.knife", "cup.and.saucer", "wineglass", "birthday.cake",
                 "carrot", "basket"],
        "coffee": ["cup.and.saucer"],
        "drink": ["wineglass", "cup.and.saucer"],
        "restaurant": ["fork.knife"],
        "school": ["graduationcap", "book", "books.vertical", "pencil", "ruler"],
        "work": ["briefcase", "calendar", "chart.bar", "doc.text", "printer"],
        "job": ["briefcase"],
        "office": ["briefcase", "printer", "paperclip"],
        "meeting": ["calendar", "person.2", "person.3"],
        "family": ["person.2", "person.3", "house",
                   "figure.2.and.child.holdinghands", "figure.walk"],
        "kids": ["figure.child", "person.3", "balloon", "gamecontroller"],
        "baby": ["figure.child", "figure.2.and.child.holdinghands"],
        "personal": ["person", "person.crop.circle", "house", "heart"],
        "friends": ["person.2", "person.wave.2", "face.smiling"],
        "couple": ["figure.2.arms.open", "heart"],
        "partner": ["figure.2.arms.open", "heart"],
        "hello": ["person.wave.2", "figure.wave", "hand.raised"],
        "contact": ["person.crop.circle", "person"],
        "users": ["person", "person.2", "person.3", "person.crop.circle"],
        "humans": ["person", "person.2", "person.3", "figure.walk"],
        "group": ["person.2", "person.3"],
        "team": ["person.2", "person.3", "figure.2.arms.open"],
        "everyone": ["person.3"],
        "avatar": ["person.crop.circle", "face.smiling"],
        "profile": ["person.crop.circle", "person"],
        "account": ["person.crop.circle", "person", "tray"],
        "love": ["heart"],
        "important": ["flag", "star", "exclamationmark.triangle", "bell", "pin"],
        "urgent": ["exclamationmark.triangle", "bell", "bolt", "flame"],
        "warning": ["exclamationmark.triangle"],
        "idea": ["lightbulb", "brain", "sparkles"],
        "travel": ["airplane", "suitcase", "map", "globe", "tent", "sailboat",
                   "car", "ferry", "beach.umbrella"],
        "vacation": ["beach.umbrella", "airplane", "suitcase", "tent", "sailboat"],
        "trip": ["airplane", "suitcase", "map", "car"],
        "flight": ["airplane"],
        "boat": ["sailboat", "ferry"],
        "bike": ["bicycle"],
        "gas": ["fuelpump"],
        "location": ["mappin.and.ellipse", "map", "signpost.right"],
        "weather": ["cloud", "cloud.rain", "sun.max", "snowflake", "wind", "rainbow"],
        "rain": ["cloud.rain", "drop"],
        "winter": ["snowflake"],
        "summer": ["sun.max", "beach.umbrella"],
        "plant": ["leaf", "tree", "camera.macro", "carrot"],
        "flower": ["camera.macro"],
        "garden": ["leaf", "tree", "camera.macro", "carrot"],
        "computer": ["laptopcomputer", "desktopcomputer", "keyboard", "cpu"],
        "code": ["curlybraces", "chevron.left.forwardslash.chevron.right",
                 "apple.terminal", "laptopcomputer"],
        "dev": ["curlybraces", "chevron.left.forwardslash.chevron.right",
                "apple.terminal"],
        "phone": ["iphone"],
        "music": ["music.note", "headphones", "guitars", "speaker.wave.2"],
        "movie": ["film", "tv", "play.circle"],
        "video": ["film", "tv", "play.circle", "camera"],
        "game": ["gamecontroller", "dice", "puzzlepiece"],
        "photo": ["camera", "photo"],
        "internet": ["wifi", "network", "globe"],
        "server": ["server.rack", "externaldrive", "network"],
        "health": ["cross.case", "pills", "bandage", "stethoscope", "lungs",
                   "heart"],
        "doctor": ["stethoscope", "cross.case", "bandage"],
        "medicine": ["pills", "cross.case"],
        "gym": ["dumbbell", "figure.run", "sportscourt"],
        "exercise": ["dumbbell", "figure.run", "figure.walk", "bicycle"],
        "sports": ["football", "basketball", "baseball", "soccerball",
                   "tennis.racket", "sportscourt", "trophy", "medal"],
        "win": ["trophy", "medal", "crown"],
        "party": ["party.popper", "balloon", "birthday.cake", "wineglass",
                  "theatermasks"],
        "birthday": ["birthday.cake", "balloon", "gift", "party.popper"],
        "celebrate": ["party.popper", "balloon", "sparkles"],
        "present": ["gift"],
        "home": ["house", "sofa", "bed.double", "key", "chair"],
        "repair": ["wrench.and.screwdriver", "hammer"],
        "tools": ["wrench.and.screwdriver", "hammer", "paintbrush", "scissors"],
        "diy": ["hammer", "paintbrush", "wrench.and.screwdriver"],
        "laundry": ["washer"],
        "delete": ["trash", "xmark.bin"],
        "security": ["lock", "key", "eye"],
        "password": ["lock", "key"],
        "news": ["newspaper", "magazine"],
        "read": ["book", "books.vertical", "newspaper", "magazine", "eye"],
        "write": ["pencil", "doc.text"],
        "notes": ["doc.text", "pencil", "list.bullet"],
        "todo": ["checklist", "checkmark.circle", "list.bullet"],
        "done": ["checkmark.circle", "checkmark", "checkmark.seal"],
        "approve": ["checkmark.seal", "hand.thumbsup"],
        "verified": ["checkmark.seal", "seal", "shield"],
        "cancel": ["xmark", "xmark.circle"],
        "reject": ["xmark", "xmark.circle", "hand.raised"],
        "add": ["plus.circle"],
        "remove": ["minus.circle", "trash"],
        "alphabet": ["a.circle", "b.circle", "c.circle"],
        "time": ["clock", "alarm", "hourglass", "calendar"],
        "date": ["calendar"],
        "stats": ["chart.bar", "chart.pie", "chart.line.uptrend.xyaxis"],
        "graph": ["chart.bar", "chart.pie", "chart.line.uptrend.xyaxis"],
        "science": ["atom", "brain"],
        "ocean": ["water.waves", "fish", "sailboat"],
        "swim": ["water.waves"],
        "night": ["moon"],
        "fire": ["flame"],
        "energy": ["bolt", "flame"],
        "question": ["questionmark.circle"],
        "help": ["questionmark.circle"],
        "smile": ["face.smiling"],
        "happy": ["face.smiling", "party.popper"],
        "send": ["paperplane"],
        "inbox": ["tray", "tray.full", "envelope"],
        "letter": ["envelope", "envelope.open"],
        "package": ["shippingbox", "gift"],
        "box": ["shippingbox", "archivebox", "xmark.bin"],
    ]

    /// Search: symbol-name substring, alias keywords, and category names all
    /// match. Returns symbols in category order, deduped. Empty needle → [].
    static func search(_ needle: String) -> [String] {
        let q = needle.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return [] }
        var hits: [String] = []
        for category in categories {
            if category.name.lowercased().contains(q) {
                hits.append(contentsOf: category.symbols)
            } else {
                hits.append(contentsOf: category.symbols.filter { $0.contains(q) })
            }
        }
        for (word, symbols) in keywords where word.hasPrefix(q) {
            hits.append(contentsOf: symbols)
        }
        var seen = Set<String>()
        return hits.filter { seen.insert($0).inserted }
    }

    struct PaletteColor: Identifiable {
        let key: String
        let name: String
        let color: Color
        var id: String { key }
    }

    /// Light/dark-aware brand-adjacent palette. Dark variants are lifted so a
    /// small glyph stays legible on the dark sidebar (same trick as `Theme.flag`).
    static let palette: [PaletteColor] = [
        PaletteColor(key: "violet", name: "Violet", color: dynamic(0x7C4585, 0xA66BB5)),
        PaletteColor(key: "raspberry", name: "Raspberry", color: dynamic(0xC95792, 0xC95792)),
        PaletteColor(key: "amber", name: "Amber", color: dynamic(0xD9912F, 0xF8B55F)),
        PaletteColor(key: "teal", name: "Teal", color: dynamic(0x2A7F7F, 0x5FBFBF)),
        PaletteColor(key: "blue", name: "Blue", color: dynamic(0x3B6EA8, 0x7FA8D9)),
        PaletteColor(key: "green", name: "Green", color: dynamic(0x3E7C4F, 0x74B584)),
        PaletteColor(key: "orange", name: "Orange", color: dynamic(0xC25E2F, 0xE8895B)),
    ]

    /// A STABLE palette colour for a name that has no user-chosen one — label
    /// pills (0.0.74), so "Receipts" is the same colour on every row and across
    /// launches without anyone configuring anything.
    ///
    /// FNV-1a, not `hashValue`: Swift seeds its hasher randomly per PROCESS, so
    /// a label would change colour on every relaunch.
    static func stableColor(for key: String) -> Color {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in key.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return palette[Int(hash % UInt64(palette.count))].color
    }

    /// nil / unknown key → nil, meaning "use the row's default grey".
    static func color(forKey key: String?) -> Color? {
        guard let key else { return nil }
        return palette.first { $0.key == key }?.color
    }

    private static func dynamic(_ light: Int, _ dark: Int) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                           green: CGFloat((hex >> 8) & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        })
    }
}

/// Icon + color picker popover for a Nest ("Change Icon…" in the sidebar context
/// menu). Live-apply: every tap calls `onChange` immediately (Notion model — no
/// OK button); the popover stays up so you can try combinations. A search field
/// filters the categorized grid by symbol name (Notion's picker model).
struct NestIconPicker: View {
    let icon: String?     // current symbol override (nil = the row's default)
    let color: String?    // current palette key (nil = default grey)
    /// The symbol the row shows when no override is set (bird for nests,
    /// person for accounts, …). Picking it stores nil — "back to default".
    var defaultIcon: String = NestStyle.defaultIcon
    let onChange: (_ icon: String?, _ color: String?) -> Void

    @State private var searchText = ""

    private let columns = Array(repeating: GridItem(.fixed(30), spacing: 4), count: 7)

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            searchField
            HStack(spacing: 6) {
                defaultColorSwatch
                ForEach(NestStyle.palette) { entry in
                    colorSwatch(entry)
                }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if filteredCategories.isEmpty {
                        Text("No icons match “\(searchText)”")
                            .font(.caption).foregroundStyle(.secondary)
                            .padding(.top, 8)
                            .frame(maxWidth: .infinity, alignment: .center)
                    }
                    ForEach(filteredCategories) { category in
                        if !isSearching {
                            Text(category.name.uppercased())
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .padding(.top, 2)
                        }
                        LazyVGrid(columns: columns, spacing: 4) {
                            ForEach(category.symbols, id: \.self) { symbol in
                                symbolCell(symbol)
                            }
                        }
                    }
                }
                .padding(.bottom, 4)
            }
            .frame(height: 300)
        }
        .padding(12)
        .frame(width: 286)
    }

    // MARK: - Search

    private var isSearching: Bool {
        !searchText.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// Searching flattens the categories into one "Results" grid — names,
    /// alias keywords ("puppy" → dog), and category names all match.
    private var filteredCategories: [NestStyle.SymbolCategory] {
        guard isSearching else { return NestStyle.categories }
        let hits = NestStyle.search(searchText)
        return hits.isEmpty ? [] : [NestStyle.SymbolCategory(name: "Results", symbols: hits)]
    }

    private var searchField: some View {
        HStack(spacing: 5) {
            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass")
                    .font(.caption).foregroundStyle(.secondary)
                TextField("Search icons", text: $searchText)
                    .textFieldStyle(.plain).font(.caption)
                if !searchText.isEmpty {
                    HoverIconButton(size: CGSize(width: 16, height: 16),
                                    action: { searchText = "" }) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption2).foregroundStyle(.tertiary)
                    }
                }
            }
            .padding(.horizontal, 7).padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: Theme.controlRadius)
                .fill(.quaternary.opacity(0.5)))
            // Back to the row's stock look (default symbol may not be in the
            // grid at all — e.g. an account's person icon).
            if icon != nil || color != nil {
                TextPillButton(title: "Reset", tint: .secondary) { onChange(nil, nil) }
            }
        }
    }

    // MARK: - Colors

    private var currentColor: Color { NestStyle.color(forKey: color) ?? .secondary }

    /// The "no color" swatch — a slashed grey circle, like a formatting reset.
    private var defaultColorSwatch: some View {
        HoverIconButton(size: CGSize(width: 22, height: 22),
                        action: { onChange(icon, nil) }) {
            Circle().strokeBorder(Color.secondary, lineWidth: 1.5)
                .frame(width: 14, height: 14)
                .overlay(Image(systemName: "line.diagonal")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(Color.secondary))
                .overlay(selectionRing(active: color == nil))
        }
        .help("Default")
    }

    private func colorSwatch(_ entry: NestStyle.PaletteColor) -> some View {
        HoverIconButton(size: CGSize(width: 22, height: 22),
                        action: { onChange(icon, entry.key) }) {
            Circle().fill(entry.color)
                .frame(width: 14, height: 14)
                .overlay(selectionRing(active: color == entry.key))
        }
        .help(entry.name)
    }

    private func selectionRing(active: Bool) -> some View {
        Circle().strokeBorder(active ? Theme.accent : .clear, lineWidth: 1.5)
            .frame(width: 20, height: 20)
    }

    // MARK: - Symbols

    private func symbolCell(_ symbol: String) -> some View {
        let isCurrent = symbol == (icon ?? defaultIcon)
        return HoverIconButton(size: CGSize(width: 30, height: 30),
                               action: { onChange(symbol == defaultIcon ? nil : symbol, color) }) {
            Image(systemName: symbol)
                .font(.system(size: 13))
                .foregroundStyle(isCurrent ? currentColor : Color.secondary)
        }
        .overlay(RoundedRectangle(cornerRadius: Theme.controlRadius)
            .strokeBorder(isCurrent ? Theme.accent : .clear, lineWidth: 1.5))
        .help(symbol)
    }
}
