import ChromaCore
import CoreGraphics
import CoreText
import Foundation
import Testing

/// Caps, letter scale and paragraph spacing: what `TextLayout` places and `TextRenderer` draws, against the same letters
/// typed or drawn directly.
@Suite struct TextCapsScaleTests {
    enum Mode: String, CaseIterable {
        case rgb8, rgb16, rgb32, grayscale, lab
        var document: Document {
            var document = Document(size: IntSize(width: 8, height: 8), background: .clear)
            switch self {
            case .rgb8: break
            case .rgb16: document.convertColorMode(to: .rgb, depth: .sixteen)
            case .rgb32: document.convertColorMode(to: .rgb, depth: .thirtyTwo)
            case .grayscale: document.convertColorMode(to: .grayscale, depth: .eight)
            case .lab: document.convertColorMode(to: .lab, depth: .sixteen)
            }
            return document
        }
    }

    private static let red = RGBA(r: 0.9, g: 0.2, b: 0.1)

    private static func text(_ string: String, _ font: String = "HelveticaNeue", size: Double = 40, box: CGSize? = nil,
                             _ alignment: ChromaCore.TextAlignment = .left) -> TextContent {
        var t = TextContent(string: string, fontName: font, fontSize: size, color: red, alignment: alignment)
        t.origin = CGPoint(x: 12.3, y: 9.6)
        t.boxSize = box
        return t
    }

    private static func all(_ text: TextContent, _ style: TextRunStyle) -> TextContent {
        text.applyingCharacterStyle(style, to: NSRange(location: 0, length: text.string.utf16.count))
    }

    private static func range(_ part: String, in text: TextContent) -> NSRange { (text.string as NSString).range(of: part) }

    /// The largest difference between two renderings, and how many pixels of the first are covered.
    private static func difference(_ a: TextContent, _ b: TextContent, _ mode: Mode = .rgb8) throws -> (largest: Float, covered: Int) {
        let document = mode.document
        func raster(_ text: TextContent) -> RasterContent {
            TextRenderer.render(text.mappingColors(document.constrainColor), colorSpace: document.colorSpace, format: document.pixelFormat)
        }
        let x = raster(a), y = raster(b)
        #expect(x.surface.format == document.pixelFormat)
        let area = try #require(x.contentBounds()).union(try #require(y.contentBounds()))
        let p = x.read(documentRect: area).data, q = y.read(documentRect: area).data
        var largest: Float = 0, covered = 0
        for i in p.indices {
            largest = max(largest, abs(Float(p[i]) - Float(q[i])))
            if i % 4 == 3, p[i] > 0.5 { covered += 1 }
        }
        return (largest, covered)
    }

    // MARK: Caps

    private static let typed = "Straße, ﬁn ŉ e\u{301}l 👍 a שלום z"
    private static let capitals = "STRASSE, FIN ʼN E\u{301}L 👍 A שלום Z"

    /// Every way of setting the letters, with capitals longer than what was typed, marks, an emoji and right-to-left words.
    @Test(arguments: Mode.allCases) func allCapsDrawsTheCapitals(_ mode: Mode) throws {
        for (box, alignment) in [(nil, .left), (nil, .right), (CGSize(width: 190, height: 400), .justified),
                                 (CGSize(width: 190, height: 400), .center)] as [(CGSize?, ChromaCore.TextAlignment)] {
            let caps = Self.all(Self.text(Self.typed, box: box, alignment), .init(isUnderlined: true, caps: .all))
            let direct = Self.all(Self.text(Self.capitals, box: box, alignment), .init(isUnderlined: true, baselineShift: 1e-9))
            let d = try Self.difference(caps, direct, mode)
            #expect(d.largest < 0.002 && d.covered > 1000, "\(alignment) \(d)")
            #expect(caps.string == Self.typed)
            #expect(TextLayout(caps).lines.count == TextLayout(direct).lines.count)
        }
    }

