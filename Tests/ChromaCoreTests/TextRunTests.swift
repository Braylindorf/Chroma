import ChromaCore
import CoreGraphics
import Foundation
import Testing

struct TextRunTests {
    @Test func insertionAndReplacementKeepUTF16StylesAligned() {
        let base = TextContent(string: "A😀BC")
        let text = base.applyingCharacterStyle(.init(fontSize: 72), to: NSRange(location: 2, length: 2))
        #expect(text.runs == [TextRun(range: NSRange(location: 1, length: 3), style: .init(fontSize: 72))])
        #expect(text.typingStyle(at: 1).fontSize == base.fontSize)
        #expect(text.typingStyle(at: 3).fontSize == 72)
        let replaced = text.replacingCharacters(in: NSRange(location: 3, length: 1), with: "🚀!")
        #expect(replaced.string == "A😀🚀!C")
        #expect(replaced.runs == [TextRun(range: NSRange(location: 1, length: 5), style: .init(fontSize: 72))])
        #expect(replaced.characterStyle(in: NSRange(location: 0, length: 6)).fontSize == nil)
        #expect(replaced.characterStyle(in: NSRange(location: 0, length: 6)).color == .black)
        #expect(replaced.settingCharacterStyle(.init(fontSize: base.fontSize)).runs.isEmpty)
    }

    @Test func aRangeEndingInsideAPairStylesTheWholeEmoji() {
        let text = TextContent(string: "A😀BC").applyingCharacterStyle(.init(fontSize: 72), to: NSRange(location: 0, length: 2))
        #expect(text.runs == [TextRun(range: NSRange(location: 0, length: 3), style: .init(fontSize: 72))])
    }

    @Test func overlappingEditsPreserveOtherAttributesAndMergeNeighbors() {
        let base = TextContent(string: "abcd")
        let underlined = base.applyingCharacterStyle(.init(isUnderlined: true), to: NSRange(location: 0, length: 4))
        let colored = underlined.applyingCharacterStyle(.init(color: .white), to: NSRange(location: 1, length: 2))
        #expect(colored.runs.count == 3)
        #expect(colored.characterStyle(in: NSRange(location: 0, length: 4)).isUnderlined == true)
        let reset = colored.applyingCharacterStyle(.init(color: .black), to: NSRange(location: 1, length: 2))
        #expect(reset == underlined)
        #expect(colored.replacingCharacters(in: NSRange(location: 0, length: 1), with: "xy").typingStyle(at: 1).isUnderlined == true)
    }

    @Test func mixedLayoutUsesRunMetricsAndKeepsTheTrailingLine() {
        var base = TextContent(string: "large\nsmall\n", fontSize: 20)
        base.lineSpacing = 1.5
        let plain = TextLayout(base)
        let text = base.applyingCharacterStyle(.init(fontSize: 60, baselineShift: 12),
                                                to: NSRange(location: 0, length: 5))
        let layout = TextLayout(text)
        #expect(layout.lines.count == 3)
        #expect(layout.lines[0].height > plain.lines[0].height * 2)
        #expect(layout.lines[1].height == plain.lines[1].height)
        #expect(layout.lines[2].range == NSRange(location: 12, length: 0))
        #expect(layout.caret(at: 0).top.y < layout.caret(at: 0).bottom.y)
    }
}

