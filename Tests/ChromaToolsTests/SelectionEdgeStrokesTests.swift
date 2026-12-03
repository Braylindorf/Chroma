import ChromaCore
import CoreGraphics
import Foundation
@testable import ChromaTools
import Testing

/// The Refine Edge brush: strokes that add to the detection band and take from it.
@Suite struct SelectionEdgeStrokesTests {
    /// A bright subject left of x = 60 on a flat dark background. Above y = 56, fine bright lines run out of it; below,
    /// its edge is hard. The selection stops two pixels short of the subject, so any detection at the hard edge shows.
    private static let size = IntSize(width: 160, height: 112)
    private static let canvas = IntRect(size: size)
    private static let hardEdge = IntRect(x: 0, y: 60, width: 160, height: 52)

    private static func coverage(_ x: Int, _ y: Int) -> Float {
        if x < 60 { return 1 }
        guard y < 56, x < 130 else { return 0 }
        return max(0, 1 - abs(Float(y % 9) - 4) / 2)
    }

    private static func picture(_ size: IntSize, _ coverage: (Int, Int) -> Float) throws -> CGImage {
        var bytes = [UInt8]()
        bytes.reserveCapacity(size.area * 4)
        for y in 0..<size.height {
            for x in 0..<size.width {
                let alpha = coverage(x, y)
                let value = UInt8((255 * (0.85 * alpha + 0.08 * (1 - alpha))).rounded())
                bytes.append(contentsOf: [value, value, value, 255])
            }
        }
        let provider = try #require(CGDataProvider(data: Data(bytes) as CFData))
        let space = try #require(CGColorSpace(name: CGColorSpace.linearSRGB))
        return try #require(CGImage(width: size.width, height: size.height, bitsPerComponent: 8, bitsPerPixel: 32,
                                    bytesPerRow: size.width * 4, space: space,
                                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                    provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    }

    private static func guide() throws -> SelectionEdgeGuide {
        let image = try picture(size, coverage)
        return { _ in (image, canvas) }
    }

    private static let start = Selection(rect: IntRect(x: 0, y: 0, width: 58, height: size.height), canvas: size)
    /// Covers the lines: x 56…134 and y 0…56 at least, and nothing below y = 60.
    private static let overTheLines = SelectionEdgeStroke(points: [CGPoint(x: 60, y: 14), CGPoint(x: 130, y: 14),
                                                                   CGPoint(x: 130, y: 42), CGPoint(x: 60, y: 42)], diameter: 34)

    private static func error(_ selection: Selection, in rect: IntRect) -> Float {
        var sum: Float = 0
        for y in rect.minY..<rect.maxY { for x in rect.minX..<rect.maxX { sum += abs(selection.coverage(x, y) - coverage(x, y)) } }
        return sum / Float(rect.area)
    }

    private static func same(_ a: GrayBuffer, _ b: GrayBuffer, in rect: IntRect) -> Bool { a.cropped(to: rect) == b.cropped(to: rect) }

    @Test func paintingOverFineLinesRecoversThemAndLeavesTheHardEdge() throws {
        let (result, band) = try SelectionOps.refine(Self.start, SelectionRefinement(), strokes: SelectionEdgeStrokes([Self.overTheLines]),
                                                     guide: Self.guide(), showEdge: true)
        let lines = IntRect(x: 62, y: 0, width: 66, height: 54)
        #expect(Self.error(Self.start, in: lines) > 0.2)
        #expect(Self.error(result, in: lines) < 0.01, "off by \(Self.error(result, in: lines))")
        #expect(Self.same(result.mask, Self.start.mask, in: Self.hardEdge))
        // Only the painted band changes, and it is what Show Edge shows.
        let shown = try #require(band)
        #expect(shown[100, 20] == 255 && shown[100, 80] == 0)
        #expect(shown.data.indices.allSatisfy { shown.data[$0] != 0 || result.mask.data[$0] == Self.start.mask.data[$0] })
    }

    @Test func paintJoinsAnyRadiusAndErasingProtectsTheHardEdge() throws {
        let radius = SelectionRefinement(radius: 8)
        let alone = try SelectionOps.refine(Self.start, radius, guide: Self.guide()).selection
        // Radius finds the subject's true edge two pixels out, and misses the far ends of the lines.
        #expect(alone.mask[58, 90] == 255 && alone.mask[110, 4] == 0)
        let erase = SelectionEdgeStroke(points: [CGPoint(x: 58, y: 84), CGPoint(x: 58, y: 112)], diameter: 40, erases: true)
        for smart in [false, true] {
            let settings = SelectionRefinement(radius: 8, smartRadius: smart)
            let both = try SelectionOps.refine(Self.start, settings, strokes: SelectionEdgeStrokes([Self.overTheLines, erase]),
                                               guide: Self.guide()).selection
            #expect(both.mask[110, 4] == 255)
            #expect(Self.same(both.mask, Self.start.mask, in: IntRect(x: 0, y: 84, width: 160, height: 28)))
        }
    }

