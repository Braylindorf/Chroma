import ChromaCore
import CoreGraphics
import Testing
@testable import ChromaTools

/// Layer ▸ Flip against the sampler that canvas turns and Image Size use, which reads and writes visible pixels.
struct LayerFlipTests {
    private static let formats: [PixelFormat] = [.rgba8, .rgba16f, .rgba32f]
    private let canvas = IntSize(width: 330, height: 290)
    /// Off the tile grid, over two tiles each way and past the canvas on the left and at the bottom.
    private let content = IntRect(x: -41, y: 33, width: 300, height: 280)

    private func stored(_ raster: RasterContent) -> [TileCoord: [UInt8]] {
        raster.surface.tiles.mapValues { $0.withUnsafeBytes { Array($0) } }
    }

    /// Every 8-bit color at every alpha, or colors no 8-bit code holds, with holes and hidden color.
    private func raster(_ format: PixelFormat) -> RasterContent {
        var raster = RasterContent(format: format, at: IntPoint(x: -57, y: 19))
        for coord in TiledSurface.tileCoords(covering: content.offset(by: .zero - raster.offset)) {
            let tile = TiledSurface.tileRect(coord).offset(by: raster.offset), part = tile.intersection(content)
            _ = raster.surface.editTileBytes(at: coord) { output in
                for y in part.minY..<part.maxY {
                    for x in part.minX..<part.maxX {
                        let i = (y - tile.y) * Tile.size + x - tile.x
                        let u = x - content.x, v = y - content.y
                        if format == .rgba8 {
                            let code = SIMD4(UInt8(u & 255), UInt8((u &* 3 &+ v) & 255), UInt8((u ^ v) & 255), UInt8(v & 255))
                            output.storeBytes(of: code, toByteOffset: i * 4, as: SIMD4<UInt8>.self)
                        } else {
                            let alpha = v % 9 == 0 ? 0 : Float(v) / 279
                            let color = SIMD3(Float(u) / 299, Float(u &* v % 1009) / 700, Float(u + v) / 579) * (alpha == 0 ? 0.3 : alpha)
                            PixelConversion.write(SIMD4(color, alpha), to: output, at: i, format: format)
                        }
                    }
                }
                return true
            }
        }
        return raster
    }

    private func document(_ raster: RasterContent, format: PixelFormat) -> (Document, LayerID) {
        let layer = Layer(name: "Pixels", content: .pixels(raster))
        return (Document(size: canvas, pixelFormat: format, layers: [layer]), layer.id)
    }

    private func mapping(horizontal: Bool) -> ImageMapping {
        ImageMapping(horizontal ? CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: Double(canvas.width), ty: 0)
                                : CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: Double(canvas.height)))
    }

    @Test(arguments: formats, [false, true])
    func everyVisiblePixelLandsWhereTheSamplerPutsIt(format: PixelFormat, horizontal: Bool) throws {
        let before = raster(format), (doc, id) = document(before, format: format)
        let source = try #require(before.surface.allocatedBounds?.offset(by: before.offset))
        let sampled = try #require(ImageResampler.raster(before, source: source, mapping: mapping(horizontal: horizontal),
                                                         interpolation: .nearestNeighbor, format: format))
        let flipped = try #require(ImageOps.flippingLayer(doc, id, horizontal: horizontal)?.layer(id)?.raster)
        #expect(flipped.surface.format == format)
        #expect(flipped.contentBounds() == sampled.contentBounds())
        var wrong = 0, seen = 0
        for y in -30..<(canvas.height + 30) {
            for x in -50..<(canvas.width + 50) {
                let point = IntPoint(x: x, y: y), pixel = sampled.pixel(atDocument: point)
                if pixel.w > 0 { seen += 1 }
                if flipped.pixel(atDocument: point) != pixel, pixel.w > 0 || flipped.pixel(atDocument: point).w > 0 { wrong += 1 }
            }
        }
        #expect(wrong == 0)
        #expect(seen > 70_000)
    }

    @Test(arguments: formats, [false, true])
    func flippingTwiceGivesBackEveryStoredByte(format: PixelFormat, horizontal: Bool) throws {
        let before = raster(format), (doc, id) = document(before, format: format)
        let once = try #require(ImageOps.flippingLayer(doc, id, horizontal: horizontal))
        let twice = try #require(ImageOps.flippingLayer(once, id, horizontal: horizontal)?.layer(id)?.raster)
        #expect(twice.offset == before.offset)
        // Compared first: a failed comparison of whole tiles takes a minute to describe.
        let same = stored(twice) == stored(before), moved = stored(try #require(once.layer(id)?.raster)) != stored(before)
        #expect(same)
        #expect(moved)
    }

    /// On its own there is nothing to flip. In a group it stays as it is while the rest turns around.
    @Test(arguments: formats)
    func anEmptyLayerStaysAsItIs(format: PixelFormat) throws {
        let empty = Layer(name: "Empty", content: .pixels(RasterContent(format: format, at: IntPoint(x: 12, y: -7))))
        let filled = Layer(name: "Pixels", content: .pixels(raster(format)))
        let group = Layer.group("Group", children: [empty, filled])
        let doc = Document(size: canvas, pixelFormat: format, layers: [group])
        #expect(ImageOps.flippingLayer(doc, empty.id, horizontal: true) == nil)
        let flipped = try #require(ImageOps.flippingLayer(doc, group.id, horizontal: true))
        let after = try #require(flipped.layer(empty.id)?.raster)
        #expect(after.surface.isEmpty && after.offset == IntPoint(x: 12, y: -7) && after.surface.format == format)
        #expect(flipped.layer(filled.id)?.raster?.contentBounds() != filled.raster?.contentBounds())
    }

    /// Pixels still in another format come out in the document's.
    @Test func otherFormatsAreConvertedAsBefore() throws {
        let before = raster(.rgba16f), (doc, id) = document(before, format: .rgba8)
        let source = try #require(before.surface.allocatedBounds?.offset(by: before.offset))
        let sampled = try #require(ImageResampler.raster(before, source: source, mapping: mapping(horizontal: true),
                                                         interpolation: .nearestNeighbor, format: .rgba8))
        let after = try #require(ImageOps.flippingLayer(doc, id, horizontal: true)?.layer(id)?.raster)
        #expect(after.surface.format == .rgba8 && after.offset == sampled.offset)
        let same = stored(after) == stored(sampled)
        #expect(same)
    }
}
