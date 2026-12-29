import ChromaCore
@testable import ChromaTools
import CoreGraphics
import Metal
import Testing

@Suite struct ImageOpsTests {
    @Test(arguments: [PixelFormat.rgba8, .rgba16u, .rgba16f, .rgba32f])
    func cropSharesInteriorTilesAndClipsEdgesAtNativePrecision(_ format: PixelFormat) throws {
        let size = IntSize(width: 768, height: 768)
        var doc = Document(size: size, pixelFormat: format)
        let center = TileCoord(x: 1, y: 1)
        doc.layers[0].withPixels { raster in
            raster.offset = IntPoint(x: 3, y: 4)
            raster.surface.fill(premultiplied: SIMD4(0.12345, 0.25, 0.5, 0.75), in: IntRect(x: 257, y: 264, width: 7, height: 11))
        }
        let original = try #require(doc.activeLayer?.raster)
        let frame = IntRect(x: 63, y: 87, width: 612, height: 520)
        let cropped = try #require(ImageOps.crop(doc, to: frame).activeLayer?.raster)
        #expect(cropped.surface.tiles[center]?.storage === original.surface.tiles[center]?.storage)
        #expect(cropped.contentBounds() == IntRect(size: frame.size))
        for point in [IntPoint(x: -1, y: 1), IntPoint(x: 0, y: -1), IntPoint(x: 612, y: 1), IntPoint(x: 0, y: 520)] {
            #expect(cropped.pixel(atDocument: point) == .zero)
            #expect(original.pixel(atDocument: point + frame.origin).w == 1)
        }
    }

