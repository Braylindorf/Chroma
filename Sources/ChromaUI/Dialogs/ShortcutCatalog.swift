// What Help ▸ Keyboard Shortcuts lists. Menu shortcuts are read from the running app's menu bar, so they can't differ
// from it. `keys` holds only what no menu item has: the keys the Start window, canvas, tools, panels and Select and Mask
// handle themselves. `ShortcutCatalogTests` presses each of them.
import AppKit
import ChromaTools

/// A key with its modifiers, or a click, drag or scroll with keys held.
struct KeyChord: Hashable {
    struct Modifiers: OptionSet, Hashable {
        let rawValue: Int
        /// Held like a modifier while clicking and dragging.
        static let space = Self(rawValue: 1 << 0)
        static let globe = Self(rawValue: 1 << 1)
        static let control = Self(rawValue: 1 << 2)
        static let option = Self(rawValue: 1 << 3)
        static let shift = Self(rawValue: 1 << 4)
        static let command = Self(rawValue: 1 << 5)

        /// In the order menus show them.
        fileprivate static let symbols: [(modifier: Self, symbol: String, name: String)] = [
            (.globe, "fn ", "Globe"), (.control, "⌃", "Control"), (.option, "⌥", "Option"), (.shift, "⇧", "Shift"), (.command, "⌘", "Command"),
        ]
    }

    var modifiers: Modifiers
    /// The key as menus show it ("R", "↑", "⎋"), or the rest of a gesture ("click", "drag a corner").
    var key: String
    var isGesture = false

    init(_ key: String) { self.init([], key) }

    init(_ modifiers: Modifiers, _ key: String) {
        self.modifiers = modifiers
        self.key = key
    }

    static func gesture(_ modifiers: Modifiers, _ action: String) -> Self {
        var chord = Self(modifiers, action)
        chord.isGesture = true
        return chord
    }

    /// The shortcut of a menu item, or nil if it has none.
    @MainActor init?(of item: NSMenuItem) {
        let character = item.keyEquivalent
        guard !character.isEmpty else { return nil }
        let flags = item.keyEquivalentModifierMask
        var modifiers: Modifiers = []
        if flags.contains(.function) { modifiers.insert(.globe) }
        if flags.contains(.control) { modifiers.insert(.control) }
        if flags.contains(.option) { modifiers.insert(.option) }
        if flags.contains(.command) { modifiers.insert(.command) }
        // AppKit also takes a capital letter for Shift.
        if flags.contains(.shift) || character != character.lowercased() { modifiers.insert(.shift) }
        self.init(modifiers, Key.symbol(for: character))
    }

    var text: String {
        let symbols = Modifiers.symbols.filter { modifiers.contains($0.modifier) }.map(\.symbol).joined()
        if isGesture { return ((modifiers.contains(.space) ? ["Space"] : []) + (symbols.isEmpty ? [] : [symbols]) + [key]).joined(separator: "-") }
        // A special key on its own reads better by name than by its symbol.
        return symbols.isEmpty ? Key.named[key]?.cap ?? key : symbols + key
    }

    /// The same in words, for VoiceOver.
    var spoken: String {
        ((modifiers.contains(.space) ? ["Space"] : []) + Modifiers.symbols.filter { modifiers.contains($0.modifier) }.map(\.name)
            + [isGesture ? key : Key.named[key]?.name ?? key]).joined(separator: " ")
    }

    /// Whether `typed` (lowercase) names this key. Part of a name is enough, but not one letter of it: "⌘D" isn't ⌘Delete.
    fileprivate func isNamed(_ typed: String) -> Bool {
        if key.lowercased() == typed { return true }
        let key = isGesture ? nil : Key.named[key]
        if key?.others.contains(typed) == true { return true }
        guard typed.count > 1 else { return false }
        return isGesture ? self.key.hasPrefix(typed) : key.map { $0.name.lowercased().hasPrefix(typed) || $0.cap.lowercased().hasPrefix(typed) } ?? false
    }
}

/// How keys look in menus and what they are called.
private enum Key {
    struct Name {
        /// What the key is called in the list when it is pressed alone.
        var cap: String
        var name: String
        /// Other ways to type it in the search field.
        var others: [String] = []
    }

