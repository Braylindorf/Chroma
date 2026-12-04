import ChromaCore
import CoreGraphics
import Foundation
import Testing

/// A text's outlines against the pixels `TextRenderer` draws for it.
@Suite struct TextOutlineTests {
    private static let space = CGColorSpace(name: CGColorSpace.sRGB)!

    private static func text(_ string: String, _ font: String = "HelveticaNeue", size: Double = 30,
                             box: CGSize? = nil, _ alignment: TextAlignment = .left) -> TextContent {
        var t = TextContent(string: string, fontName: font, fontSize: size, color: RGBA(r: 1, g: 0.2, b: 0.1), alignment: alignment)
        t.origin = CGPoint(x: 21.3, y: 17.6)
        t.boxSize = box
        return t
    }

    private static func styled(_ text: TextContent, _ range: Range<Int>, _ style: TextRunStyle) -> TextContent {
        text.applyingCharacterStyle(style, to: NSRange(location: range.lowerBound, length: range.count))
    }

    private static let paragraph = "The quick brown fox jumps over the lazy dog and runs far away from it"

    enum Case: String, CaseIterable {
        case point, pointCentered, pointRight, boxLeft, boxCentered, boxRight, boxJustified, justifiedRuns, overflow
        case tracked, tight, baselineShift, mixedFonts, boldItalic, fallbackFonts, underline, strikethrough, mixedBars
        case allCaps, smallCaps, ownSmallCaps, wideLetters, tallLetters, spacedParagraphs
        case rightToLeft, bidirectional, combining, ligatures, curls, rotated, skewed, stretched, flipped, flippedRuns, tiny