    @Test func featherFollowsTheNewCanvasAfterCroppingOrResizing() throws {
        let size = IntSize(width: 27, height: 23)
        var mask = LayerMask(size: size, fill: 0)
        mask.defaultValue = 255
        mask.adjustments = MaskAdjustments(feather: 6)
        mask.featherCanvas = size
        var layer = Layer(name: "Subject", content: .solidColor(.white))
        layer.mask = mask
        let doc = Document(size: size, layers: [layer])
        let frame = IntRect(x: 3, y: 2, width: 19, height: 17)
        let corner = IntPoint(x: frame.width - 1, y: frame.height - 1)
        for edited in [ImageOps.crop(doc, to: frame), ImageOps.resizeImage(doc, to: frame.size, interpolation: .nearestNeighbor)] {
            #expect(edited.size == frame.size)
            #expect(LayerCoverage(edited.layers[0]).value(at: corner, word: false) == 0)
        }
        let larger = ImageOps.resizeCanvas(doc, to: IntSize(width: 45, height: 41), anchor: .topLeft, fill: nil)
        let edge = IntPoint(x: size.width - 1, y: size.height - 1)
        #expect(LayerCoverage(larger.layers[0]).value(at: edge, word: false) > 0.5)

        let turn = try #require(ImageOps.rotationGeometry(size, .clockwise90))
        var output = CropOutput()
        output.width = 30
        output.height = 26
        let (edited, _) = try #require(try ImageOps.commitCrop(
            doc, rotation: turn, rect: IntRect(x: 3, y: 3, width: 15, height: 13), aspect: 15.0 / 13,
            output: output, deletePixels: true, interpolation: .nearestNeighbor))
        #expect(edited.layers[0].mask?.featherCanvas == edited.size)
        #expect(edited.layers[0].mask?.adjustments.feather == 12)
        #expect(LayerCoverage(edited.layers[0]).value(at: IntPoint(x: 29, y: 25), word: false) == 0)
    }

    @Test func canvasGrowthStopsAtTheDocumentSideLimit() throws {
        let large = Document(size: IntSize(width: 220_000, height: 220_000), background: nil)
        let turn = CanvasRotation.arbitrary(degrees: 45)
        #expect(throws: ImageOps.CanvasSizeError.self) { try ImageOps.rotatingCanvas(large, turn) }
        #expect(ImageOps.rotateCanvas(large, turn).size == large.size)

        let doc = Document(size: IntSize(width: 12, height: 3), background: nil)
        let wide = IntRect(x: -4, y: 0, width: 300_001, height: 3)
        #expect(ImageOps.crop(doc, to: wide).size == doc.size)
        #expect(throws: ImageOps.CanvasSizeError.self) {
            try ImageOps.commitCrop(doc, rotation: (.identity, doc.size, true), rect: wide,
                                    aspect: 1, output: CropOutput(), deletePixels: true, interpolation: .bilinear)
        }
        let limit = IntRect(x: 0, y: 0, width: 300_000, height: 3)
        let cropped = ImageOps.crop(doc, to: limit)
        #expect(cropped.size == limit.size)
        #expect(ImageOps.rotateCanvas(cropped, .clockwise90).size.height == 300_000)
    }

    @Test func canvasSizeCanKeepOrReduceAnOversizedSideButCannotExtendIt() {
        let original = IntSize(width: 300_004, height: 2)
        let doc = Document(size: original, background: nil)
        for width in [300_004, 300_002] {
            let target = IntSize(width: width, height: 1)
            #expect(ImageOps.resizeCanvas(doc, to: target, anchor: .topLeft, fill: nil).size == target)
        }
        let wider = IntSize(width: 300_005, height: 2)
        let refused = ImageOps.resizeCanvas(doc, to: wider, anchor: .topLeft, fill: .white)
        #expect(refused.size == original && refused.layers.count == doc.layers.count)
    }

    @Test func perspectiveCropClipsOffsetMaskEquallyAtBothDepths() throws {
        let canvas = IntSize(width: 112, height: 104)
        let output = IntSize(width: 61, height: 52)
        let corners = [CGPoint(x: 45.2, y: 8.1), CGPoint(x: 53.2, y: 8.1),
                       CGPoint(x: 90.4, y: 70.3), CGPoint(x: 8.1, y: 70.3)]
        var mask = LayerMask(size: IntSize(width: 41, height: 88), fill: 103, origin: IntPoint(x: 32, y: -12))
        for y in 0..<mask.size.height {
            for x in 0..<mask.size.width { mask.buffer[x, y] = UInt8((x * 5 + y * 3) % 201) }
        }

        let mapping = try #require(ImageMapping(rectifying: corners, to: IntRect(size: output)))
        let (u, v, t) = mapping.forward.columns
        let stored = mask.bounds.offset(by: mask.origin)
        let weights = stored.cgRect.corners.map { u.z * $0.x + v.z * $0.y + t.z }
        // The stored rectangle crosses the projective horizon. Its intersection with the crop quad does not.
        #expect(weights.contains { $0 < 0 })
        #expect(weights.contains { $0 > 0 })

        func crop(_ depth: BitDepth) throws -> LayerMask {
            var doc = Document(size: canvas, pixelFormat: depth.pixelFormat, background: nil)
            doc.bitDepth = depth
            var layer = Layer.pixels("Masked", format: depth.pixelFormat)
            layer.mask = mask
            if depth == .sixteen { layer.mask?.promoteTo16Bit() }
            doc.insert(layer, above: nil)
            doc.setActiveLayer(layer.id)
            let (result, _) = try ImageOps.perspectiveCrop(doc, corners: corners, size: output, resolution: 72,
                                                           interpolation: .bilinear, shouldContinue: { true })
            return try #require(result.activeLayer?.mask)
        }

        let byte = try crop(.eight)
        let word = try crop(.sixteen)
        #expect(byte.origin == word.origin)
        #expect(byte.size == word.size)
        #expect(byte.defaultValue == 103 && word.defaultValue == 103)
        #expect(!byte.size.isEmpty)
        #expect(byte.buffer.data.contains { $0 != 103 })
        #expect(byte.code(atDocument: IntPoint(x: 0, y: output.height - 1)) == 103 * 257)
        var maxDifference = 0
        for y in 0..<output.height {
            for x in 0..<output.width {
                let p = IntPoint(x: x, y: y)
                maxDifference = max(maxDifference, abs(Int(byte.code(atDocument: p)) - Int(word.code(atDocument: p))))
            }
        }
        // Independent rounding to a byte and to a word can differ by half a byte step plus half a word step.
        #expect(maxDifference <= 129)
    }

    @Test func nearestResizePreservesPremultipliedPixelsAndMovesMasks() throws {
        let halfRed = RGBA(r: 1, g: 0, b: 0, a: 0.5)
        var pixels = PixelBuffer(width: 2, height: 2, fill: halfRed)
        pixels.setPixel(1, 0, selectionBlue.premultiplied)
        var layer = Layer.pixels("Photo", buffer: pixels)
        var mask = LayerMask(size: pixels.size)
        mask.buffer[0, 1] = 0
        layer.mask = mask
        var doc = Document(size: pixels.size, pixelFormat: .rgba16f, layers: [layer])
        doc.selection = Selection(rect: IntRect(x: 1, y: 0, width: 1, height: 1), canvas: doc.size)
        let out = ImageOps.resizeImage(doc, to: IntSize(width: 4, height: 6), interpolation: .nearestNeighbor, resolution: 300)
        #expect(out.size == IntSize(width: 4, height: 6))
        #expect(out.resolution == 300)
        let result = try #require(out.activeLayer?.raster).read(documentRect: out.bounds)
        #expect(result.pixel(0, 0) == halfRed.premultiplied)
        #expect(result.pixel(3, 2) == selectionBlue.premultiplied)
        #expect(result.pixel(1, 5) == halfRed.premultiplied)
        #expect(out.activeLayer?.mask?.value(atDocument: IntPoint(x: 0, y: 5)) == 0)
        #expect(out.selection?.bounds == IntRect(x: 2, y: 0, width: 2, height: 3))
    }

    @Test func bicubicDownscaleAreaAveragesAndBilinearIsPremultiplied() throws {
        var pixels = PixelBuffer(width: 4, height: 4)
        for y in 0..<4 {
            for x in 0..<4 where (x + y).isMultiple(of: 2) {
                pixels.setPixel(x, y, selectionRed.premultiplied)
            }
        }
        let doc = Document(size: pixels.size, pixelFormat: .rgba16f, layers: [Layer.pixels("Checker", buffer: pixels)])
        let tiny = ImageOps.resizeImage(doc, to: IntSize(width: 1, height: 1), interpolation: .bicubic)
        #expect(tiny.activeLayer?.raster?.pixel(atDocument: .zero) == SIMD4(0.5, 0, 0, 0.5))

        let result = ImageOps.resizeImage(doc, to: IntSize(width: 8, height: 8), interpolation: .bilinear)
        let blended = try #require(result.activeLayer?.raster?.pixel(atDocument: IntPoint(x: 1, y: 0)))
        #expect(blended == SIMD4(0.75, 0, 0, 0.75))
    }

    @Test func exactQuarterTurnsReturnPixelsSelectionAndGuidesToIdentity() throws {
        var pixels = PixelBuffer(width: 5, height: 3)
        pixels.setPixel(0, 0, selectionRed.premultiplied)
        pixels.setPixel(4, 1, selectionBlue.premultiplied)
        var doc = Document(size: pixels.size, layers: [Layer.pixels("Asymmetric", buffer: pixels)])
        doc.selection = Selection(rect: IntRect(x: 1, y: 1, width: 3, height: 2), canvas: doc.size)
        doc.guides = [Guide(orientation: .horizontal, position: 1)]
        var rotated = ImageOps.rotateCanvas(doc, .clockwise90)
        #expect(rotated.size == IntSize(width: 3, height: 5))
        #expect(rotated.activeLayer?.raster?.pixel(atDocument: IntPoint(x: 2, y: 0)) == selectionRed.premultiplied)
        #expect(rotated.activeLayer?.raster?.pixel(atDocument: IntPoint(x: 1, y: 4)) == selectionBlue.premultiplied)
        #expect(rotated.guides.first?.orientation == .vertical)
        #expect(rotated.guides.first?.position == 2)
        for _ in 1..<4 { rotated = ImageOps.rotateCanvas(rotated, .clockwise90) }
        let final = try #require(rotated.activeLayer?.raster)
        #expect(rotated.size == doc.size)
        #expect(final.read(documentRect: doc.bounds) == pixels)
        #expect(rotated.selection?.mask == doc.selection?.mask)
        #expect(rotated.guides == doc.guides)
    }

    @Test func arbitraryRotationExpandsAndHasTransparentCorners() {
        let size = IntSize(width: 8, height: 6)
        let doc = Document(size: size, layers: [Layer(name: "Fill", content: .solidColor(.white))])
        let turned = ImageOps.rotateCanvas(doc, .arbitrary(degrees: 45))
        #expect(turned.size == IntSize(width: 10, height: 10))
        #expect(turned.activeLayer?.raster?.pixel(atDocument: .zero) == .zero)
        #expect(turned.activeLayer?.raster?.pixel(atDocument: IntPoint(x: 5, y: 5)) == RGBA.white.premultiplied)
    }

    @Test func cropKeepsOrDiscardsOutsidePixelsAndMask() throws {
        let size = IntSize(width: 8, height: 6)
        var layer = Layer.pixels("Photo", buffer: PixelBuffer(width: size.width, height: size.height, fill: selectionRed))
        var mask = LayerMask(size: size, fill: 255)
        mask.buffer[0, 0] = 0
        layer.mask = mask
        let doc = Document(size: size, layers: [layer])
        let rect = IntRect(x: 2, y: 1, width: 4, height: 4)
        let kept = ImageOps.crop(doc, to: rect, deletePixels: false)
        let deleted = ImageOps.crop(doc, to: rect, deletePixels: true)
        let k = try #require(kept.activeLayer?.raster), d = try #require(deleted.activeLayer?.raster)
        #expect(k.offset == IntPoint(x: -2, y: -1))
        #expect(k.contentBounds() == IntRect(x: -2, y: -1, width: 8, height: 6))
        #expect(d.contentBounds() == deleted.bounds)
        #expect(k.read(documentRect: kept.bounds) == d.read(documentRect: deleted.bounds))
        #expect(kept.activeLayer?.mask?.value(atDocument: IntPoint(x: -2, y: -1)) == 0)
        #expect(deleted.activeLayer?.mask?.value(atDocument: IntPoint(x: -2, y: -1)) == 255)
        let restored = ImageOps.resizeCanvas(kept, to: size, anchor: .center, fill: nil)
        #expect(restored.activeLayer?.raster?.contentBounds() == doc.bounds)
    }

    @Test func resizeCanvasAnchorsFillAroundExistingPixelsAndFlipsLayer() {
        let doc = Document(size: IntSize(width: 2, height: 3), background: selectionRed)
        let bigger = ImageOps.resizeCanvas(doc, to: IntSize(width: 5, height: 4), anchor: .bottomRight, fill: selectionBlue)
        #expect(bigger.activeLayer?.raster?.pixel(atDocument: .zero) == selectionBlue.premultiplied)
        #expect(bigger.activeLayer?.raster?.pixel(atDocument: IntPoint(x: 3, y: 1)) == selectionRed.premultiplied)
        let flipped = ImageOps.flipCanvas(bigger, horizontal: true)
        #expect(flipped.activeLayer?.raster?.pixel(atDocument: IntPoint(x: 0, y: 1)) == selectionRed.premultiplied)
        #expect(flipped.activeLayer?.raster?.pixel(atDocument: IntPoint(x: 4, y: 1)) == selectionBlue.premultiplied)
    }

    @Test func trimUsesVisibleCompositeAndFlipLayerMovesLinkedMask() throws {
        let size = IntSize(width: 8, height: 6)
        let rect = IntRect(x: 2, y: 1, width: 3, height: 2)
        let hideRect = IntRect(x: 0, y: 0, width: 8, height: 6)
        var foreground = Layer.pixels("Foreground", buffer: PixelBuffer(width: 3, height: 2, fill: selectionRed), at: rect.origin)
        var hidden = Layer.pixels("Hidden", buffer: PixelBuffer(width: 8, height: 6, fill: selectionBlue), at: hideRect.origin)
        hidden.isVisible = false
        var mask = LayerMask(size: size)
        mask.buffer[2, 1] = 0
        foreground.mask = mask
        let doc = Document(size: size, layers: [hidden, foreground])
        let trimmed = ImageOps.trim(doc)
        #expect(trimmed.size == rect.size)
        #expect(trimmed.activeLayer?.raster?.contentBounds() == trimmed.bounds)
        let flipped = ImageOps.flipLayer(doc, foreground.id, horizontal: true)
        let mirrored = try #require(flipped.activeLayer?.raster)
        #expect(mirrored.contentBounds() == IntRect(x: 3, y: 1, width: 3, height: 2))
        #expect(flipped.activeLayer?.mask?.value(atDocument: IntPoint(x: 5, y: 1)) == 0)
    }

    @Test func resizeMovesEditableTextAndShapeGeometry() throws {
        let size = IntSize(width: 40, height: 30)
        let text = TextContent(string: "Chroma", fontSize: 10, origin: CGPoint(x: 8, y: 7))
        let shape = ShapeContent(kind: .ellipse, rect: CGRect(x: 4, y: 5, width: 6, height: 8), strokeWidth: 2)
        let doc = Document(size: size, layers: [
            Layer(name: "Type", content: .text(text, rendered: RasterContent())),
            Layer(name: "Shape", content: .shape(shape, rendered: RasterContent()))
        ])
        let result = ImageOps.resizeImage(doc, to: IntSize(width: 80, height: 60), interpolation: .bicubic)
        guard case .text(let t, _) = result.layers[0].content, case .shape(let s, _) = result.layers[1].content
        else { Issue.record("Layer should remain editable"); return }
        #expect(t.fontSize == 20)
        #expect(t.origin == CGPoint(x: 16, y: 14))
        #expect(s.rect == CGRect(x: 8, y: 10, width: 12, height: 16))
        #expect(s.strokeWidth == 4)
    }

    @Test func metalImageSamplerCompilesAndRunsOnAppleSilicon() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { return }
        let gpu = try #require(MetalImageResampler.shared)
        let input = PixelBuffer(width: 2, height: 2, fill: selectionRed)
        let output = IntRect(x: 0, y: 0, width: 4, height: 4)
        let repair: @Sendable (Int, Int) -> SIMD4<Float> = { _, _ in
            Issue.record("This scale should sample entirely on Metal.")
            return .zero
        }
        let rendered = try #require(gpu.render(input, source: input.bounds, output: output,
                                               mapping: ImageMapping(CGAffineTransform(scaleX: 2, y: 2)),
                                               interpolation: .bicubic, area: false,
                                               repair: repair))
        #expect(rendered == PixelBuffer(width: 4, height: 4, fill: selectionRed))
    }
}