    static let named: [String: Name] = [
        "↑": Name(cap: "↑", name: "Up Arrow"), "↓": Name(cap: "↓", name: "Down Arrow"),
        "←": Name(cap: "←", name: "Left Arrow"), "→": Name(cap: "→", name: "Right Arrow"),
        "↩": Name(cap: "Return", name: "Return"), "⌤": Name(cap: "Enter", name: "Enter"), "⇥": Name(cap: "Tab", name: "Tab"),
        "⎋": Name(cap: "Esc", name: "Escape"), "⌫": Name(cap: "Delete", name: "Delete", others: ["backspace"]),
        "⌦": Name(cap: "⌦", name: "Forward Delete"), "↖": Name(cap: "↖", name: "Home"), "↘": Name(cap: "↘", name: "End"),
        "⇞": Name(cap: "⇞", name: "Page Up"), "⇟": Name(cap: "⇟", name: "Page Down"),
        "'": Name(cap: "'", name: "Apostrophe", others: ["’", "quote"]), ";": Name(cap: ";", name: "Semicolon"),
        ",": Name(cap: ",", name: "Comma"), ".": Name(cap: ".", name: "Period"), "/": Name(cap: "/", name: "Slash"),
        "\\": Name(cap: "\\", name: "Backslash"), "`": Name(cap: "`", name: "Grave Accent"),
        "[": Name(cap: "[", name: "Left Bracket"), "]": Name(cap: "]", name: "Right Bracket"),
        "=": Name(cap: "=", name: "Equals", others: ["+", "plus"]), "-": Name(cap: "-", name: "Minus", others: ["−", "–"]),
        "🎤": Name(cap: "🎤", name: "Dictation Key"),
    ]

    private static let special: [Int: String] = [
        NSUpArrowFunctionKey: "↑", NSDownArrowFunctionKey: "↓", NSLeftArrowFunctionKey: "←", NSRightArrowFunctionKey: "→",
        NSCarriageReturnCharacter: "↩", NSNewlineCharacter: "↩", NSEnterCharacter: "⌤", NSTabCharacter: "⇥", NSBackTabCharacter: "⇥",
        0x1B: "⎋", 0x20: "Space", NSBackspaceCharacter: "⌫", NSDeleteCharacter: "⌦", NSDeleteFunctionKey: "⌦",
        NSHomeFunctionKey: "↖", NSEndFunctionKey: "↘", NSPageUpFunctionKey: "⇞", NSPageDownFunctionKey: "⇟",
    ]

    /// How a menu shows the key whose key equivalent is `character`.
    static func symbol(for character: String) -> String {
        guard let code = character.unicodeScalars.first.map({ Int($0.value) }) else { return character }
        if let symbol = special[code] { return symbol }
        if (NSF1FunctionKey...NSF35FunctionKey).contains(code) { return "F\(code - NSF1FunctionKey + 1)" }
        return character.uppercased()
    }
}

struct ShortcutEntry: Identifiable, Hashable {
    /// How an entry's keys relate.
    enum Relation {
        /// Any of them.
        case or
        /// The first to the last of a row of keys.
        case through
        /// One after the other.
        case then
        /// A tool's key, and the one that goes through the tools of its slot.
        case cycles
    }

    var section: String
    var name: String
    /// The submenu a menu item is in, whether or not the name shows it.
    var submenu: String?
    var chords: [KeyChord]
    var relation = Relation.or

    var id: [String] { [section, submenu ?? "", name, keys] }

    var keys: String { read(\.text, or: " / ", through: "…") }
    /// The keys in words, for VoiceOver.
    var spokenKeys: String { read(\.spoken, or: " or ", through: "to") }

    private func read(_ text: KeyPath<KeyChord, String>, or: String, through: String) -> String {
        let all = chords.map { $0[keyPath: text] }
        guard all.count > 1, let first = all.first, let last = all.last else { return all.first ?? "" }
        return switch relation {
        case .or: all.joined(separator: or)
        case .through: "\(first) \(through) \(last)"
        case .then: all.joined(separator: " then ")
        case .cycles: "\(first) (\(last) cycles)"
        }
    }
}

// MARK: - Search

