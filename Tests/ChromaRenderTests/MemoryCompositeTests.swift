import ChromaCore
import CoreGraphics
import Metal
import Testing
@testable import ChromaRender

@Test func memoryThumbnailMatchesBoxFilteredFlattenAcrossTiles() throws {
    let size = IntSize(width: 1337, height: 67)
    var pixels = PixelBuffer(size: size)
    for y in 0..<size.height {
        for x in 0..<size.width {
            let alpha = Float((x + y) % 11) / 10
            pixels.setPixel(x, y, SIMD4(Float(x % 17) / 16 * alpha, Float(y % 7) / 6 * alpha, alpha * 0.35, alpha))
        }
    }
    let base = Layer(name: "Base", content: .solidColor(RGBA(white: 0.2, a: 0.5)))
    var paint = Layer.pixels("Pattern", buffer: pixels, at: IntPoint(x: -13, y: 7))
    paint.blendMode = .overlay
    let document = Document(size: size, layers: [base, paint])
    let compositor = Compositor()
    let image = compositor.flatten(document)
    try #require(image.size == size)

    for limit in [113, 1] {
        let preview = try compositor.thumbnail(document, maxDimension: limit)
        try #require(preview.width == limit)
        for y in 0..<preview.height {
            let top = y * size.height / preview.height
            let bottom = (y + 1) * size.height / preview.height
            for x in 0..<preview.width {
                let left = x * size.width / preview.width
                let right = (x + 1) * size.width / preview.width
                var sum = SIMD4<Float>.zero
                for sy in top..<bottom {
                    for sx in left..<right { sum += image.pixel(sx, sy) }
                }
                let expected = sum / Float((right - left) * (bottom - top))
                expectPixel(preview.pixel(x, y), expected, tolerance: 0.001)
            }
        }
    }

    let region = IntRect(x: 1000, y: 5, width: 100, height: 23)
    #expect(try compositor.sample(document, in: region) == image.cropped(to: region))
}

@Test func memoryConcurrentCompositorsShareImmutableUploadsAcrossRevisions() async throws {
    let size = IntSize(width: 512, height: 256)
    let context = MetalContext.shared
    let base = Layer.pixels("Base", buffer: PixelBuffer(width: size.width, height: size.height, fill: .white))
    let original = Document(size: size, layers: [base])
    var edited = original
    let point = IntPoint(x: 256, y: 15)
    edited.updateLayer(base.id) {
        $0.withRaster { $0.write(PixelBuffer(width: 1, height: 1, fill: .black), atDocument: point) }
    }
    let versions = [original, edited]
    let originalTiles = try #require(original.layer(base.id)?.raster?.surface.tiles)
    let first = try #require(originalTiles[TileCoord(x: 0, y: 0)])
    let second = try #require(originalTiles[TileCoord(x: 1, y: 0)])
    #expect(first.version != second.version)
    let firstTexture = try context.layerTextures.texture(for: first, context: context)
    let secondTexture = try context.layerTextures.texture(for: second, context: context)
    #expect(firstTexture === secondTexture)

    try await withThrowingTaskGroup(of: Void.self) { group in
        for index in versions.indices {
            group.addTask {
                let compositor = Compositor(context: context)
                let unrelated = Document(size: size, layers: [Layer(name: "Black", content: .solidColor(.black))])
                for iteration in 0..<8 {
                    let doc = iteration.isMultiple(of: 4) ? unrelated : versions[(index + iteration) % 2]
                    let display = try compositor.render(doc)
                    let probe = IntRect(origin: point, size: IntSize(width: 1, height: 1))
                    let sampled = try compositor.sample(doc, in: probe)
                    // The sample command is queued after the display command.
                    let expected: RGBA = iteration.isMultiple(of: 4) || (index + iteration) % 2 == 1 ? .black : .white
                    #expect(compositor.context.readback(display, rect: probe) == sampled)
                    expectPixel(sampled.pixel(0, 0), expected.premultiplied)
                }
            }
        }
        try await group.waitForAll()
    }
}

