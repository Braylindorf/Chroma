@testable import ChromaCore
import CoreGraphics
import Foundation
import Testing

@Suite struct WideMaskFeatherTests {
    /// A coarse cell can straddle one or both edges. Compare against an explicitly
    /// extended plane, with different values along each side and a live brush edit.
    @Test(arguments: [6.0, 70.0])
    func canvasEdgeFeatherMatchesRepeatedRowsAndColumns(radius: Double) throws {
        let size = IntSize(width: 29, height: 21)
        var mask = LayerMask(size: size, fill: 67)
        mask.featherCanvas = size
        mask.adjustments = MaskAdjustments(feather: radius)
        mask.buffer.data = (0..<size.area).map { UInt8(truncatingIfNeeded: $0 * 37) }
        mask.promoteTo16Bit()
        _ = mask.editPaintTile(TileCoord(x: 0, y: 0)) {
            $0[(size.height - 1) * Tile.size + size.width - 1] = 407
            return true
        }
        mask.touch()
        let rect = IntRect(size: size), padded = mask.adjustments.expanded(rect)
        var reference = LayerMask(size: .zero, fill: 67, origin: padded.origin)
        var samples = GrayMask16(size: padded.size, value: 0)
        for y in padded.minY..<padded.maxY {
            for x in padded.minX..<padded.maxX {
                let p = IntPoint(x: clamp(x, 0, size.width - 1), y: clamp(y, 0, size.height - 1))
                samples.data[(y - padded.y) * padded.width + x - padded.x] = mask.code(atDocument: p)
            }
        }
        reference.setWordBuffer(samples)
        reference.adjustments = mask.adjustments
        func codes(_ layerMask: LayerMask) throws -> [UInt16] {
            try LayerCoverage(pixel: layerMask, vector: nil).adjustedCodes(in: rect, factor: 1, word: true)
        }
        #expect(try codes(mask) == codes(reference))
        mask.origin = IntPoint(x: 2, y: 2)
        let moved = try codes(mask)
        mask.featherCanvas = nil
        #expect(try moved == codes(mask))
    }

    @Test func featheredDabOutsideCropChangesItsCoverageRevision() throws {
        let crop = IntRect(x: 40, y: 12, width: 4, height: 8)
        let dab = IntRect(x: 34, y: 8, width: 6, height: 16)
        var mask = LayerMask(size: IntSize(width: 64, height: 32))
        mask.adjustments = MaskAdjustments(feather: 12)
        func codes() throws -> [UInt16] {
            try LayerCoverage(pixel: mask, vector: nil).adjustedCodes(in: crop, factor: 1, word: true)
        }
        let original = try codes()
        let previous = mask.coverageRevision(in: crop)
        _ = mask.editPaintTile(TileCoord(x: 0, y: 0)) { samples in
            for y in dab.minY..<dab.maxY {
                for x in dab.minX..<dab.maxX { samples[y * Tile.size + x] = 0 }
            }
            return true
        }
        mask.touch(paintRect: dab)

        #expect(try codes() != original)
        #expect(mask.coverageRevision(in: crop) != previous)
    }

    @Test(arguments: [false, true])
    func paintCropMatchesMaterializedMask(word: Bool) throws {
        var mask = LayerMask(size: IntSize(width: 32, height: 18), fill: 255, origin: IntPoint(x: 250, y: 3))
        mask.defaultValue = 64
        if word { mask.promoteTo16Bit() }
        mask.expandPaintTiles(to: IntRect(x: 245, y: 2, width: 48, height: 24))
        _ = mask.editPaintTile(TileCoord(x: 1, y: 0)) {
            $0[6 * Tile.size] = 12345
            return true
        }
        let crop = IntRect(x: 2, y: 1, width: 16, height: 9)
        if word {
            let (samples, rect) = try #require(mask.wordPlane(for: crop))
            let materialized = try #require(mask.wordBuffer)
            #expect(rect == IntRect(size: crop.size))
            #expect(samples.data == materialized.cropped(to: crop, outside: 64 * 257).data)
        } else {
            let (samples, rect) = mask.bytePlane(for: crop)
            #expect(rect == IntRect(size: crop.size))
            #expect(samples == mask.buffer.cropped(to: crop, outside: 64))
        }
    }

    @Test func movingAPaintedMaskInvalidatesPaintProvenance() {
        var mask = LayerMask(size: IntSize(width: 16, height: 20))
        mask.adjustments = MaskAdjustments(feather: 64)
        let previous = mask.revision
        mask.touch(paintRect: IntRect(x: 3, y: 4, width: 2, height: 2))
        #expect(mask.paintDamage(since: previous) != nil)
        mask.origin = IntPoint(x: 5, y: 6)
        #expect(mask.paintDamage(since: previous) == nil)
    }
}