/// What the search field asks for: part of a name, or keys, such as "⌘R", "cmd r" or "shift-command-t".
struct ShortcutQuery {
    let text: String
    private let modifiers: KeyChord.Modifiers
    /// What is left after the modifiers.
    private let key: String

    private static let words: [(String, KeyChord.Modifiers)] = [
        ("⌘", .command), ("⌥", .option), ("⇧", .shift), ("⌃", .control), ("command", .command), ("cmd", .command), ("option", .option),
        ("opt", .option), ("alt", .option), ("shift", .shift), ("control", .control), ("ctrl", .control),
    ]

    init(_ typed: String) {
        text = typed.trimmingCharacters(in: .whitespaces).lowercased()
        var rest = text, held: KeyChord.Modifiers = []
        while let (word, modifier) = Self.words.first(where: { word, _ in
            rest.hasPrefix(word) && (word.count == 1 || rest.dropFirst(word.count).first?.isLetter != true)
        }) {
            held.insert(modifier)
            rest = rest.dropFirst(word.count).trimmingCharacters(in: .whitespaces)
            // "cmd+r" and "cmd-r" join with the sign. In "cmd+" and "cmd -" it is the key.
            if rest.count > 1, rest.first == "+" || rest.first == "-" { rest = rest.dropFirst().trimmingCharacters(in: .whitespaces) }
        }
        modifiers = held
        key = rest
    }

    func matches(_ entry: ShortcutEntry) -> Bool {
        if text.isEmpty { return true }
        if [entry.name, entry.section, entry.submenu ?? ""].contains(where: { $0.lowercased().contains(text) }) { return true }
        if modifiers.isEmpty { return entry.keys.lowercased().contains(text) || entry.chords.contains { $0.isNamed(text) } }
        // Modifiers alone are the start of a shortcut. With a key they are all of it.
        return entry.chords.contains {
            key.isEmpty ? $0.modifiers.isSuperset(of: modifiers) : $0.modifiers.subtracting(.space) == modifiers && $0.isNamed(key)
        }
    }
}

// MARK: - The list

@MainActor
enum ShortcutCatalog {
    static func all(in mainMenu: NSMenu?) -> [ShortcutEntry] { tools + menuItems(in: mainMenu) + keys }

    /// The built tools in palette order.
    static var tools: [ShortcutEntry] {
        ToolPalette.clusters.joined().flatMap(\.tools).filter(\.isBuilt).map {
            let key = String($0.shortcut).uppercased(), hasOthers = $0.group.tools.filter(\.isBuilt).count > 1
            return ShortcutEntry(section: "Tools", name: $0.displayName, chords: [KeyChord(key)] + (hasOthers ? [KeyChord(.shift, key)] : []),
                                 relation: .cycles)
        }
    }

    // MARK: Menus

    /// Every item in the menu bar that has a shortcut, in menu order. It only reads: nothing is updated or opened.
    static func menuItems(in mainMenu: NSMenu?) -> [ShortcutEntry] {
        var found: [(section: String, submenu: String?, title: String, chord: KeyChord)] = []
        var uses: [String: Int] = [:]
        func visit(_ menu: NSMenu, _ section: String, _ submenu: String?) {
            // A hidden item, such as macOS's own View menu, answers no key. An alternate is not hidden.
            for item in menu.items where !item.isSeparatorItem && !item.isHidden {
                let title = listedTitle(item.title, inAppMenu: section == appMenu)
                uses[title, default: 0] += 1
                if let inner = item.submenu { visit(inner, section, [submenu, title].compactMap(\.self).joined(separator: " ▸ ")) }
                else if let chord = KeyChord(of: item) { found.append((section, submenu, title, chord)) }
            }
        }
        for (i, top) in (mainMenu?.items ?? []).enumerated() where !top.isHidden {
            uses[top.title, default: 0] += 1
            if let menu = top.submenu { visit(menu, i == 0 ? appMenu : top.title, nil) }
        }
        var entries: [ShortcutEntry] = []
        for item in found {
            // "Layer", "Levels" and "Again" say too little without their submenu. "Bring Forward" says enough.
            let isUnclear = uses[item.title, default: 0] > 1 || !item.title.contains(" ")
            let name = item.submenu.flatMap { isUnclear ? "\($0) ▸ \(item.title)" : nil } ?? item.title
            let entry = ShortcutEntry(section: item.section, name: name, submenu: item.submenu, chords: [item.chord])
            if !entries.contains(entry) { entries.append(entry) }
        }
        return entries
    }