    @Test func aLaterStrokeWins() throws {
        let erase = SelectionEdgeStroke(points: [CGPoint(x: 110, y: 0), CGPoint(x: 110, y: 56)], diameter: 20, erases: true)
        let again = SelectionEdgeStroke(points: [CGPoint(x: 110, y: 4)], diameter: 4)
        func mask(_ strokes: [SelectionEdgeStroke]) throws -> GrayBuffer {
            try SelectionOps.refine(Self.start, SelectionRefinement(), strokes: SelectionEdgeStrokes(strokes), guide: Self.guide()).selection.mask
        }
        let erased = try mask([Self.overTheLines, erase])
        #expect(Self.same(erased, Self.start.mask, in: IntRect(x: 101, y: 0, width: 18, height: 56)))
        // Erasing takes that part out and leaves what the rest of the painted area gives.
        let painted = try mask([Self.overTheLines])
        for rest in [IntRect(x: 0, y: 0, width: 100, height: 112), IntRect(x: 120, y: 0, width: 40, height: 112)] {
            #expect(Self.same(erased, painted, in: rest))
        }
        let restored = try mask([Self.overTheLines, erase, again])
        #expect(restored[110, 4] == 255 && restored[104, 4] == 0)
    }

    /// With nothing added and no Radius there is no band, so the picture isn't read and no byte moves.
    @Test func strokesWithoutABandDoNothing() throws {
        let erase = SelectionEdgeStroke(points: [CGPoint(x: 58, y: 30)], diameter: 60, erases: true)
        let outside = SelectionEdgeStroke(points: [CGPoint(x: -400, y: -400)], diameter: 60)
        let settings = SelectionRefinement(feather: 3)
        let expected = SelectionOps.refine(Self.start, settings).mask
        for stroke in [erase, outside] {
            let result = try SelectionOps.refine(Self.start, settings, strokes: SelectionEdgeStrokes([stroke]), guide: { region in
                Issue.record("Read the picture in \(region).")
                throw SelectionEdgeError.unreadableGuide
            })
            #expect(result.selection.mask == expected)
        }
        #expect(throws: SelectionEdgeError.missingGuide) {
            try SelectionOps.refine(Self.start, SelectionRefinement(), strokes: SelectionEdgeStrokes([Self.overTheLines]), guide: nil)
        }
    }

    /// Lines reaching far past the part of the picture read for one tile are solved to their ends, on a canvas large
    /// enough for the colors that far out to come from a reduced picture.
    @Test func linesFarFromTheSelectionAreRecoveredToTheirEnds() throws {
        let size = IntSize(width: 2300, height: 160)
        func coverage(_ x: Int, _ y: Int) -> Float { x < 60 ? 1 : (y < 120 && x < 2100 ? max(0, 1 - abs(Float(y % 12) - 5) / 2) : 0) }
        let image = try Self.picture(size, coverage)
        let start = Selection(rect: IntRect(x: 0, y: 0, width: 58, height: size.height), canvas: size)
        let stroke = SelectionEdgeStroke(points: [CGPoint(x: 80, y: 60), CGPoint(x: 2150, y: 60)], diameter: 130)
        let result = try SelectionOps.refine(start, SelectionRefinement(), strokes: SelectionEdgeStrokes([stroke]),
                                             guide: { _ in (image, IntRect(size: size)) }).selection
        for x in [100, 700, 1400, 2060] {
            let worst = (10..<110).map { abs(result.coverage(x, $0) - coverage(x, $0)) }.max() ?? 1
            #expect(worst < 0.05, "off by \(worst) at \(x)")
        }
    }

    /// The bound between a preview and the full-size result: a reduced pixel's center is painted exactly when the same
    /// document point is, so the two outlines differ by less than one reduced pixel, and the matte by a few percent.
    @Test(arguments: [2, 4])
    func strokesAgreeAtEveryScale(factor: Int) throws {
        let strokes = SelectionEdgeStrokes([Self.overTheLines,
                                            SelectionEdgeStroke(points: [CGPoint(x: 96, y: 3), CGPoint(x: 120, y: 50)], diameter: 11, erases: true)])
        let full = try strokes.paint(in: Self.canvas).map(\.rawValue)
        let grid = IntRect(x: 0, y: 0, width: Self.size.width / factor, height: Self.size.height / factor)
        let small = try strokes.scaled(by: 1 / Double(factor)).paint(in: grid).map(\.rawValue)
        var changes = 0
        for y in 0..<grid.height {
            for x in 0..<grid.width {
                let block = Set((0..<factor * factor).map { full[(y * factor + $0 / factor) * Self.size.width + x * factor + $0 % factor] })
                if block.count > 1 { changes += 1 }
                #expect(block.contains(small[y * grid.width + x]), "at \(x), \(y)")
            }
        }
        #expect(changes > 0)

        let mask = Selection(rect: IntRect(x: 0, y: 0, width: 58 / factor, height: grid.height), canvas: grid.size)
        let guide = try Self.guide()
        let wide = Selection(rect: IntRect(x: 0, y: 0, width: 58 / factor * factor, height: Self.size.height), canvas: Self.size)
        let preview = try SelectionOps.refine(mask, SelectionRefinement(), strokes: strokes.scaled(by: 1 / Double(factor)),
                                              guide: { _ in (try guide(Self.canvas).image, grid) }).selection
        let result = try SelectionOps.refine(wide, SelectionRefinement(), strokes: strokes, guide: guide).selection
        var difference: Float = 0
        for y in 0..<grid.height {
            for x in 0..<grid.width {
                let sum = (0..<factor * factor).reduce(Float(0)) { $0 + result.coverage(x * factor + $1 % factor, y * factor + $1 / factor) }
                difference += abs(sum / Float(factor * factor) - preview.coverage(x, y))
            }
        }
        #expect(difference / Float(grid.area) < 0.02, "off by \(difference / Float(grid.area))")
    }

    /// The zoomed preview works out only what is on screen. It has to be the output's own bytes.
    @Test(arguments: [false, true])
    func anAreaHoldsTheSameBytesAsTheWholeResult(painted: Bool) throws {
        let size = IntSize(width: 900, height: 600)
        let image = try Self.picture(size) { x, y in Self.coverage(x - 440, y % 112) }
        let start = Selection(rect: IntRect(x: 100, y: 40, width: 398, height: 500), canvas: size)
        let strokes = painted ? SelectionEdgeStrokes([
            SelectionEdgeStroke(points: [CGPoint(x: 520, y: 20), CGPoint(x: 560, y: 300), CGPoint(x: 800, y: 310)], diameter: 90),
            SelectionEdgeStroke(points: [CGPoint(x: 500, y: 200)], diameter: 60, erases: true),
        ]) : SelectionEdgeStrokes()
        let guide: SelectionEdgeGuide = { _ in (image, IntRect(size: size)) }
        for settings in [SelectionRefinement(), SelectionRefinement(radius: 9, smartRadius: true),
                         SelectionRefinement(smooth: 4, feather: 6.5, contrast: 0.2, shiftEdge: 0.3, radius: 5)] {
            let whole = try SelectionOps.refine(start, settings, strokes: strokes, guide: guide, showEdge: true)
            for area in [IntRect(x: 460, y: 180, width: 120, height: 160),
                         IntRect(x: 740, y: 290, width: 160, height: 310)] {
                let part = try SelectionOps.refine(start, settings, strokes: strokes, in: area, guide: guide, overview: guide, showEdge: true)
                #expect(part.selection.mask == whole.selection.mask.cropped(to: area))
                #expect(part.band == whole.band?.cropped(to: area))
            }
        }
    }

    /// A lone strand can be far from the nearest fully selected color. A wide stroke over it makes the search as wide.
    @Test func paintedStrandsTakeTheForegroundColor() throws {
        let size = IntSize(width: 340, height: 20)
        var mask = GrayBuffer(size: size)
        for y in 0..<20 { for x in 0..<20 { mask[x, y] = 255 } }
        mask[300, 10] = 128
        var layer = Layer.pixels("Strand", buffer: PixelBuffer(width: 340, height: 20, fill: RGBA(r: 0, g: 0, b: 1)), at: .zero, format: .rgba8)
        try layer.withPixels { raster in
            raster.write(PixelBuffer(width: 20, height: 20, fill: RGBA(r: 1, g: 0, b: 0)), atDocument: .zero)
        }
        let stroke = SelectionEdgeStrokes([SelectionEdgeStroke(points: [CGPoint(x: 300, y: 10)], diameter: 600)])
        for (strokes, red) in [(SelectionEdgeStrokes(), Float(0)), (stroke, 1)] {
            var copy = layer
            try SelectionOps.decontaminate(&copy, selection: Selection(mask: mask), refinement: SelectionRefinement(), strokes: strokes, amount: 1)
            let pixel = try #require(copy.raster?.pixel(atDocument: IntPoint(x: 300, y: 10)))
            #expect(pixel.x == red, "\(pixel)")
        }
    }
}