extension WideMaskFeatherTests {
    @Test(arguments: [64.0, 250, 1000], [false, true])
    func wideFeatherFollowsGaussianAndIsIndependentOfSamplingCrop(radius: Double, vector: Bool) throws {
        let edge = 133
        let rect = IntRect(x: edge, y: -2048, width: 4096, height: 4096)
        let settings = MaskAdjustments(feather: radius)
        let coverage: LayerCoverage
        if vector {
            let points = [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
                          CGPoint(x: rect.maxX, y: rect.maxY), CGPoint(x: rect.minX, y: rect.maxY)]
            let path = VectorPath(name: "Edge", subpaths: [Subpath(anchors: points.map { PathAnchor($0) }, isClosed: true)])
            var mask = try #require(VectorMask(path: path))
            mask.adjustments = settings
            coverage = LayerCoverage(pixel: nil, vector: mask)
        } else {
            var mask = LayerMask(size: rect.size, fill: 255, origin: rect.origin)
            mask.defaultValue = 0
            mask.adjustments = settings
            coverage = LayerCoverage(pixel: mask, vector: nil)
        }

        let size = IntSize(width: 4, height: 4)
        var maximumError = 0.0
        for fraction in [-1.25, -0.8, -0.4, -0.2, 0, 0.2, 0.4, 0.8, 1.25] {
            let x = 4 * Int(floor((Double(edge) + fraction * radius) / 4))
            let point = IntPoint(x: x, y: 0)
            let crop = IntRect(origin: point, size: size)
            let fine = try coverage.rasterizedVector(in: crop, factor: 1, word: true)
            let shifted = try coverage.rasterizedVector(in: crop.insetBy(dx: -9, dy: -3), factor: 1, word: true)
            let sample = fine.code(atDocument: point)
            #expect(sample == shifted.code(atDocument: point))
            #expect(abs(Int(sample) - Int((coverage.value(at: point, word: true) * 65535).rounded())) <= 1)

            let coarseRect = IntRect(x: x / 4, y: 0, width: 1, height: 1)
            let coarse = try coverage.rasterizedVector(in: coarseRect, factor: 4, word: true)
            let mean = Double(try #require(fine.wordBuffer).data.reduce(0) { $0 + Int($1) }) / 16
            #expect(abs(Double(coarse.code(atDocument: coarseRect.origin)) - mean) <= 1)
            let gaussian = 0.5 * (1 + erf((Double(x) + 0.5 - Double(edge)) / (radius / 2 * sqrt(2))))
            maximumError = max(maximumError, abs(Double(sample) / 65535 - gaussian) * 255)
        }
        // The three discrete boxes approximate a Gaussian and keep a deterministic finite support.
        #expect(maximumError < 3.5, "maximum error in byte codes: \(maximumError)")
    }

    /// Averaged cells are kept between reads, so each edit has to let go of the ones it changes.
    @Test(arguments: [false, true], [6.0, 70]) func editsShowInCellsThatWereAlreadyRead(word: Bool, feather: Double) throws {
        let size = IntSize(width: 300, height: 280), window = IntRect(x: 0, y: -40, width: 420, height: 400)
        var mask = LayerMask(size: size, fill: 0, origin: IntPoint(x: 37, y: -11))
        mask.defaultValue = 40
        if word { mask.promoteTo16Bit() }
        mask.adjustments = MaskAdjustments(density: 0.9, feather: feather)
        func codes(_ mask: LayerMask) throws -> [UInt16] {
            try LayerCoverage(pixel: mask, vector: nil).adjustedCodes(in: window, factor: 1, word: true)
        }
        /// The same samples in a mask that nothing has read yet.
        func unread(_ mask: LayerMask) -> LayerMask {
            var copy = LayerMask(size: mask.size, origin: mask.origin)
            if let words = mask.wordBuffer { copy.setWordBuffer(words) } else { copy.buffer = mask.buffer }
            copy.defaultValue = mask.defaultValue
            copy.adjustments = mask.adjustments
            return copy
        }
        func fill(_ mask: inout LayerMask, _ rect: IntRect, _ code: UInt16) {
            for coord in TiledSurface.tileCoords(covering: rect) {
                let tile = TiledSurface.tileRect(coord), part = tile.intersection(rect)
                _ = mask.editPaintTile(coord) { samples in
                    for y in part.minY..<part.maxY { for x in part.minX..<part.maxX { samples[(y - tile.y) * Tile.size + x - tile.x] = code } }
                    return true
                }
            }
            mask.touch(paintRect: rect)
        }
        let steps: [(String, (inout LayerMask) -> Void)] = [
            ("in place", { mask in
                for y in 60..<130 { for x in 50..<140 {
                    if word { mask.wordBuffer?.data[y * 300 + x] = 60000 } else { mask.buffer[x, y] = 230 }
                } }
                mask.touch()
            }),
            ("painted", { fill(&$0, IntRect(x: 210, y: 90, width: 90, height: 100), 65535) }),
            ("painted again", { fill(&$0, IntRect(x: 225, y: 100, width: 40, height: 60), 0) }),
            ("settled", { $0.settlePaintTiles(); $0.touch() }),
            ("painted past the edge", { mask in
                mask.expandPaintTiles(to: IntRect(x: 20, y: -30, width: 380, height: 340))
                fill(&mask, IntRect(x: 330, y: 200, width: 70, height: 110), 65535)
            }),
            ("settled larger", { $0.settlePaintTiles(); $0.touch() }),
            ("inverted", { $0.invertCoverage() })
        ]
        var before = try codes(mask)
        for (name, edit) in steps {
            edit(&mask)
            let after = try codes(mask), expected = try codes(unread(mask))
            #expect(zip(after, expected).allSatisfy { abs(Int($0) - Int($1)) <= 1 }, "\(name)")
            #expect((after == before) == name.hasPrefix("settled"), "\(name)")
            before = after
        }
    }

    @Test func narrowFeatherKeepsTheOriginalThreeBoxResponse() throws {
        let size = IntSize(width: 16, height: 24)
        var mask = LayerMask(size: size, fill: 255)
        mask.defaultValue = 0
        mask.adjustments = MaskAdjustments(feather: 3)
        let coverage = LayerCoverage(pixel: mask, vector: nil)
        let expected = [0, 1, 4, 10, 17, 23, 26, 27]
        for (x, sum) in zip(-4...3, expected) {
            let point = IntPoint(x: x, y: 12)
            let code = Int((coverage.value(at: point, word: true) * 65535).rounded())
            #expect(code == Int((Double(sum) * 65535 / 27).rounded()))
        }
    }
}
