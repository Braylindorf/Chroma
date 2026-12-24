import ChromaCore
@testable import ChromaTools
import Testing

@Suite struct SelectionColorsTests {
    @MainActor
    @Test(arguments: [ToolID.magicWand, .quickSelection])
    func activeLayerSelectionMatchesAcrossFormats(_ id: ToolID) {
        let size = IntSize(width: Tile.size + 8, height: 14)
        let offset = IntPoint(x: -7, y: 3)
        let stripeStart = Tile.size - 6
        var picture = PixelBuffer(width: Tile.size + 11, height: 8, fill: RGBA(r: 0, g: 0, b: 1, a: 0.5))
        let stripe = PixelBuffer(width: 14, height: picture.height, fill: RGBA(r: 1, g: 0.25, b: 0, a: 0.5))
        picture.paste(stripe, at: IntPoint(x: stripeStart, y: 0))
        let expected = Selection(rect: IntRect(x: stripeStart + offset.x, y: offset.y,
                                               width: stripe.width, height: stripe.height), canvas: size)

        for format in [PixelFormat.rgba8, .rgba16f, .rgba32f] {
            let layer = Layer.pixels("Stripes", buffer: picture, at: offset, format: format)
            let ctx = SelectionTestContext(Document(size: size, pixelFormat: format, layers: [layer]))
            ctx.options.selection.wandSampleAllLayers = false
            ctx.options.selection.quickSelectionSampleAllLayers = false
            ctx.options.selection.wandContiguous = true
            ctx.options.selection.wandTolerance = 0
            ctx.options.selection.antiAlias = false
            ctx.options.selection.quickSelectionDiameter = 4
            let tool = ctx.tool(for: id)
            let event = pointer(Double(stripeStart + offset.x + 3), Double(offset.y + 4))
            tool.mouseDown(event, ctx)
            tool.mouseUp(event, ctx)

            #expect(ctx.document.selection?.bounds == expected.bounds, "\(format)")
            #expect(ctx.document.selection?.mask == expected.mask, "\(format)")
            #expect(ctx.commits == [id.displayName])
        }
    }

    /// Erasing leaves the color of a 16-bit pixel under alpha 0, and an imported 8-bit image can hold such pixels too.
    /// They look the same as pixels that were never painted, so all of them match.
    @MainActor
    @Test(arguments: [PixelFormat.rgba8, .rgba16u], ["Magic Wand", "Magic Wand everywhere", "Quick Selection", "Grow", "Similar"])
    func colorUnderFullTransparencyIsIgnored(_ format: PixelFormat, _ command: String) {
        let size = IntSize(width: Tile.size + 40, height: 12)
        let bar = IntRect(x: 40, y: 0, width: 10, height: 6)
        var codes = [UInt16](repeating: 0, count: Tile.componentCount)
        for y in 0..<size.height {
            for x in 0..<Tile.size {
                let isRed = x < 20 || bar.contains(IntPoint(x: x, y: y))
                let color: [UInt16] = isRed ? [.max, 0, 0] : [0, UInt16(x * 255), .max]
                codes.replaceSubrange((y * Tile.size + x) * 4..<(y * Tile.size + x) * 4 + 4,
                                      with: color + [bar.contains(IntPoint(x: x, y: y)) ? .max : 0])
            }
        }
        var surface = TiledSurface(format: format)
        surface.setTile(format == .rgba8 ? codes.map { UInt8($0 >> 8) }.withUnsafeBytes { Tile(format: format, bytes: $0) }
                            : codes.withUnsafeBytes { Tile(format: format, bytes: $0) }, at: TileCoord(x: 0, y: 0))
        let raster = RasterContent(surface: surface)
        let layer = Layer(name: "Erased", content: .pixels(raster))
        let ctx = SelectionTestContext(Document(size: size, pixelFormat: format, layers: [layer]))
        ctx.options.selection.wandSampleAllLayers = false
        ctx.options.selection.quickSelectionSampleAllLayers = false
        ctx.options.selection.wandTolerance = 32
        ctx.options.selection.antiAlias = false
        ctx.options.selection.quickSelectionDiameter = 4
        ctx.options.selection.wandContiguous = command == "Magic Wand"
        if command == "Grow" || command == "Similar" {
            let start = Selection(rect: IntRect(x: 2, y: 2, width: 3, height: 3), canvas: size)
            ctx.document.selection = SelectionOps.match(start, raster: raster, canvas: size, tolerance: 32, contiguous: command == "Grow")
        } else {
            let tool = ctx.tool(for: command == "Quick Selection" ? .quickSelection : .magicWand)
            tool.mouseDown(pointer(5, 5), ctx)
            tool.mouseUp(pointer(5, 5), ctx)
        }
        var expected = GrayBuffer(size: size, value: 255)
        for y in 0..<bar.height { for x in bar.minX..<bar.maxX { expected[x, y] = 0 } }
        #expect(ctx.document.selection?.mask == expected)
    }

    @Test func float32SamplesUnpremultiplyClampAndHandleNaN() {
        let tiny = Float.leastNonzeroMagnitude
        let samples: [SIMD4<Float>] = [
            SIMD4(0.25, 0.125, 0.0625, 0.5),
            SIMD4(1.25, -0.25, 0.125, 0.5),
            SIMD4(.nan, -.infinity, .infinity, 0.5),
            SIMD4(tiny * 2, tiny, 0, tiny * 4),
        ]
        let size = IntSize(width: samples.count, height: 1)
        let rect = IntRect(size: size)
        var raster = RasterContent(format: .rgba32f)
        samples.withUnsafeBufferPointer { raster.writeFloatPixels($0, stride: size.width, in: rect) }
        let colors = SelectionColors(raster: raster, canvas: size)

        #expect(colors[0] == SIMD4<UInt16>(128, 64, 32, 128))
        #expect(colors[1] == SIMD4<UInt16>(255, 0, 64, 128))
        #expect(colors[2] == SIMD4<UInt16>(0, 0, 255, 128))
        #expect(colors[3] == SIMD4<UInt16>(128, 64, 0, 0))
    }
}