        var content: TextContent {
            var t: TextContent
            switch self {
            case .point: return text("Hamburgefonts 8&@\nsecond %§ line")
            case .pointCentered: return text("Wide first line\ntwo", box: nil, .center)
            case .pointRight: return text("Wide first line\ntwo", box: nil, .right)
            case .boxLeft: return text(paragraph, size: 18, box: CGSize(width: 170, height: 200))
            case .boxCentered: return text(paragraph, size: 18, box: CGSize(width: 170, height: 200), .center)
            case .boxRight: return text(paragraph, size: 18, box: CGSize(width: 170, height: 200), .right)
            case .boxJustified: return text(paragraph, size: 18, box: CGSize(width: 170, height: 200), .justified)
            case .justifiedRuns:
                t = text(paragraph, size: 18, box: CGSize(width: 170, height: 200), .justified)
                return styled(t, 4..<19, .init(fontName: "Georgia-Bold", fontSize: 22, isUnderlined: true))
            case .overflow: return text(paragraph, size: 24, box: CGSize(width: 150, height: 70))
            case .tracked: t = text("Tracked out"); t.tracking = 140; return t
            case .tight: t = text("Overlapping WAVES", "Georgia-Bold"); t.tracking = -190; return t
            case .baselineShift: return styled(text("x2 + y2 = z2"), 1..<2, .init(fontSize: 17, baselineShift: 12.4))
            case .mixedFonts:
                t = styled(text("Small Large Serif"), 6..<11, .init(fontSize: 52.5, tracking: 60))
                return styled(t, 12..<17, .init(fontName: "TimesNewRomanPS-ItalicMT", fontSize: 38))
            case .boldItalic: return text("Bold italic grays", "HelveticaNeue-BoldItalic")
            case .fallbackFonts: return text("漢字 한글 ไทย ☎★", "HelveticaNeue-BoldItalic")
            case .underline: t = text("jumpy gaps  "); t.isUnderlined = true; return t
            case .strikethrough: t = text("struck\nout twice", "Georgia"); t.isStrikethrough = true; return t
            case .mixedBars:
                t = text("漢gy字 jogs", "HelveticaNeue", size: 40); t.isUnderlined = true; t.isStrikethrough = true; t.tracking = -60
                return styled(t, 2..<6, .init(fontName: "TimesNewRomanPSMT", baselineShift: -6))
            case .allCaps: t = text("straße ﬁn"); t.isUnderlined = true; return styled(t, 0..<9, .init(caps: .all))
            case .smallCaps: t = text("Small Caps", "Georgia"); t.isUnderlined = true; return styled(t, 0..<10, .init(caps: .small))
            case .ownSmallCaps: return styled(text("Small Caps", "HoeflerText-Regular"), 0..<10, .init(caps: .small))
            case .wideLetters: t = text("wide 漢字"); t.isStrikethrough = true; return styled(t, 0..<7, .init(horizontalScale: 2.3))
            case .tallLetters: t = text("tall and low"); t.isUnderlined = true
                return styled(styled(t, 0..<4, .init(verticalScale: 2)), 9..<12, .init(horizontalScale: 1.4, verticalScale: 0.4))
            case .spacedParagraphs:
                t = text("The quick brown fox\njumps over the dog", size: 18, box: CGSize(width: 120, height: 200), .justified)
                t.spaceBefore = 7; t.spaceAfter = 12.5
                return t
            case .rightToLeft: return text("שלום עולם\nمرحبا بالعالم", box: nil, .right)
            case .bidirectional: t = text("abc שלום 12 مرحبا xyz", size: 24); t.isUnderlined = true
                return styled(t, 5..<12, .init(fontSize: 31))
            case .combining: return text("e\u{301}\u{323} a\u{30A} q\u{303}\u{330} n\u{303}", "TimesNewRomanPSMT", size: 44)
            case .ligatures: return text("office fly affix", "HoeflerText-Regular", size: 36)
            case .curls: return text("Zephyr", "Zapfino", size: 22)
            case .rotated: t = mixedBars(); t.transform = CGAffineTransform(rotationAngle: 0.43); t.origin.x = 90; return t
            case .skewed: t = mixedBars(); t.transform = CGAffineTransform(a: 1, b: 0.2, c: -0.5, d: 1, tx: 30, ty: 0); return t
            case .stretched: t = text("wide"); t.transform = CGAffineTransform(scaleX: 2.7, y: 0.8); return t
            case .flipped: t = text("Mirror R g"); t.transform = CGAffineTransform(scaleX: -1, y: 1); t.origin.x = 190; return t
            case .flippedRuns: t = mixedBars(); t.transform = CGAffineTransform(scaleX: 1, y: -1); t.origin.y = 90; return t
            case .tiny: return text("Seven point type, as small as anyone sets it", size: 7)
            }
        }

        private func mixedBars() -> TextContent { Case.mixedBars.content }
    }

    private static func shape(_ text: TextContent) throws -> ShapeContent {
        ShapeContent(kind: .cubicPath(try TextOutline(text).outline), rect: .zero, fill: text.color)
    }

    /// Alpha of both renderings over the same pixels, averaged in `scale`×`scale` blocks.
    private static func coverage(_ text: TextContent, _ shape: ShapeContent, scale: Int) throws -> (text: [Float], shape: [Float]) {
        let a = TextRenderer.render(text, colorSpace: space, format: .rgba8), b = ShapeRenderer.render(shape, colorSpace: space, format: .rgba8)
        let union = try #require(a.contentBounds()).union(try #require(b.contentBounds()))
        let x = floorDiv(union.minX, scale) * scale, y = floorDiv(union.minY, scale) * scale
        let columns = (union.maxX - x + scale - 1) / scale, rows = (union.maxY - y + scale - 1) / scale
        let area = IntRect(x: x, y: y, width: columns * scale, height: rows * scale)
        func binned(_ raster: RasterContent) -> [Float] {
            var result = [Float](repeating: 0, count: columns * rows)
            let pixels = raster.read(documentRect: area).data
            let weight = 1 / Float(scale * scale)
            pixels.withUnsafeBufferPointer { p in
                for row in 0..<area.height {
                    for column in 0..<area.width {
                        result[row / scale * columns + column / scale] += Float(p[(row * area.width + column) * 4 + 3]) * weight
                    }
                }
            }
            return result
        }
        return (binned(a), binned(b))
    }

