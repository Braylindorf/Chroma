import CoreText
import Foundation
import Synchronization

/// The letters drawn for a text. They are the typed ones, except where a run's caps put capitals in their place.
struct DrawnText {
    /// Part of a run that is drawn one way.
    struct Piece {
        /// In the drawn letters.
        var range: NSRange
        let run: Int
        /// Capitals made smaller, where the font has no small ones of its own.
        let isReduced: Bool
    }

    private(set) var string: String
    private(set) var pieces: [Piece] = []
    /// Nil while the two strings have the same positions.
    private(set) var positions: DrawnPositions?

    init(_ text: TextContent) {
        string = text.string
        let runs = text.runs
        guard runs.contains(where: { $0.style.caps != nil }) else {
            pieces = runs.enumerated().map { Piece(range: $1.range, run: $0, isReduced: false) }
            return
        }
        let typed = Array(text.string.utf16)
        var units: [UInt16] = []
        var positions = DrawnPositions()
        units.reserveCapacity(typed.count)

        func keep(upTo end: Int) {
            for unit in typed[positions.typedCount..<end] {
                units.append(unit)
                positions.append(typed: 1, drawn: 1)
            }
        }
        for (index, run) in runs.enumerated() {
            keep(upTo: run.range.location)
            let end = NSMaxRange(run.range)
            func add(isReduced: Bool, _ draw: () -> Void) {
                let start = units.count
                draw()
                let length = units.count - start
                if let last = pieces.last, last.run == index, last.isReduced == isReduced, NSMaxRange(last.range) == start {
                    pieces[pieces.count - 1].range.length += length
                } else {
                    pieces.append(Piece(range: NSRange(location: start, length: length), run: index, isReduced: isReduced))
                }
            }
            guard let caps = run.style.caps, caps != .normal else {
                add(isReduced: false) { keep(upTo: end) }
                continue
            }
            let name = run.style.fontName ?? text.fontName
            for character in String(decoding: typed[run.range.location..<end], as: UTF16.self) {
                let hasCapital = character.unicodeScalars.contains { $0.properties.changesWhenUppercased }
                guard hasCapital, caps == .all || !SmallCapitals.hasOwn(for: character, fontName: name) else {
                    add(isReduced: false) { keep(upTo: positions.typedCount + character.utf16.count) }
                    continue
                }
                add(isReduced: caps == .small) {
                    for scalar in character.unicodeScalars {
                        let capital = scalar.properties.uppercaseMapping.utf16
                        units.append(contentsOf: capital)
                        positions.append(typed: UTF16.width(scalar), drawn: capital.count)
                    }
                }
            }
        }
        keep(upTo: typed.count)
        string = String(decoding: units, as: UTF16.self)
        if positions.differ { self.positions = positions.finished() }
    }
}

/// How the positions of typed and drawn letters line up, in UTF-16 units. Core Text counts drawn ones.
struct DrawnPositions {
    /// The drawn position of each typed one.
    private var drawn: [Int] = []
    /// The typed position of each drawn one: inside a longer capital, the start of its typed letter.
    private var typed: [Int] = []
    private(set) var differ = false

    var typedCount: Int { drawn.count }

    mutating func append(typed typedLength: Int, drawn drawnLength: Int) {
        let start = (typed: drawn.count, drawn: typed.count)
        differ = differ || typedLength != drawnLength
        for i in 0..<typedLength { drawn.append(start.drawn + min(i, drawnLength - 1)) }
        for i in 0..<drawnLength { typed.append(typedLength == drawnLength ? start.typed + i : start.typed) }
    }

    /// With the positions after the last letter.
    func finished() -> Self {
        var result = self
        result.drawn.append(typed.count)
        result.typed.append(drawn.count)
        return result
    }

    func drawn(_ index: Int) -> Int { drawn[clamp(index, 0, drawn.count - 1)] }
    func typed(_ index: Int) -> Int { typed[clamp(index, 0, typed.count - 1)] }

    /// A line's length in drawn letters, changed so it ends between two typed ones: before the one it would split, or
    /// after it when the line has no other.
    func wholeLetters(_ start: Int, _ count: Int) -> Int {
        var end = typed(start + count)
        if drawn(end) == start + count { return count }
        if drawn(end) <= start { repeat { end += 1 } while drawn(end) <= start }
        return drawn(end) - start
    }
}

enum SmallCapitals {
    /// The size of a capital that stands in for a small one.
    static let reduction: CGFloat = 0.7

    /// The font with its own small capitals turned on.
    static func font(_ font: CTFont) -> CTFont {
        // Fonts describe them by either of two features.
        let features = [(kLowerCaseType, kLowerCaseSmallCapsSelector), (kLetterCaseType, 3)].map {
            [kCTFontFeatureTypeIdentifierKey: $0.0, kCTFontFeatureSelectorIdentifierKey: $0.1]
        }
        let descriptor = CTFontDescriptorCreateWithAttributes([kCTFontFeatureSettingsAttribute: features] as CFDictionary)
        return CTFontCreateCopyWithAttributes(font, 0, nil, descriptor)
    }

    static func reduced(_ font: CTFont) -> CTFont {
        CTFontCreateCopyWithAttributes(font, CTFontGetSize(font) * reduction, nil, nil)
    }

    private struct Key: Hashable { let fontName: String; let character: Character }
    private static let known = Mutex<[Key: Bool]>([:])

    /// Whether the font has a small capital for a letter. Many have them for some alphabets only.
    static func hasOwn(for character: Character, fontName: String) -> Bool {
        let key = Key(fontName: fontName, character: character)
        if let known = known.withLock({ $0[key] }) { return known }
        let font = TextLayout.font(named: fontName, size: 12)
        let result = glyphs(of: character, in: font) != glyphs(of: character, in: Self.font(font))
        known.withLock {
            if $0.count > 4096 { $0.removeAll() }
            $0[key] = result
        }
        return result
    }

    private static func glyphs(of character: Character, in font: CTFont) -> [CGGlyph] {
        let string = NSAttributedString(string: String(character), attributes: [TextLayout.fontKey: font])
        return (CTLineGetGlyphRuns(CTLineCreateWithAttributedString(string)) as! [CTRun]).flatMap { run in
            var glyphs = [CGGlyph](repeating: 0, count: CTRunGetGlyphCount(run))
            CTRunGetGlyphs(run, CFRange(), &glyphs)
            return glyphs
        }
    }
}