    /// A font without small capitals: its capitals at seven tenths, spaced and underlined as letters of the whole size.
    @Test(arguments: Mode.allCases) func smallCapsAreSmallerCapitals(_ mode: Mode) throws {
        var caps = Self.text("Ab ße\u{301} 12")
        caps.tracking = 70
        caps = Self.all(caps, .init(caps: .small))
        var direct = Self.text("AB SSE\u{301} 12")
        direct.tracking = 70
        for part in ["B", "SSE\u{301}"] {
            direct = direct.applyingCharacterStyle(.init(fontSize: 28, tracking: 100), to: Self.range(part, in: direct))
        }
        let d = try Self.difference(caps, direct, mode)
        #expect(d.largest < 0.002 && d.covered > 800, "\(d)")
    }

    /// The line stays as tall as the type's size, as it does in a font that has small capitals.
    @Test func smallCapsKeepTheLineHeightAndOneUnderline() throws {
        for name in ["HelveticaNeue", "HoeflerText-Regular"] {
            let plain = Self.all(Self.text("abc", name), .init(isUnderlined: true, baselineShift: 4))
            let caps = Self.all(Self.text("abc", name), .init(isUnderlined: true, baselineShift: 4, caps: .small))
            let a = try #require(TextLayout(plain).lines.first), b = try #require(TextLayout(caps).lines.first)
            #expect(abs(a.height - b.height) < 0.001 && abs(a.ascent - b.ascent) < 0.001, "\(name) \(a.height) \(b.height)")
        }
        // One bar under letters of both sizes, without a seam where they meet.
        var word = Self.text("AbCd", size: 64)
        word.isUnderlined = true
        let raster = TextRenderer.render(Self.all(word, .init(caps: .small)), colorSpace: ColorProfile.sRGB.cgColorSpace, format: .rgba32f)
        let ink = try #require(raster.contentBounds())
        let row = try #require((ink.minY..<ink.maxY).first { y in
            (ink.minX + 3..<ink.maxX - 3).allSatisfy { raster.pixel(atDocument: IntPoint(x: $0, y: y)).w > 0.999 }
        })
        #expect(row > ink.minY)
    }

    /// Letters the font has no small capital for are drawn with smaller capitals, the others with the font's own.
    @Test func smallCapsAreTheFontsOwnWhereItHasThem() throws {
        let name = "HoeflerText-Regular"
        let caps = Self.all(Self.text("Hamburg", name), .init(caps: .small))
        let features = [[kCTFontFeatureTypeIdentifierKey: kLowerCaseType, kCTFontFeatureSelectorIdentifierKey: kLowerCaseSmallCapsSelector],
                        [kCTFontFeatureTypeIdentifierKey: kLetterCaseType, kCTFontFeatureSelectorIdentifierKey: 3]]
        let face = CTFontCreateCopyWithAttributes(CTFontCreateWithName(name as CFString, 40, nil), 0, nil,
                                                  CTFontDescriptorCreateWithAttributes([kCTFontFeatureSettingsAttribute: features] as CFDictionary))
        #expect(try Self.difference(caps, drawing: "Hamburg", face) < 0.01)
        let smaller = Self.text("HAMBURG", name).applyingCharacterStyle(.init(fontSize: 28), to: NSRange(location: 1, length: 6))
        #expect(try Self.difference(caps, smaller).largest > 0.3, "not the capitals made smaller")

        let mixed = Self.all(Self.text("hя", name), .init(caps: .small))
        let direct = Self.all(Self.text("hЯ", name), .init(caps: .small)).applyingCharacterStyle(.init(fontSize: 28, caps: .normal), to: NSRange(location: 1, length: 1))
        #expect(try Self.difference(mixed, direct).largest < 0.002)
    }

    /// `text` against its letters drawn with Core Text at the same baseline.
    private static func difference(_ text: TextContent, drawing string: String, _ face: CTFont,
                                   scale: CGSize = CGSize(width: 1, height: 1)) throws -> Float {
        let raster = TextRenderer.render(text, colorSpace: ColorProfile.sRGB.cgColorSpace, format: .rgba8)
        let area = try #require(raster.contentBounds()).insetBy(dx: -4, dy: -4)
        let line = try #require(TextLayout(text).lines.first)
        let context = try #require(CGContext(data: nil, width: area.width, height: area.height, bitsPerComponent: 8, bytesPerRow: area.width * 4,
                                             space: ColorProfile.sRGB.cgColorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setShouldSmoothFonts(false)
        context.setAllowsFontSubpixelPositioning(true)
        context.setShouldSubpixelPositionFonts(true)
        context.setAllowsFontSubpixelQuantization(false)
        context.setShouldSubpixelQuantizeFonts(false)
        context.translateBy(x: text.origin.x + line.x - CGFloat(area.minX), y: CGFloat(area.maxY) - text.origin.y - line.baseline)
        context.scaleBy(x: scale.width, y: scale.height)
        let letters = NSAttributedString(string: string, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): face])
        CTLineDraw(CTLineCreateWithAttributedString(letters), context)
        let drawn = try #require(context.data).bindMemory(to: UInt8.self, capacity: area.width * area.height * 4)
        let pixels = raster.read(documentRect: area).data
        var largest: Float = 0
        for y in 0..<area.height {
            for x in 0..<area.width {
                let i = y * area.width + x
                largest = max(largest, abs(Float(pixels[i * 4 + 3]) - Float(drawn[y * context.bytesPerRow + x * 4 + 3]) / 255))
            }
        }
        return largest
    }

    // MARK: Caps and the typed positions

    /// Positions between the drawn letters of one typed letter don't exist: a click there goes to its nearer side.
    @Test func caretsAndClicksFollowCapitalsLongerThanWhatWasTyped() throws {
        let caps = Self.all(Self.text("aßﬁŉb\nﬂz"), .init(caps: .all)), direct = Self.text("ASSFIʼNB\nFLZ")
        let layout = TextLayout(caps), reference = TextLayout(direct)
        #expect(layout.lines.map(\.range) == [NSRange(location: 0, length: 6), NSRange(location: 6, length: 2)])
        #expect(layout.lines.map(\.contentEnd) == [5, 8] && layout.length == 8)
        for (n, positions) in [[(0, 0), (1, 1), (2, 3), (3, 5), (4, 7), (5, 8)], [(6, 9), (7, 11), (8, 12)]].enumerated() {
            for (index, drawn) in positions {
                let x = reference.caretX(drawn, inLine: n)
                #expect(abs(layout.caretX(index, inLine: n) - x) < 0.001, "\(index)")
                #expect(layout.index(inLine: n, atX: x) == index)
            }
            for (a, b) in zip(positions, positions.dropFirst()) {
                let rects = layout.selectionRects(for: NSRange(location: a.0, length: 1))
                let left = reference.caretX(a.1, inLine: n), right = reference.caretX(b.1, inLine: n)
                #expect(rects.count == 1 && abs(rects[0].minX - left) < 0.001 && abs(rects[0].maxX - right) < 0.001)
                #expect(layout.index(inLine: n, atX: left + (right - left) * 0.4) == a.0)
                #expect(layout.index(inLine: n, atX: left + (right - left) * 0.6) == b.0)
            }
        }
    }

    /// A caret put where each position is comes back to it, however the letters are drawn.
    @Test(arguments: [TextRunStyle(caps: .all), .init(caps: .small), .init(caps: .all, horizontalScale: 2.4), .init(horizontalScale: 0.3, verticalScale: 3)])
    func everyCaretPositionCanBeClicked(_ style: TextRunStyle) {
        for string in ["Straße e\u{301}😀ﬁx 漢字", "ab👩‍👩‍👧ŉß", "שלום"] {
            for text in [Self.all(Self.text(string), style), Self.text(string).applyingCharacterStyle(style, to: NSRange(location: 1, length: 3))] {
                let layout = TextLayout(text), ns = string as NSString
                var i = 0
                while i <= ns.length {
                    let caret = layout.caret(at: i)
                    #expect(layout.index(atLocal: CGPoint(x: caret.top.x, y: (caret.top.y + caret.bottom.y) / 2)) == i, "\(string) \(i)")
                    i = i < ns.length ? NSMaxRange(ns.rangeOfComposedCharacterSequence(at: i)) : i + 1
                }
                // The whole selection covers the line.
                let width = layout.selectionRects(for: NSRange(location: 0, length: ns.length)).reduce(0) { $0 + $1.width }
                #expect(abs(width - layout.lines[0].width) < 0.01)
            }
        }
    }

    /// A box too narrow for the capitals of one letter never puts them on two lines.
    @Test func aLineNeverBreaksInsideOneTypedLetter() {
        for width in [1.0, 20, 30, 45, 60] {
            let layout = TextLayout(Self.all(Self.text("ßßaﬃß", box: CGSize(width: width, height: 900)), .init(caps: .all)))
            var end = 0
            for line in layout.lines {
                #expect(line.range.location == end && (line.range.length > 0 || end == 5), "\(width)")
                end = NSMaxRange(line.range)
            }
            #expect(end == 5)
            if width == 1 { #expect(layout.lines.count == 5) }
        }
    }

    @Test func turningCapsOffGivesBackWhatWasTyped() {
        let text = Self.text(Self.typed)
        let caps = Self.all(text, .init(caps: .all))
        #expect(caps != text && caps.string == text.string)
        #expect(Self.all(caps, .init(caps: .normal)) == text)
    }

    // MARK: Letter scale

    /// Scaling every letter is stretching the type, so it must match a stretched layer of the same letters.
    @Test(arguments: Mode.allCases) func scaledLettersMatchStretchedOnes(_ mode: Mode) throws {
        let string = "Wide AVA e\u{301}q\n漢字 שלום مرحبا jump"
        for (h, v) in [(2.0, 1.0), (1, 2.5), (0.4, 0.7), (1.8, 3)] {
            for (box, alignment) in [(nil, .center), (CGSize(width: 180, height: 600), .right)] as [(CGSize?, ChromaCore.TextAlignment)] {
                var plain = Self.text(string, size: 30, box: box, alignment)
                plain.tracking = 25
                plain.isUnderlined = true
                plain.isStrikethrough = true
                plain = plain.applyingCharacterStyle(.init(fontName: "Georgia", fontSize: 38), to: Self.range("AVA", in: plain))
                    // Tracking joins Arabic letters with filler, which Core Text places a quarter pixel apart in the two.
                    .applyingCharacterStyle(.init(tracking: 0), to: Self.range("مرحبا", in: plain))
                var scaled = Self.all(plain, .init(horizontalScale: h, verticalScale: v))
                scaled.boxSize = box.map { CGSize(width: $0.width * h, height: $0.height * v) }
                var stretched = plain
                stretched.transform = CGAffineTransform(scaleX: h, y: v)
                let d = try Self.difference(scaled, stretched, mode)
                let matches = d.largest < 0.05 && d.covered > 400
                let parts = matches ? "" : try Self.parts(scaled, stretched)
                #expect(matches, "\(h)×\(v) \(alignment) \(d) \(parts)")
                let a = TextLayout(scaled), b = TextLayout(plain)
                #expect(a.lines.map(\.range) == b.lines.map(\.range))
                let agree = zip(a.lines, b.lines).allSatisfy { abs($0.baseline - $1.baseline * v) < 0.01 && abs($0.width - $1.width * h) < 0.01 }
                #expect(agree)
            }
        }
    }

    /// What differs between scaled and stretched letters: the largest difference with only one kind of line or letter
    /// drawn, and the metrics Core Text gives each font. Versions of macOS can disagree here.
    private static func parts(_ scaled: TextContent, _ stretched: TextContent) throws -> String {
        func only(_ change: (inout TextContent) -> Void) throws -> Float {
            var a = scaled, b = stretched
            change(&a)
            change(&b)
            return try difference(a, b).largest
        }
        func letters(_ part: String, _ text: inout TextContent) {
            text = text.applyingCharacterStyle(.init(isUnderlined: false, isStrikethrough: false), to: NSRange(location: 0, length: text.string.utf16.count))
            for other in ["Wide", "AVA", "e\u{301}q", "漢字", "שלום", "مرحبا", "jump"] where other != part {
                text = text.applyingCharacterStyle(.init(color: .clear), to: range(other, in: text))
            }
        }
        var report = ["no lines \(try only { $0 = all($0, .init(isUnderlined: false, isStrikethrough: false)) })",
                      "underline \(try only { $0 = all($0, .init(isStrikethrough: false)) })",
                      "strikethrough \(try only { $0 = all($0, .init(isUnderlined: false)) })"]
        for part in ["Wide", "AVA", "e\u{301}q", "漢字", "שלום", "مرحبا", "jump"] {
            report.append("\(part) \(try only { letters(part, &$0) })")
        }
        for text in [scaled, stretched] {
            for line in TextLayout(text).lines {
                for run in line.ctLine.map({ CTLineGetGlyphRuns($0) as? [CTRun] ?? [] }) ?? [] {
                    guard let value = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName] else { continue }
                    let font = value as! CTFont
                    report.append("\(CTFontCopyPostScriptName(font)) \(CTFontGetMatrix(font).d): \(CTFontGetUnderlinePosition(font)) "
                        + "\(CTFontGetUnderlineThickness(font)) \(CTFontGetXHeight(font))")
                }
            }
        }
        return report.joined(separator: "; ")
    }

    /// Core Text shares out a justified line's extra width its own way for wider letters, so only the edges can match.
    @Test func justifiedLinesOfScaledLettersFillTheBox() throws {
        let box = CGSize(width: 260, height: 600)
        let plain = Self.text("The quick brown fox jumps over the lazy dog", size: 24, box: CGSize(width: 130, height: 600), .justified)
        let scaled = Self.all(plain, .init(horizontalScale: 2)), caps = Self.all(Self.text("Straße über die Straße ins Weiße", size: 24, box: box, .justified), .init(caps: .all))
        var wide = scaled
        wide.boxSize = box
        #expect(TextLayout(wide).lines.map(\.range) == TextLayout(plain).lines.map(\.range))
        for text in [wide, caps] {
            let layout = TextLayout(text)
            #expect(layout.lines.count > 1)
            for (n, line) in layout.lines.enumerated() where !line.endsParagraph {
                #expect(line.x == 0 && abs(line.width - 260) < 0.01)
                let x = (line.range.location..<line.contentEnd).map { layout.caretX($0, inLine: n) }
                let rises = zip(x, x.dropFirst()).allSatisfy { $0 < $1 }
                #expect(rises)
            }
            let ink = try #require(TextRenderer.render(text, colorSpace: ColorProfile.sRGB.cgColorSpace, format: .rgba8).contentBounds())
            #expect(abs(Double(ink.maxX) - 272.3) < 4 && abs(Double(ink.minX) - 12.3) < 4, "\(ink)")
        }
    }

    @Test func scaleChangesOnlyItsLetters() throws {
        let text = Self.text("HxH").applyingCharacterStyle(.init(horizontalScale: 3, verticalScale: 0.5), to: NSRange(location: 1, length: 1))
        let layout = TextLayout(text), plain = TextLayout(Self.text("HxH"))
        func width(_ layout: TextLayout, _ i: Int) -> CGFloat { layout.caretX(i + 1, inLine: 0) - layout.caretX(i, inLine: 0) }
        #expect(abs(width(layout, 0) - width(plain, 0)) < 0.01 && abs(width(layout, 2) - width(plain, 2)) < 0.01)
        #expect(abs(width(layout, 1) - width(plain, 1) * 3) < 0.01)
        #expect(abs(layout.lines[0].ascent - plain.lines[0].ascent) < 0.01, "the line fits its tallest letters")
        let face = CTFontCreateWithName("HelveticaNeue" as CFString, 40, nil)
        let wide = Self.all(Self.text("Rag"), .init(horizontalScale: 2, verticalScale: 1.5))
        #expect(try Self.difference(wide, drawing: "Rag", face, scale: CGSize(width: 2, height: 1.5)) < 0.01)
    }

    /// An emoji reaches below the baseline, and none of it may be cut off.
    @Test func scaledEmojiAreDrawnWhole() throws {
        let text = Self.all(Self.text("👍"), .init(verticalScale: 4))
        let ink = try #require(TextLayout(text).inkBounds)
        var tall = Self.text("👍")
        tall.transform = CGAffineTransform(scaleX: 1, y: 4)
        #expect(try Self.difference(text, tall).largest < 0.05)
        #expect(ink.maxY >= TextLayout(text).lines[0].baseline + 19)
    }

    /// An empty last line is as tall as the letter it would hold.
    @Test func theLineAfterAReturnHasTheScaleOfItsStyle() {
        let layout = TextLayout(Self.all(Self.text("H\n"), .init(verticalScale: 3)))
        #expect(layout.lines.count == 2 && abs(layout.lines[0].height - layout.lines[1].height) < 0.01)
    }

    // MARK: Paragraph spacing

    @Test func spaceGoesBetweenParagraphsOnly() {
        var text = Self.text("one two three four\nfive\n\nsix", box: CGSize(width: 190, height: 900))
        let plain = TextLayout(text)
        text.spaceBefore = 10
        text.spaceAfter = 4.5
        let layout = TextLayout(text)
        #expect(layout.lines.map(\.range) == plain.lines.map(\.range) && layout.lines.count > 4)
        var gap: CGFloat = 0
        for (i, line) in layout.lines.enumerated() {
            if i > 0, plain.lines[i - 1].endsParagraph { gap += 14.5 }
            #expect(abs(line.baseline - plain.lines[i].baseline - gap) < 0.001, "\(i)")
            #expect(abs(line.height - plain.lines[i].height) < 0.001)
        }
        #expect(gap == 43.5)
        text.boxSize = nil
        var tight = text
        tight.spaceBefore = 0
        tight.spaceAfter = 0
        #expect(abs(TextLayout(text).size.height - TextLayout(tight).size.height - 43.5) < 0.001, "none above the first or below the last")
        #expect(TextLayout.firstBaselineOffset(for: text) == TextLayout.firstBaselineOffset(for: tight))
    }

    /// A line separator starts a line of the same paragraph.
    @Test func aLineSeparatorIsNoParagraph() {
        var text = Self.text("a\u{2028}b\nc")
        text.spaceAfter = 20
        let lines = TextLayout(text).lines
        #expect(abs(lines[1].top - lines[0].top - lines[0].height) < 0.001)
        #expect(abs(lines[2].top - lines[1].top - lines[1].height - 20) < 0.001)
    }

    @Test func spaceMovesLettersAndPushesLinesOutOfTheBox() throws {
        var text = Self.text("H\nH", box: CGSize(width: 100, height: 105))
        #expect(TextLayout(text).lines.map(\.isVisible) == [true, true])
        text.spaceBefore = 30
        #expect(TextLayout(text).lines.map(\.isVisible) == [true, false])
        text.boxSize = nil
        var second = Self.text("H")
        second.origin.y = text.origin.y + TextLayout(text).lines[1].top
        var both = Self.text("H\n")
        both.origin = text.origin
        func alpha(_ t: TextContent, _ y: Int, _ x: Int) -> Float {
            TextRenderer.render(t, colorSpace: ColorProfile.sRGB.cgColorSpace, format: .rgba8).pixel(atDocument: IntPoint(x: x, y: y)).w
        }
        let ink = try #require(TextRenderer.render(text, colorSpace: ColorProfile.sRGB.cgColorSpace, format: .rgba8).contentBounds())
        for y in stride(from: ink.minY, to: ink.maxY, by: 5) {
            #expect(abs(alpha(text, y, ink.minX + 2) - max(alpha(second, y, ink.minX + 2), alpha(both, y, ink.minX + 2))) < 0.01)
        }
    }

    /// Between paragraphs a click goes to the nearer line, and the highlight leaves the space alone.
    @Test func aClickBetweenParagraphsGoesToTheNearerLine() {
        var text = Self.text("ab\ncd")
        text.spaceAfter = 40
        let layout = TextLayout(text)
        let end = layout.lines[0].top + layout.lines[0].height
        #expect(layout.index(atLocal: CGPoint(x: 0, y: end + 15)) == 0)
        #expect(layout.index(atLocal: CGPoint(x: 0, y: end + 25)) == 3)
        let rects = layout.selectionRects(for: NSRange(location: 0, length: 5))
        #expect(rects.map(\.minY) == layout.lines.map(\.top) && rects[0].maxY == end)
    }

    // MARK: The model

    @Test func settingsCombineWithTheOthersAndMix() {
        let range = NSRange(location: 1, length: 2)
        let text = Self.text("abcd").applyingCharacterStyle(.init(fontSize: 60, caps: .small, horizontalScale: 1.5), to: range)
            .applyingCharacterStyle(.init(verticalScale: 0.5), to: NSRange(location: 2, length: 2))
        #expect(text.runs.map(\.style) == [.init(fontSize: 60, caps: .small, horizontalScale: 1.5),
                                           .init(fontSize: 60, caps: .small, horizontalScale: 1.5, verticalScale: 0.5), .init(verticalScale: 0.5)])
        let whole = text.characterStyle(in: NSRange(location: 0, length: 4))
        #expect(whole.caps == nil && whole.horizontalScale == nil && whole.verticalScale == nil && whole.tracking == 0)
        #expect(text.characterStyle(in: NSRange(location: 0, length: 1)) == text.baseCharacterStyle)
        #expect(text.typingStyle(at: 2).caps == .small)
        let even = text.settingCharacterStyle(.init(caps: .all, horizontalScale: 1, verticalScale: 1))
        #expect(even.runs.map(\.style) == [.init(caps: .all), .init(fontSize: 60, caps: .all), .init(caps: .all)])
        #expect(even.settingCharacterStyle(.init(fontSize: 40, caps: .normal)).runs.isEmpty)
    }

    @Test func resizingTheImageScalesTheSpacingAndNotTheScale() {
        var text = Self.all(Self.text("ab"), .init(baselineShift: 2, horizontalScale: 1.5))
        text.spaceBefore = 3
        text.spaceAfter = 5
        let doubled = text.scalingCharacterSizes(by: 2)
        #expect(doubled.spaceBefore == 6 && doubled.spaceAfter == 10 && doubled.fontSize == 80)
        #expect(doubled.runs.map(\.style) == [.init(baselineShift: 4, horizontalScale: 1.5)])
    }

    @Test func textWithoutTheSettingsStoresNoneOfThem() throws {
        var text = Self.text("uniform")
        let before = try JSONEncoder().encode(text)
        text.spaceBefore = 4
        text.spaceAfter = 3
        #expect(try JSONDecoder().decode(TextContent.self, from: JSONEncoder().encode(text)) == text)
        text.spaceBefore = 0
        text.spaceAfter = -2
        let record = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(text)) as? [String: Any])
        #expect(Set(record.keys) == ["string", "fontName", "fontSize", "color", "alignment", "lineSpacing", "tracking", "isUnderlined",
                                     "isStrikethrough", "antialiased", "origin", "transform"])
        #expect(try JSONDecoder().decode(TextContent.self, from: before) == text)
    }
}