    /// The first menu has the app's name, which is the executable's outside the app bundle.
    private static let appMenu = "Chroma"

    /// An item's title without what it says about the moment: the ellipsis, the step Undo would take back, and which
    /// way a switch goes.
    private static func listedTitle(_ title: String, inAppMenu: Bool) -> String {
        let title = title.hasSuffix("…") ? String(title.dropLast()) : title
        for action in ["Undo", "Redo"] where title.hasPrefix(action + " ") { return action }
        if title.hasPrefix("Last Filter (") { return "Last Filter" }
        if title.hasSuffix(" Clipping Mask") { return "Create or Release Clipping Mask" }
        for (one, other) in [("Show", "Hide"), ("Enter", "Exit")] where !inAppMenu {
            for verb in [one, other] where title.hasPrefix(verb + " ") { return "\(one) or \(other)" + title.dropFirst(verb.count) }
        }
        return title
    }

    // MARK: Keys outside the menus

    static let keys: [ShortcutEntry] = [
        row("Start window", "Search recent files or templates", KeyChord(.command, "F")),

        row("Canvas", "Pan", .gesture(.space, "drag")),
        row("Canvas", "Zoom in", .gesture([.space, .command], "click")),
        row("Canvas", "Zoom out", .gesture([.space, .option], "click")),
        row("Canvas", "Zoom at the pointer", .gesture(.option, "scroll"), .gesture(.command, "scroll")),
        row("Canvas", "Zoom out with the Zoom tool", .gesture(.option, "click")),
        row("Canvas", "Hide or show the tools, options and panels", KeyChord("⇥")),
        row("Canvas", "Hide or show the panels only", KeyChord(.shift, "⇥")),
        row("Canvas", "Finish what the tool has started", KeyChord("↩")),
        row("Canvas", "Cancel what the tool has started", KeyChord("⎋")),
        row("Canvas", "Clear the selected pixels, or delete the layer", KeyChord("⌫")),

        row("Colors", "Swap colors", KeyChord("X")),
        row("Colors", "Default colors", KeyChord("D")),
        row("Colors", "Pick a color while painting", .gesture(.option, "click")),
        row("Colors", "Pick the background color with the Eyedropper", .gesture(.option, "click")),

        row("Brushes", "Smaller brush", KeyChord("[")),
        row("Brushes", "Larger brush", KeyChord("]")),
        row("Brushes", "Softer brush", KeyChord(.shift, "[")),
        row("Brushes", "Harder brush", KeyChord(.shift, "]")),
        row("Brushes", "Brush or layer opacity 10–100%", digits(), relation: .through),
        row("Brushes", "Exact opacity, such as 45%", [KeyChord("4"), KeyChord("5")], relation: .then),
        row("Brushes", "Flow 10–100%", digits(.shift), relation: .through),
        row("Brushes", "Straight line from the last stroke", .gesture(.shift, "click")),
        row("Brushes", "Set the clone or healing source", .gesture(.option, "click")),

        row("Selection tools", "Add to the selection", .gesture(.shift, "drag")),
        row("Selection tools", "Subtract from the selection", .gesture(.option, "drag")),
        row("Selection tools", "Intersect with the selection", .gesture([.option, .shift], "drag")),
        row("Selection tools", "Draw a square or circle", .gesture(.shift, "while drawing")),
        row("Selection tools", "Draw a marquee from its center", .gesture(.option, "while drawing")),
        row("Selection tools", "Move a marquee while drawing it", .gesture(.space, "drag")),
        row("Selection tools", "Take back the last lasso point", KeyChord("⌫")),

        row("Move and path tools", "Move by 1 pixel", arrows()),
        row("Move and path tools", "Move by 10 pixels", arrows(.shift)),
        row("Move and path tools", "Move without snapping", .gesture(.command, "drag")),

        row("Free Transform", "Apply", KeyChord("↩")),
        row("Free Transform", "Cancel", KeyChord("⎋")),
        row("Free Transform", "Scale width and height separately", .gesture(.shift, "drag a corner")),
        row("Free Transform", "Scale from the reference point", .gesture(.option, "drag a corner")),
        row("Free Transform", "Take the reference point from the middle", .gesture(.option, "drag the middle")),
        row("Free Transform", "Distort", .gesture(.command, "drag a corner")),
        row("Free Transform", "Perspective", .gesture([.option, .shift, .command], "drag a corner")),
        row("Free Transform", "Rotate in steps of 15°", .gesture(.shift, "drag outside the box")),

        row("Pen tool", "Select points", .gesture(.command, "click")),
        row("Pen tool", "Convert a point", .gesture(.option, "click")),
        row("Pen tool", "Delete the selected points", KeyChord("⌫")),
        row("Pen tool", "Finish the path", KeyChord("↩"), KeyChord("⎋")),

        row("Type tool", "Finish typing", KeyChord(.command, "↩")),
        row("Type tool", "Cancel typing", KeyChord("⎋")),

        row("Layers panel", "Select the layer above or below", KeyChord("↑"), KeyChord("↓")),
        row("Layers panel", "Select several layers", KeyChord(.shift, "↑"), KeyChord(.shift, "↓")),
        row("Layers panel", "Move the layer up or down", KeyChord(.command, "↑"), KeyChord(.command, "↓")),
        row("Layers panel", "Close or open a group", KeyChord("←"), KeyChord("→")),
        row("Layers panel", "Rename", KeyChord("↩")),
        row("Layers panel", "Show or hide", KeyChord("Space")),
        row("Layers panel", "Delete", KeyChord("⌫")),
        row("Layers panel", "Show only this layer", .gesture(.option, "click the eye")),
        row("Layers panel", "Select the layer's pixels", .gesture(.command, "click the thumbnail")),
        row("Layers panel", "Select the mask's shape", .gesture(.command, "click the mask")),
        row("Layers panel", "Turn the mask off or on", .gesture(.shift, "click the mask")),
        row("Layers panel", "Clip to the layer below", .gesture(.option, "click between two layers")),

        row("Paths panel", "Select the path above or below", KeyChord("↑"), KeyChord("↓")),
        row("Paths panel", "Rename", KeyChord("↩")),
        row("Paths panel", "Delete", KeyChord("⌫")),
        row("Paths panel", "Deselect the path", KeyChord("⎋")),
        row("Paths panel", "Load the path as a selection", .gesture(.command, "click the thumbnail")),

        row("History panel", "Go back or forward a step", KeyChord("↑"), KeyChord("↓")),

        row("Select and Mask", "Smaller brush", KeyChord("[")),
        row("Select and Mask", "Larger brush", KeyChord("]")),
        row("Select and Mask", "Erase brush strokes", .gesture(.option, "drag")),
        row("Select and Mask", "Undo a brush stroke", KeyChord(.command, "Z")),
        row("Select and Mask", "Redo a brush stroke", KeyChord([.shift, .command], "Z")),
        row("Select and Mask", "Pan", .gesture(.space, "drag")),
        row("Select and Mask", "Zoom in", KeyChord(.command, "=")),
        row("Select and Mask", "Zoom out", KeyChord(.command, "-")),
        row("Select and Mask", "Fit the picture", KeyChord(.command, "0")),
        row("Select and Mask", "100%", KeyChord(.command, "1")),
    ]

    private static func row(_ section: String, _ name: String, _ chords: KeyChord...) -> ShortcutEntry { row(section, name, chords) }
    private static func row(_ section: String, _ name: String, _ chords: [KeyChord], relation: ShortcutEntry.Relation = .or) -> ShortcutEntry {
        ShortcutEntry(section: section, name: name, chords: chords, relation: relation)
    }
    private static func digits(_ modifiers: KeyChord.Modifiers = []) -> [KeyChord] { [1, 2, 3, 4, 5, 6, 7, 8, 9, 0].map { KeyChord(modifiers, "\($0)") } }
    private static func arrows(_ modifiers: KeyChord.Modifiers = []) -> [KeyChord] { ["←", "→", "↑", "↓"].map { KeyChord(modifiers, $0) } }
}
