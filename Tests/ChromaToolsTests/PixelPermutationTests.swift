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

    /// Which pixels are selected.
    enum Region: CaseIterable, Sendable {
        /// Hard, soft and thin parts, empty and full blocks, one that touches the canvas edge, and isolated pixels.
        case mixed
        case feathered, canvas

        func mask(_ size: IntSize) -> GrayBuffer {
            var mask = GrayBuffer(size: size)
            for y in 0..<size.height {
                for x in 0..<size.width {
                    mask[x, y] = switch self {
                    case .canvas: 255
                    case .feathered: UInt8(clamping: min(x - 10, 320 - x, y - 5, 400 - y) * 9)
                    case .mixed:
                        if x > 170, y < 120 { (x / 40 + y / 24) % 2 == 0 ? 255 : 0 }
                        else if y > 300 { UInt8(truncatingIfNeeded: x &* 5 &+ y) | (x % 7 < 5 ? 255 : 0) }
                        else if x < 60 { (x &* 7 &+ y &* 3) % 41 == 0 ? 255 : 0 }
                        else if x < 170 { 255 }
                        else { (x + y) % 90 < 60 ? 255 : 254 }
                    }
                }
            }
            return mask
        }
    }

    /// What a selected turn leaves at `point`, worked out for that pixel alone.
    private func reference(_ before: RasterContent, _ mask: GrayBuffer, _ permutation: PixelPermutation, _ point: IntPoint) -> SIMD2<UInt64> {
        let format = before.surface.format
        func color(_ pixel: SIMD2<UInt64>) -> SIMD4<Float> {
            withUnsafeBytes(of: pixel) { PixelConversion.read($0.baseAddress!, at: 0, format: format) }
        }
        let from = permutation.source(of: point), outgoing = mask[point.x, point.y] == 255, below = bytes(before, point)
        guard mask[from.x, from.y] == 255 else { return outgoing ? .zero : below }
        if format == .rgba16u || outgoing { return bytes(before, from) }
        // A place without a tile has no pixel to land.
        guard stores(before, from) else { return below }
        let landing = bytes(before, from), above = color(landing)
        guard color(below).w > 0, above.w < 1 else { return landing }
        guard above.w > 0 else { return below }
        var mixed = SIMD2<UInt64>.zero
        withUnsafeMutableBytes(of: &mixed) {
            PixelConversion.write(above + color(below) * (1 - above.w), to: $0.baseAddress!, at: 0, format: format)
        }
        return mixed
    }

    /// The canvas and everywhere its pixels go.
    private func area(_ canvas: IntSize, _ permutation: PixelPermutation) -> IntRect {
        let canvas = IntRect(size: canvas)
        return canvas.union(permutation.mapping.bounds(of: canvas) ?? canvas).insetBy(dx: -2, dy: -2)
    }

    private func stores(_ raster: RasterContent, _ point: IntPoint) -> Bool {
        let local = point - raster.offset
        return raster.surface.tiles[TileCoord(x: floorDiv(local.x, Tile.size), y: floorDiv(local.y, Tile.size))] != nil
    }

    /// Opaque, clear and translucent samples in runs, with hidden color and a missing tile.
    private func varied(_ format: PixelFormat) -> RasterContent {
        var raster = RasterContent(format: format, at: IntPoint(x: -20, y: 13))
        let size = format.bytesPerPixel
        for coord in TiledSurface.tileCoords(covering: IntRect(x: 0, y: 0, width: 400, height: 400)) where coord != TileCoord(x: 1, y: 1) {
            let tile = TiledSurface.tileRect(coord)
            _ = raster.surface.editTileBytes(at: coord) { output in
                for y in 0..<Tile.size {
                    for x in 0..<Tile.size {
                        let column = tile.x + x, row = tile.y + y, n = column &* 31 ^ row &* 57
                        let alpha: Float = switch (column / 45 + row / 50) % 4 {
                        case 0, 1: 1
                        case 2: 0
                        default: Float(n & 255) / 255
                        }
                        let pixel = output + (y * Tile.size + x) * size
                        let color = SIMD4(Float(n & 63) / 63, Float(n >> 3 & 63) / 63, Float(n >> 6 & 63) / 63, 1) * alpha
                        PixelConversion.write(color, to: pixel, at: 0, format: format)
                        // Color can stay behind where nothing shows.
                        if alpha == 0, n % 3 == 0 { pixel.storeBytes(of: UInt8(truncatingIfNeeded: n) | 1, as: UInt8.self) }
                    }
                }
                return true
            }
        }
        return raster
    }

    /// Whole runs are copied at once. Every byte is what looking at each pixel gives.
    @Test(arguments: turns, PixelFormat.allCases)
    func aSelectedTurnIsExactAtItsEdges(turn: CGAffineTransform, format: PixelFormat) throws {
        let before = varied(format), permutation = try permutation(turn), canvas = IntSize(width: 340, height: 420)
        for region in Region.allCases where region == .mixed || turn == Self.turns[1] {
            let mask = region.mask(canvas), after = before.permuting(Selection(mask: mask), with: permutation)
            let area = area(canvas, permutation)
            var wrong = 0
            for y in area.minY..<area.maxY {
                for x in area.minX..<area.maxX {
                    let point = IntPoint(x: x, y: y)
                    if bytes(after, point) != reference(before, mask, permutation, point) { wrong += 1 }
                }
            }
            #expect(wrong == 0, "\(region)")
            // A tile whose pixels all stay the same is still the same tile.
            for (coord, tile) in before.surface.tiles where after.surface.tiles[coord]?.version != tile.version {
                let rect = TiledSurface.tileRect(coord).offset(by: before.offset)
                let changed = (rect.minY..<rect.maxY).contains { y in
                    (rect.minX..<rect.maxX).contains { bytes(after, IntPoint(x: $0, y: y)) != bytes(before, IntPoint(x: $0, y: y)) }
                }
                #expect(changed, "\(region): \(coord)")
            }
        }
    }

    @Test(arguments: turns, CMYKFormat.allCases)
    func aSelectedTurnOfInksIsExactAtItsEdges(turn: CGAffineTransform, format: CMYKFormat) throws {
        let canvas = IntSize(width: 340, height: 420), permutation = try permutation(turn)
        var before = CMYKRaster(format: format, at: IntPoint(x: 9, y: -14))
        let maximum = Int(format.maximum) + 1
        // Leaves a tile out on the right.
        for part in [IntRect(x: 9, y: 0, width: 256, height: 400), IntRect(x: 265, y: 0, width: 60, height: 200)] {
            before.edit(part) { point, _ in
                let n = point.x &* 131 &+ point.y &* 257
                func code(_ i: Int) -> UInt16 { UInt16((n &* (2 * i + 1)) % maximum) }
                return CMYKSample(ink: SIMD4(code(0), code(1), code(2), code(3)), alpha: point.x % 50 < 20 ? 0 : code(4))
            }
        }
        for region in Region.allCases where region == .mixed || turn == Self.turns[1] {
            let mask = region.mask(canvas), after = before.permuting(Selection(mask: mask), with: permutation)
            let area = area(canvas, permutation)
            var wrong = 0
            for y in area.minY..<area.maxY {
                for x in area.minX..<area.maxX {
                    let point = IntPoint(x: x, y: y), from = permutation.source(of: point)
                    let expected = mask[from.x, from.y] == 255 ? before.sample(at: from)
                        : mask[x, y] == 255 ? .clear : before.sample(at: point)
                    if after.sample(at: point) != expected { wrong += 1 }
                }
            }
            #expect(wrong == 0, "\(region)")
        }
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