@Test func memoryLargeCanvasDisplaysAndFlattensPattern() throws {
    let size = IntSize(width: 20_000, height: 12_000)
    var raster = RasterContent()
    let white = PixelBuffer(width: 256, height: 256, fill: .white)
    let blue = PixelBuffer(width: 256, height: 256, fill: RGBA(r: 0, g: 0, b: 1))
    raster.write(white, atDocument: IntPoint(x: 896, y: 896))
    raster.write(blue, atDocument: IntPoint(x: 16_320, y: 10_240))
    raster.write(white, atDocument: IntPoint(x: 19_744, y: 11_744))
    let document = Document(size: size, layers: [Layer(name: "Pattern", content: .pixels(raster))])
    let compositor = Compositor()
    let worker = CanvasPreparation(compositor: compositor)
    let view = CGSize(width: 1200, height: 800)
    let overview = CanvasTarget.covering(document.bounds, viewport: .fit(size, in: view), viewSize: view, drawableSize: view)
    #expect(overview.rect == document.bounds)
    #expect(overview.size.width <= 2048)
    let fitted = try #require(try worker.prepare(document, dirty: nil, selection: nil, pixelFormat: .rgba16Float, target: overview))
    let detail = CanvasTarget.covering(document.bounds, viewport: Viewport(zoom: 4, center: CGPoint(x: 16_410, y: 10_320)),
                                       viewSize: view, drawableSize: view)
    #expect(detail.rect.minX > 15_000)
    #expect(detail.size == detail.rect.size)
    let close = try #require(try worker.prepare(document, dirty: nil, selection: nil, pixelFormat: .rgba16Float, target: detail))

    func pixel(_ frame: CanvasFrame, at point: IntPoint) throws -> SIMD4<Float> {
        let x = (point.x - frame.target.rect.x) * frame.image.width / frame.target.rect.width
        let y = (point.y - frame.target.rect.y) * frame.image.height / frame.target.rect.height
        let texture = try compositor.context.makeCompositeTexture(IntSize(width: 1, height: 1), storage: .shared)
        // Use the canvas queue, as the renderer does. Heap textures use explicit
        // producer/consumer barriers and a legacy command cannot infer this edge.
        let command = try compositor.context.makeFrameCommand(label: "Large canvas pixel readback")
        let blit = try #require(command.makeBlitCommandEncoder())
        blit.copy(from: frame.image, origin: MTLOrigin(x: x, y: y, z: 0),
                  size: MTLSize(width: 1, height: 1, depth: 1), to: texture, origin: MTLOrigin())
        blit.endEncoding()
        try command.complete()
        return compositor.context.readback(texture).pixel(0, 0)
    }
    expectPixel(try pixel(fitted, at: IntPoint(x: 1024, y: 1024)), RGBA.white.premultiplied)
    expectPixel(try pixel(close, at: IntPoint(x: 16_410, y: 10_320)), SIMD4(0, 0, 1, 1))
    expectPixel(try pixel(close, at: IntPoint(x: 16_570, y: 10_500)), .zero)

    let flat = compositor.flatten(document)
    try #require(flat.size == size)
    for point in [IntPoint(x: 1023, y: 1023), IntPoint(x: 1024, y: 1024), IntPoint(x: 19_999, y: 11_999)] {
        expectPixel(flat.pixel(point.x, point.y), RGBA.white.premultiplied)
    }
    for x in [16_383, 16_384] { expectPixel(flat.pixel(x, 10_241), SIMD4(0, 0, 1, 1)) }
    expectPixel(flat.pixel(1152, 1151), .zero)
    expectPixel(flat.pixel(0, 0), .zero)
}

@Test func memoryScaledDisplayUpdatesOnlyChangedBoxes() throws {
    let size = IntSize(width: 1805, height: 1163)
    let layer = Layer.pixels("Paint", buffer: PixelBuffer(width: 256, height: 256, fill: .white),
                             at: IntPoint(x: 768, y: 512))
    var document = Document(size: size, layers: [layer])
    let compositor = Compositor()
    let preview = IntSize(width: 487, height: 314)
    let before = try compositor.renderForDisplay(document, dirty: nil, region: document.bounds, size: preview)
    document.updateLayer(layer.id) {
        $0.withRaster {
            $0.write(PixelBuffer(width: 19, height: 11, fill: .black), atDocument: IntPoint(x: 1014, y: 755))
        }
    }
    let after = try compositor.renderForDisplay(document, dirty: nil, region: document.bounds, size: preview)
    #expect(before === after)
    let reference = try Compositor().renderForDisplay(document, dirty: nil, region: document.bounds, size: preview)
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: preview.width,
                                                              height: preview.height, mipmapped: true)
    descriptor.storageMode = .shared
    let left = try #require(compositor.context.device.makeTexture(descriptor: descriptor))
    let right = try #require(compositor.context.device.makeTexture(descriptor: descriptor))
    let command = try compositor.makeCompositeCommand()
    let blit = try #require(command.makeBlitCommandEncoder())
    blit.copy(from: after, to: left)
    blit.copy(from: reference, to: right)
    blit.endEncoding()
    try compositor.complete(command)
    let leftMips = try compositor.context.mipViews(of: left)
    let rightMips = try compositor.context.mipViews(of: right)
    for (lhs, rhs) in zip(leftMips, rightMips) {
        #expect(compositor.context.readback(lhs) == compositor.context.readback(rhs))
    }
}
