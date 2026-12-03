import ChromaCore
import Testing
@testable import ChromaTools

@Suite struct PaintPixelOpsTests {
    @Test func fillClearAndCopyRespectCoverageAndOffset() throws {
        let canvas = IntSize(width: 32, height: 32)
        let origin = IntPoint(x: 12, y: 4)
        var layer = RasterContent(buffer: PixelBuffer(width: 8, height: 6, fill: RGBA(white: 0.5, a: 0.5)), at: origin)
        var mask = GrayBuffer(size: canvas)
        mask[12, 4] = 128
        mask[11, 4] = 255
        let selection = Selection(mask: mask)
        PixelOps.fill(&layer, canvas: canvas, selection: selection, color: .white, preserveTransparency: true)
        let changed = layer.pixel(atDocument: origin)
        #expect(changed.w == 0.5)
        #expect(abs(changed.x - 0.3755) < 0.001)
        #expect(layer.pixel(atDocument: IntPoint(x: 11, y: 4)).w == 0)
        #expect(layer.pixel(atDocument: IntPoint(x: 13, y: 4)).x == 0.25)

        let copied = try #require(PixelOps.copy(layer, canvas: canvas, selection: selection))
        #expect(copied.origin == IntPoint(x: 11, y: 4))
        #expect(copied.buffer.width == 2)
        #expect(abs(copied.buffer.pixel(1, 0).w - 0.251) < 0.001)
        PixelOps.clear(&layer, canvas: canvas, selection: selection)
        #expect(abs(layer.pixel(atDocument: origin).w - 0.249) < 0.001)
        #expect(layer.pixel(atDocument: IntPoint(x: 13, y: 4)).w == 0.5)
    }

    @Test func emptySelectionLeavesPixelsUntouched() {
        let canvas = IntSize(width: 12, height: 12)
        let empty = Selection(size: canvas)
        let image = PixelBuffer(width: 12, height: 12, fill: .white)
        var layer = RasterContent(buffer: image)
        PixelOps.clear(&layer, canvas: canvas, selection: empty)
        PixelOps.fill(&layer, canvas: canvas, selection: empty, color: .black)
        #expect(layer.read(documentRect: IntRect(size: canvas)) == image)
        #expect(PixelOps.copy(layer, canvas: canvas, selection: empty) == nil)
    }

    @Test func copyWorkingBufferKeepsItsHalfFloatCoverageRule() throws {
        let canvas = IntSize(width: 12, height: 12)
        let origin = IntPoint(x: 4, y: 5)
        let pixel = SIMD4<Float>(1.312547, -0.278432, 0.134579, 0.835412)
        var raster = RasterContent(format: .rgba32f, at: origin)
        raster.surface.fill(premultiplied: pixel, in: IntRect(x: 0, y: 0, width: 2, height: 1))
        var mask = GrayBuffer(size: canvas)
        mask[4, 5] = 255
        mask[5, 5] = 111

        let copy = try #require(PixelOps.copy(raster, canvas: canvas, selection: Selection(mask: mask)))
        let rounded = SIMD4<Float>(SIMD4<Float16>(pixel))
        let weighted = SIMD4<Float>(SIMD4<Float16>(rounded * (Float(111) / 255)))
        #expect(copy.origin == origin)
        #expect(copy.buffer.pixel(0, 0) == rounded)
        #expect(copy.buffer.pixel(1, 0) == weighted)
    }

    @Test func strokeWidthsInsideCenterOutsideAndAntialiasedCorners() {
        let canvas = IntSize(width: 30, height: 30)
        let selection = Selection(rect: IntRect(x: 8, y: 8, width: 14, height: 14), canvas: canvas)
        let xs = Array(4...12)
        func stroke(_ location: StrokeLocation, width: Int) -> ([Float], Float) {
            var raster = RasterContent()
            PixelOps.stroke(&raster, canvas: canvas, selection: selection,
                            width: width, color: .white, location: location)
            return (xs.map { raster.pixel(atDocument: IntPoint(x: $0, y: 14)).w },
                    raster.pixel(atDocument: IntPoint(x: 5, y: 7)).w)
        }
        #expect(stroke(.inside, width: 3).0 == [0, 0, 0, 0, 1, 1, 1, 0, 0])
        let outside = stroke(.outside, width: 3)
        #expect(outside.0 == [0, 1, 1, 1, 0, 0, 0, 0, 0])
        #expect(outside.1 > 0 && outside.1 < 1)
        #expect(stroke(.center, width: 3).0 == [0, 0, 0.5, 1, 1, 0.5, 0, 0, 0])
    }

    @Test func strokeIncludesCanvasBoundaryAndFeatheredEdge() {
        let canvas = IntSize(width: 16, height: 16)
        var raster = RasterContent()
        PixelOps.stroke(&raster, canvas: canvas, selection: .all(canvas),
                        width: 1, color: .white, location: .inside)
        #expect(raster.pixel(atDocument: IntPoint(x: 0, y: 8)).w == 1)
        #expect(raster.pixel(atDocument: IntPoint(x: 1, y: 8)).w == 0)

        var mask = GrayBuffer(size: canvas)
        for y in 4..<12 {
            mask[3, y] = 64
            for x in 4..<12 { mask[x, y] = 255 }
        }
        raster = RasterContent()
        PixelOps.stroke(&raster, canvas: canvas, selection: Selection(mask: mask),
                        width: 1, color: .white, location: .inside)
        #expect(abs(raster.pixel(atDocument: IntPoint(x: 3, y: 8)).w - 64 / 255) < 0.001)
    }
}
