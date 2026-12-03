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