extension TextRunTests {
    @Test(arguments: PixelFormat.allCases) func mixedColorsReachEachRasterFormat(format: PixelFormat) throws {
        let base = TextContent(string: "HH", fontSize: 48, color: RGBA(r: 0.91317, g: 0, b: 0))
        let blue = RGBA(r: 0, g: 0, b: 0.81237)
        var text = base.applyingCharacterStyle(.init(color: blue, isUnderlined: true, baselineShift: 5),
                                               to: NSRange(location: 1, length: 1))
        text.antialiased = false
        let raster = TextRenderer.render(text, colorSpace: ColorProfile.displayP3.cgColorSpace, format: format)
        #expect(raster.surface.format == format)
        let ink = try #require(raster.contentBounds())
        let boundary = TextLayout(text).caretX(1, inLine: 0)
        var redFound = false, blueFound = false
        for y in ink.minY..<ink.maxY {
            for x in ink.minX..<ink.maxX {
                let point = IntPoint(x: x, y: y)
                let rgba = raster.pixel(atDocument: point)
                if rgba.w < 0.999 { continue }
                if CGFloat(x) < boundary, abs(rgba.x - base.color.r) < 0.005, rgba.z == 0 { redFound = true }
                if CGFloat(x) >= boundary, abs(rgba.z - blue.b) < 0.005, rgba.x == 0 {
                    blueFound = true
                    if format == .rgba16u {
                        let exact = try #require(raster.exact16Pixel(at: point))
                        #expect(abs(Int(exact.z) - Int((blue.b * 65535).rounded())) <= 1)
                    }
                    if format == .rgba32f { #expect(abs(rgba.z - blue.b) < 0.000001) }
                }
            }
        }
        #expect(redFound && blueFound)
        let transparent = text.settingCharacterStyle(.init(color: .clear))
            .applyingCharacterStyle(.init(color: blue), to: NSRange(location: 1, length: 1))
        let visible = try #require(TextRenderer.render(transparent, colorSpace: ColorProfile.sRGB.cgColorSpace,
                                                       format: format).contentBounds())
        #expect(Double(visible.minX) >= boundary - 1)
    }

    /// An emoji fades with the text color, whether or not any letters have a style of their own.
    @Test(arguments: PixelFormat.allCases) func emojiFollowTheColorsOpacity(format: PixelFormat) throws {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        func strongest(_ text: TextContent) throws -> Float {
            let raster = TextRenderer.render(text, colorSpace: space, format: format)
            let pixels = raster.read(documentRect: try #require(raster.contentBounds()))
            return stride(from: 3, to: pixels.data.count, by: 4).reduce(0) { max($0, Float(pixels.data[$1])) }
        }
        for alpha in [Float(0.25), 0.5, 1] {
            let uniform = TextContent(string: "👍", fontSize: 48, color: RGBA(r: 1, g: 0, b: 0, a: alpha))
            #expect(abs(try strongest(uniform) - alpha) < 0.01, "\(alpha)")
            var pair = uniform
            pair.string = "👍 I"
            let mixed = pair.applyingCharacterStyle(.init(fontSize: 60), to: NSRange(location: 3, length: 1))
            #expect(abs(try strongest(mixed) - alpha) < 0.01, "\(alpha)")
        }
    }

    @Test func baselineShiftRaisesOnlyItsRun() throws {
        let base = TextContent(string: "HH", fontSize: 48)
        let shifted = base.applyingCharacterStyle(.init(baselineShift: 10), to: NSRange(location: 1, length: 1))
        // Ink extents measured from the line's baseline, which moves down to make room for the shift.
        func ink(_ text: TextContent, after boundary: Bool) throws -> (top: Double, bottom: Double) {
            let layout = TextLayout(text), middle = layout.caretX(1, inLine: 0)
            let raster = TextRenderer.render(text, colorSpace: ColorProfile.sRGB.cgColorSpace, format: .rgba8)
            let bounds = try #require(raster.contentBounds())
            let rows = (bounds.minY..<bounds.maxY).filter { y in
                (bounds.minX..<bounds.maxX).contains { x in
                    (CGFloat(x) + 0.5 > middle) == boundary && raster.pixel(atDocument: IntPoint(x: x, y: y)).w > 0.5
                }
            }
            let baseline = layout.lines[0].baseline
            return (Double(try #require(rows.first)) - baseline, Double(try #require(rows.last)) - baseline)
        }
        for after in [false, true] {
            let before = try ink(base, after: after), now = try ink(shifted, after: after)
            let rise = after ? 10.0 : 0
            #expect(abs(before.top - now.top - rise) <= 1)
            #expect(abs(before.bottom - now.bottom - rise) <= 1)
        }
    }

    @Test func wrappedUnicodeAndBidirectionalSelectionFollowGlyphs() throws {
        var base = TextContent(string: "abc אבג xyz\n😀e\u{0301}\n\n")
        base.boxSize = CGSize(width: 290, height: 450)
        let text = base.applyingCharacterStyle(.init(fontSize: 52, tracking: 40),
                                               to: NSRange(location: 4, length: 3))
        let layout = TextLayout(text)
        let rtl = try #require(layout.selectionRects(for: NSRange(location: 4, length: 3)).first)
        #expect(rtl.width > 0)
        #expect(layout.selectionRects(for: NSRange(location: 1, length: 4)).count == 2)
        #expect(layout.index(inLine: 0, atX: rtl.midX) >= 4)
        #expect(layout.index(inLine: 0, atX: rtl.midX) <= 7)
        #expect(layout.lines.last?.range.location == text.string.utf16.count)
        base.boxSize = CGSize(width: 1, height: 450)
        let narrow = TextLayout(base.withRuns(text.runs))
        let ns = text.string as NSString
        #expect(narrow.lines.allSatisfy { line in
            let start = line.range.location
            return start == ns.length || !(0xDC00...0xDFFF).contains(ns.character(at: start))
        })
    }

    @Test func uniformTextOmitsRunStorage() throws {
        let text = TextContent(string: "uniform")
        let encoded = try JSONEncoder().encode(text)
        let record = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(record["runs"] == nil)
        #expect(try JSONDecoder().decode(TextContent.self, from: encoded) == text)
    }
}