    private static func enlarged(_ text: TextContent, by scale: Int) -> TextContent {
        let t = CGAffineTransform(scaleX: Double(scale), y: Double(scale))
        var big = text
        big.origin = text.origin.applying(t)
        big.transform = text.transform.concatenating(t)
        return big
    }

    private struct Difference {
        var largest: Float = 0
        /// The summed difference over the partly covered pixels, which are the only ones allowed to differ.
        var mean: Float = 0
        var area: Float = 0

        init(_ c: (text: [Float], shape: [Float])) {
            var edges = 0, sum: Float = 0, drawn: Float = 0, filled: Float = 0
            for (a, b) in zip(c.text, c.shape) {
                largest = max(largest, abs(a - b))
                sum += abs(a - b)
                drawn += a
                filled += b
                if (a > 0 && a < 1) || (b > 0 && b < 1) { edges += 1 }
            }
            mean = sum / Float(max(edges, 1))
            area = abs(drawn - filled) / max(drawn, 1)
        }
    }

    /// Core Graphics antialiases type and filled paths with two rasterizers that disagree by up to a third of a pixel
    /// where several edges share it, on identical geometry. So each case is also drawn four times larger and averaged
    /// back, where that disagreement falls to a few hundredths and a contour a quarter of a pixel off stands out.
    @Test(arguments: Case.allCases) func outlinesCoverWhatTheTypeDraws(_ sample: Case) throws {
        let text = sample.content
        let shape = try Self.shape(text)
        let native = Difference(try Self.coverage(text, shape, scale: 1))
        #expect(native.largest <= 0.4 && native.mean <= 0.06 && native.area <= 0.02, "\(native)")

        let big = Self.enlarged(text, by: 4)
        let fine = Difference(try Self.coverage(big, Self.shape(big), scale: 4))
        #expect(fine.largest <= 0.08 && fine.mean <= 0.012, "\(fine)")
    }

    /// The tolerances above notice a quarter pixel either way.
    @Test func theComparisonNoticesAQuarterPixel() throws {
        let big = Self.enlarged(Case.point.content, by: 4)
        for offset in [CGPoint(x: 1, y: 0), CGPoint(x: 0, y: -1)] {
            var shape = try Self.shape(big)
            shape.transform = CGAffineTransform(translationX: offset.x, y: offset.y)
            let moved = Difference(try Self.coverage(big, shape, scale: 4))
            #expect(moved.largest > 0.2 && moved.mean > 0.05, "\(moved)")
        }
    }

    @Test func contoursAreClosedAndHoldNoDoubledStart() throws {
        let outline = try TextOutline(Self.text("o")).outline
        #expect(outline.subpaths.count == 2, "an outer edge and a hole")
        for contour in outline.subpaths {
            #expect(contour.isClosed && contour.anchors.first?.point != contour.anchors.last?.point)
            #expect(contour.anchors.allSatisfy { $0.hasInHandle && $0.hasOutHandle })
            #expect(contour.anchors.contains { $0.kind == .smooth })
        }
        var bar = Self.text("l")
        bar.isUnderlined = true
        #expect(try TextOutline(bar).outline.subpaths.map(\.anchors.count) == [4, 4])
    }

    @Test func textBelowTheBoxIsLeftOut() throws {
        var text = Case.overflow.content
        let box = try #require(text.boxSize)
        let visible = try TextOutline(text)
        let bounds = visible.outline.cgPath.boundingBoxOfPath
        #expect(bounds.maxY <= text.origin.y + box.height)
        text.boxSize?.height = 400
        #expect(try TextOutline(text).outline.subpaths.count > visible.outline.subpaths.count)
        // An emoji down there isn't drawn, so it doesn't stand in the way.
        text.string += " 👍"
        #expect(throws: TextOutline.Failure.noOutline("👍")) { try TextOutline(text) }
        text.boxSize = box
        #expect(try TextOutline(text).outline == visible.outline)
    }

