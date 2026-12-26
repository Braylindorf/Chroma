import ChromaCore
import CoreGraphics
import Testing
@testable import ChromaTools

/// Turns and flips move every stored byte to the pixel the geometry names, checked one pixel at a time.
struct PixelPermutationTests {
    /// The four turns, each also mirrored, away from the canvas origin. The first is an ordinary move.
    static let turns: [CGAffineTransform] = [
        CGAffineTransform(a: 1, b: 0, c: 0, d: 1, tx: 5, ty: -9),
        CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 301, ty: 12),
        CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: 77, ty: 410),
        CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: -40, ty: 263),
        CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: 256, ty: 0),
        CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: 333),
        CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: -3, ty: 8),
        CGAffineTransform(a: 0, b: -1, c: -1, d: 0, tx: 190, ty: 191),
    ]

    private let content = IntRect(x: -37, y: 21, width: 290, height: 270)

    /// Where the pixel at `point` ends up, by its center.
    private func moved(_ point: IntPoint, _ turn: CGAffineTransform) -> IntPoint {
        let center = CGPoint(x: Double(point.x) + 0.5, y: Double(point.y) + 0.5).applying(turn)
        return IntPoint(x: Int(center.x.rounded(.down)), y: Int(center.y.rounded(.down)))
    }

    private func permutation(_ turn: CGAffineTransform) throws -> PixelPermutation {
        try #require(PixelPermutation(ImageMapping(turn)))
    }

    /// Different bytes everywhere, hidden color under zero alpha included.
    private func byte(_ x: Int, _ y: Int, _ index: Int) -> UInt8 {
        UInt8(truncatingIfNeeded: (x &* 31) ^ (y &* 57) &+ index &* 11 &+ (x &* y) >> 3)
    }

    private func raster(_ format: PixelFormat) -> RasterContent {
        var raster = RasterContent(format: format, at: IntPoint(x: -20, y: 13))
        let size = format.bytesPerPixel
        for coord in TiledSurface.tileCoords(covering: content.offset(by: .zero - raster.offset)) {
            let tile = TiledSurface.tileRect(coord).offset(by: raster.offset), part = tile.intersection(content)
            _ = raster.surface.editTileBytes(at: coord) { output in
                for y in part.minY..<part.maxY {
                    for x in part.minX..<part.maxX {
                        let pixel = output + ((y - tile.y) * Tile.size + x - tile.x) * size
                        for i in 0..<size { pixel.storeBytes(of: byte(x, y, i), toByteOffset: i, as: UInt8.self) }
                    }
                }
                return true
            }
        }
        raster.declaredExtent = content.offset(by: .zero - raster.offset)
        return raster
    }

    /// The stored bytes of one pixel, and zeros where the layer has none.
    private func bytes(_ raster: RasterContent, _ point: IntPoint) -> SIMD2<UInt64> {
        let local = point - raster.offset
        let coord = TileCoord(x: floorDiv(local.x, Tile.size), y: floorDiv(local.y, Tile.size))
        var pixel = SIMD2<UInt64>.zero
        guard let tile = raster.surface.tiles[coord] else { return pixel }
        let origin = TiledSurface.tileRect(coord).origin
        let size = raster.surface.format.bytesPerPixel
        let index = ((local.y - origin.y) * Tile.size + local.x - origin.x) * size
        tile.withUnsafeBytes { stored in
            withUnsafeMutableBytes(of: &pixel) { $0.baseAddress!.copyMemory(from: stored.baseAddress! + index, byteCount: size) }
        }
        return pixel
    }

    @Test(arguments: turns, PixelFormat.allCases)
    func everyByteOfALayerMoves(turn: CGAffineTransform, format: PixelFormat) throws {
        let before = raster(format)
        let after = try #require(before.permuting(ImageMapping(turn)))
        var wrong = 0
        for y in (content.minY - 1)...content.maxY {
            for x in (content.minX - 1)...content.maxX {
                let point = IntPoint(x: x, y: y)
                if bytes(before, point) != bytes(after, moved(point, turn)) { wrong += 1 }
            }
        }
        #expect(wrong == 0)
        #expect(after.surface.tiles.count == before.surface.tiles.count)
        #expect(after.surface.format == format)
        #expect(after.declaredExtent?.offset(by: after.offset) == ImageMapping(turn).bounds(of: content))
    }

    @Test(arguments: turns, CMYKFormat.allCases)
    func everyInkAndItsAlphaMove(turn: CGAffineTransform, format: CMYKFormat) throws {
        var before = CMYKRaster(format: format, at: IntPoint(x: 9, y: -14))
        let maximum = Int(format.maximum) + 1
        before.edit(content) { point, _ in
            let n = point.x &* 131 &+ point.y &* 257
            func code(_ i: Int) -> UInt16 { UInt16(((n &* (2 * i + 1)) % maximum + maximum) % maximum) }
            return CMYKSample(ink: SIMD4(code(0), code(1), code(2), code(3)), alpha: code(4))
        }
        let after = try #require(before.permuting(permutation(turn)))
        var wrong = 0
        for y in (content.minY - 1)...content.maxY {
            for x in (content.minX - 1)...content.maxX {
                let point = IntPoint(x: x, y: y)
                if before.sample(at: point) != after.sample(at: moved(point, turn)) { wrong += 1 }
            }
        }
        #expect(wrong == 0)
        #expect(after.tiles.count == before.tiles.count)
    }

    /// Longer than one worker's band both ways and not a whole number of blocks, and one pixel across, where a quarter
    /// turn is a straight row or column.
    static let maskSizes = [IntSize(width: 301, height: 523), IntSize(width: 1, height: 523), IntSize(width: 301, height: 1)]

    @Test(arguments: turns, maskSizes.flatMap { [($0, false), ($0, true)] })
    func everyMaskSampleMoves(turn: CGAffineTransform, mask: (size: IntSize, words: Bool)) throws {
        let (size, words) = mask
        var before = LayerMask(size: size)
        before.origin = IntPoint(x: -11, y: 6)
        if words {
            before.setWordBuffer(GrayMask16(size: size, data: (0..<size.area).map { UInt16(truncatingIfNeeded: $0 &* 2_654_435) }))
        } else {
            before.buffer = GrayBuffer(width: size.width, height: size.height,
                                       data: (0..<size.area).map { UInt8(truncatingIfNeeded: ($0 &* 2_654_435) >> 8) })
        }
        let after = try #require(permutation(turn).mask(before))
        #expect(after.bounds.offset(by: after.origin) == ImageMapping(turn).bounds(of: before.bounds.offset(by: before.origin)))
        var wrong = 0
        for y in 0..<size.height {
            for x in 0..<size.width {
                let to = moved(IntPoint(x: x, y: y) + before.origin, turn) - after.origin
                let from = y * size.width + x, index = to.y * after.bounds.width + to.x
                let same = words ? before.wordBuffer?.data[from] == after.wordBuffer?.data[index]
                    : before.buffer.data[from] == after.buffer.data[index]
                if !same { wrong += 1 }
            }
        }
        #expect(wrong == 0)
    }

    @Test(arguments: turns)
    func aSelectionMovesAndStopsAtTheCanvas(turn: CGAffineTransform) throws {
        let canvas = IntRect(x: 0, y: 0, width: 340, height: 420)
        var mask = GrayBuffer(size: canvas.size)
        for y in 30..<350 { for x in 25..<200 where (x &* 7 &+ y &* 3) % 5 != 0 { mask[x, y] = 255 } }
        let before = Selection(mask: mask)
        let after = try #require(permutation(turn).selection(before, in: canvas))
        var expected = GrayBuffer(size: canvas.size)
        for y in 0..<canvas.height {
            for x in 0..<canvas.width where mask[x, y] != 0 {
                let to = moved(IntPoint(x: x, y: y), turn)
                if canvas.contains(to) { expected[to.x, to.y] = mask[x, y] }
            }
        }
        #expect(after.mask.data == expected.data)
    }

    /// Selected samples land whole, where they came from is cleared, and the rest stays.
    @Test(arguments: turns, PixelFormat.allCases)
    func everySelectedByteMoves(turn: CGAffineTransform, format: PixelFormat) throws {
        let canvas = IntRect(x: 0, y: 0, width: 340, height: 420)
        var before = raster(format)
        // Opaque, so nothing shows through the pixels that land.
        let size = format.bytesPerPixel
        let alpha: [UInt8] = switch format {
        case .rgba8: [255]
        case .rgba16u: [255, 255]
        case .rgba16f: [0, 0x3C]
        case .rgba32f: [0, 0, 0x80, 0x3F]
        }
        for coord in before.surface.tiles.keys {
            _ = before.surface.editTileBytes(at: coord) { output in
                for i in 0..<(Tile.size * Tile.size) {
                    let end = output + (i + 1) * size - alpha.count
                    for (n, value) in alpha.enumerated() { end.storeBytes(of: value, toByteOffset: n, as: UInt8.self) }
                }
                return true
            }
        }
        var mask = GrayBuffer(size: canvas.size)
        for y in 30..<250 { for x in 5..<200 where (x &* 7 &+ y &* 3) % 5 != 0 { mask[x, y] = 255 } }
        let after = before.permuting(Selection(mask: mask), with: try permutation(turn))
        var sources: [IntPoint: IntPoint] = [:]
        for y in 0..<canvas.height {
            for x in 0..<canvas.width where mask[x, y] != 0 { sources[moved(IntPoint(x: x, y: y), turn)] = IntPoint(x: x, y: y) }
        }
        var wrong = 0
        for y in -60...canvas.height {
            for x in -60...canvas.width {
                let point = IntPoint(x: x, y: y)
                let expected = sources[point].map { bytes(before, $0) }
                    ?? (mask[x, y] != 0 ? .zero : bytes(before, point))
                if bytes(after, point) != expected { wrong += 1 }
            }
        }
        #expect(wrong == 0)
    }

    /// A pasted or filled layer can hold one tile many times. Turning it doesn't store it many times.
    @Test func tilesThatShareTheirPixelsStillDo() throws {
        let turn = ImageMapping(Self.turns[1])
        var pixels = RasterContent(format: .rgba8)
        let tile = try #require(raster(.rgba8).surface.tiles.values.first)
        for x in 0..<6 { pixels.surface.setTile(tile, at: TileCoord(x: x, y: 0)) }
        pixels.surface.fill(premultiplied: SIMD4(1, 0, 0, 1), in: TiledSurface.tileRect(TileCoord(x: 0, y: 1)))
        let turned = try #require(pixels.permuting(turn))
        #expect(turned.surface.tiles.count == 7)
        #expect(Set(turned.surface.tiles.values.map { ObjectIdentifier($0.storage) }).count == 2)

        var inks = CMYKRaster(format: .cmyk8)
        let ink = CMYKTile(format: .cmyk8, filledWith: .black(.cmyk8))
        for x in 0..<6 { inks.setTile(ink, at: TileCoord(x: x, y: 0)) }
        let turnedInks = try #require(inks.permuting(permutation(Self.turns[1])))
        #expect(turnedInks.tiles.count == 6)
        #expect(Set(turnedInks.tiles.values.map { ObjectIdentifier($0.storage) }).count == 1)
    }
}
