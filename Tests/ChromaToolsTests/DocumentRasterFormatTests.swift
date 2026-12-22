import ChromaCore
import CoreGraphics
import Testing
@testable import ChromaTools

@Suite struct DocumentRasterFormatTests {
    @Test func integralMovesPreserveSelectionCoverageAndClipTheEdges() throws {
        let size = IntSize(width: 40, height: 24)
        let layer = Layer.pixels("Dot", buffer: PixelBuffer(width: 9, height: 9, fill: .white), format: .rgba8)
        var doc = Document(size: size, pixelFormat: .rgba8, layers: [layer])
        var mask = GrayBuffer(size: size)
        mask[1, 2] = 255
        mask[4, 4] = 127
        mask[7, 5] = 34
        let selection = Selection(mask: mask)
        let lifted = try #require(LiftedPixels(layer: layer, selection: selection, format: .rgba8))
        for delta in [IntPoint.zero, .init(x: -3, y: 2), .init(x: 35, y: 17), .init(x: 50, y: 0)] {
            let affine = CGAffineTransform(translationX: Double(delta.x), y: Double(delta.y))
            let quad = lifted.sourceRect.cgRect.corners.map { $0.applying(affine) }
            lifted.apply(to: &doc, quad: quad, mapping: ImageMapping(affine), interpolation: .nearestNeighbor)
            var expected = GrayBuffer(size: size)
            expected.paste(mask, at: delta)
            #expect(doc.selection?.bounds == expected.nonZeroBounds())
            if let moved = doc.selection { #expect(moved.mask == expected) }
            if delta == .zero { #expect(doc.selection?.revision == selection.revision) }
        }
    }

    @Test(arguments: [PixelFormat.rgba8, .rgba16f, .rgba32f])
    func imageOperationsAndVectorCachesUseTheDocumentFormat(_ format: PixelFormat) throws {
        let size = IntSize(width: 96, height: 96)
        let dot = PixelBuffer(width: 12, height: 12, fill: .white)
        // Include a preexisting mismatched layer to cover conversion at a raster creation site.
        let oldFormat: PixelFormat = format == .rgba8 ? .rgba16f : .rgba8
        let layer = Layer.pixels("Pixels", buffer: dot, at: IntPoint(x: 12, y: 14), format: oldFormat)
        let doc = Document(size: size, pixelFormat: format, layers: [layer])
        let resized = ImageOps.resizeImage(doc, to: IntSize(width: 110, height: 120), interpolation: .bilinear)
        let cropped = ImageOps.crop(doc, to: IntRect(x: 13, y: 15, width: 20, height: 20))
        let rotated = ImageOps.rotateCanvas(doc, .clockwise90)
        for result in [resized, cropped, rotated] {
            #expect(result.activeLayer?.raster?.surface.format == format)
        }
        let filled = ImageOps.resizeCanvas(doc, to: IntSize(width: 100, height: 100), anchor: .center, fill: .black)
        #expect(filled.layers.first?.raster?.surface.format == format)

        let text = TextContent(string: "Bit depth")
        let shape = ShapeContent(kind: .ellipse, rect: CGRect(x: 5, y: 5, width: 24, height: 30))
        #expect(TextRenderer.render(text, colorSpace: doc.colorSpace, format: format).surface.format == format)
        #expect(TextRenderer.render(TextContent(), colorSpace: doc.colorSpace, format: format).surface.format == format)
        #expect(ShapeRenderer.render(shape, colorSpace: doc.colorSpace, format: format).surface.format == format)

        let selection = Selection(rect: IntRect(x: 12, y: 14, width: 5, height: 6), canvas: size)
        let lifted = try #require(LiftedPixels(layer: layer, selection: selection, format: format))
        #expect(lifted.floating.surface.format == format)
        #expect(lifted.remainder.surface.format == format)
    }
}