    @Test func colorsAreThoseOfTheVisibleLetters() throws {
        let red = RGBA(r: 1, g: 0, b: 0), blue = RGBA(r: 0, g: 0, b: 1)
        var text = Self.text("ab cd")
        text.color = red
        #expect(try TextOutline(text).colors == [red])
        #expect(try TextOutline(Self.styled(text, 0..<2, .init(color: blue))).colors == [blue, red])
        #expect(try TextOutline(Self.styled(text, 0..<5, .init(color: blue))).colors == [blue], "nothing keeps the layer's color")
        #expect(try TextOutline(Self.styled(text, 2..<3, .init(color: blue))).colors == [red], "only a space is blue")
        #expect(try TextOutline(Self.styled(text, 0..<2, .init(fontSize: 12))).colors == [red])
        var underlined = Self.styled(text, 2..<3, .init(color: blue))
        underlined.isUnderlined = true
        #expect(try TextOutline(underlined).colors == [red, blue], "the space's underline shows")
        let hidden = Self.styled(Self.text("abcd"), 2..<4, .init(color: .clear))
        #expect(try TextOutline(hidden).outline == TextOutline(Self.text("ab")).outline, "transparent letters aren't drawn")
        var bars = Self.text("ll")
        bars.isUnderlined = true
        #expect(try TextOutline(Self.styled(bars, 1..<2, .init(color: .clear))).outline.subpaths.count == 2, "nor are their underlines")
        let emoji = Self.styled(Self.text("l👍"), 1..<3, .init(color: .clear))
        #expect(try TextOutline(emoji).outline.subpaths.count == 1, "nor is a transparent emoji")
    }

    @Test func saysWhyThereIsNoOutline() {
        func failure(_ text: TextContent) -> TextOutline.Failure? {
            do { _ = try TextOutline(text); return nil } catch { return error }
        }
        #expect(failure(Self.text("")) == .empty)
        #expect(failure(Self.text(" \n\t ")) == .empty)
        var clear = Self.text("Hi")
        clear.color = .clear
        #expect(failure(clear) == .empty)
        var flat = Self.text("Hi")
        flat.transform = CGAffineTransform(scaleX: 1, y: 0)
        #expect(failure(flat) == .empty)
        #expect(failure(Self.text("ok 👩‍👩‍👧 no")) == .noOutline("👩‍👩‍👧"))
        #expect(failure(Self.text("7", "AppleColorEmoji")) == .noOutline("7"), "the emoji font draws its digits its own way")
        // A font of bitmaps alone. Core Text traces outlines for it that its drawn letters don't match.
        if TextLayout.isFontInstalled("GB18030Bitmap") {
            #expect(failure(Self.text(" 中", "GB18030Bitmap")) == .noOutline("中"))
            #expect(failure(Self.styled(Self.text("a b"), 1..<2, .init(fontName: "GB18030Bitmap"))) == nil, "its space is blank")
        }
        #expect(failure(Self.text("Hi", "NoSuchFont-Bold")) == .missingFont("NoSuchFont-Bold"))
        #expect(failure(Self.styled(Self.text("Hi"), 0..<1, .init(fontName: "NoSuchFont"))) == .missingFont("NoSuchFont"))
        #expect(failure(Self.styled(Self.text("Hi", "NoSuchFont"), 0..<2, .init(fontName: "Georgia"))) == nil,
                "no letter uses the missing font")
        #expect(failure(Self.text(String(repeating: "&@%\n", count: 2500))) == .tooManyAnchors)
        var far = Self.text("Hi")
        far.origin.x = 3e9
        #expect(failure(far) == .outOfRange)
        far.origin.x = .infinity
        #expect(failure(far) == .outOfRange)
    }
}
