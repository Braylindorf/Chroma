import ChromaCore
import CoreGraphics
import MetalKit
import QuartzCore
import Testing
@testable import ChromaRender

func drawCanvas(_ frame: CanvasFrame, viewport: Viewport, viewSize: CGSize, drawableSize: IntSize,
                        grid: Bool = false, phase: Double = 0) throws -> PixelBuffer {
    let context = MetalContext.shared
    let output = try context.makeTexture(width: drawableSize.width, height: drawableSize.height)
    let pass = MTLRenderPassDescriptor()
    pass.colorAttachments[0].texture = output
    pass.colorAttachments[0].loadAction = .dontCare
    pass.colorAttachments[0].storeAction = .store
    let command = try context.makeFrameCommand(label: "Chroma canvas test")
    try #require(encodeCanvasFrame(frame, into: pass, command: command, viewport: viewport, viewSize: viewSize,
                                   drawableSize: drawableSize, pasteboard: RGBA(white: 0.16).premultiplied, displaysGrid: grid))
    var ants: (geometry: CanvasAntsGeometry, texture: any MTLTexture)?
    if let edges = frame.edges, let pipeline = frame.antsPipeline,
       let geometry = CanvasAntsGeometry(edges: edges, viewport: viewport, viewSize: viewSize, drawableSize: drawableSize) {
        let texture = try context.makeTexture(width: geometry.pixels.width, height: geometry.pixels.height,
                                              format: .bgra8Unorm, usage: .renderTarget)
        try #require(encodeCanvasAnts(edges, into: canvasAntsPass(texture), command: command,
                                     pipeline: pipeline, geometry: geometry, viewport: viewport, viewSize: viewSize,
                                     drawableSize: drawableSize, documentSize: frame.documentSize, phase: phase))
        ants = (geometry, texture)
    }
    try command.complete()
    var pixels = context.readback(output)
    if let ants {
        let rect = ants.geometry.pixels
        var ink = [UInt8](repeating: 0, count: rect.area * 4)
        ants.texture.getBytes(&ink, bytesPerRow: rect.width * 4, from: MTLRegionMake2D(0, 0, rect.width, rect.height),
                              mipmapLevel: 0)
        for y in 0..<rect.height {
            for x in 0..<rect.width {
                let index = (y * rect.width + x) * 4
                let alpha = Float(ink[index + 3]) / 255
                let gray = Float(ink[index]) / 255
                let px = rect.x + x, py = rect.y + y
                pixels.setPixel(px, py, SIMD4(gray, gray, gray, alpha) + (1 - alpha) * pixels.pixel(px, py))
            }
        }
    }
    return pixels
}

@Test func canvasRotationRetinaNearestAndPixelGrid() throws {
    let documentSize = IntSize(width: 2, height: 3)
    var pixels = PixelBuffer(size: documentSize)
    for y in 0..<3 {
        for x in 0..<2 {
            pixels.setPixel(x, y, RGBA(r: Float(x), g: Float(y) / 2, b: 0.2).premultiplied)
        }
    }
    let document = Document(size: documentSize, layers: [Layer.pixels("Pattern", buffer: pixels)])
    let preparer = CanvasPreparation(compositor: Compositor())
    let frame = try #require(try preparer.prepare(document, dirty: nil, selection: nil, pixelFormat: .rgba16Float))
    let viewport = Viewport(zoom: 8, center: CGPoint(x: 0.5, y: 1.5), rotation: .pi / 2)
    let view = CGSize(width: 40, height: 37)
    let drawable = IntSize(width: 80, height: 74)
    let clean = try drawCanvas(frame, viewport: viewport, viewSize: view, drawableSize: drawable)
    let grid = try drawCanvas(frame, viewport: viewport, viewSize: view, drawableSize: drawable, grid: true)
    var gridPixels = 0, imagePixels = 0
    for y in 0..<drawable.height {
        for x in 0..<drawable.width {
            let p = CGPoint(x: (CGFloat(x) + 0.5) / 2, y: (CGFloat(y) + 0.5) / 2)
            let d = viewport.viewToDocument(p, viewSize: view)
            guard document.bounds.contains(d.intPoint) else { continue }
            let expected = pixels.pixel(d.intPoint.x, d.intPoint.y)
            expectPixel(clean.pixel(x, y), expected)
            if grid.pixel(x, y).z < expected.z - 0.01 { gridPixels += 1 }
            imagePixels += 1
        }
    }
    #expect(imagePixels == 2 * 3 * 16 * 16)
    #expect(gridPixels > 0 && gridPixels < imagePixels / 3)
    #expect(clean.pixel(0, 0).x > clean.pixel(15, 36).x)
}

@Test func checkerboardAndMipmappedMinification() throws {
    let size = IntSize(width: 64, height: 64)
    var input = PixelBuffer(size: size)
    for y in 0..<size.height {
        for x in 0..<size.width where (x + y).isMultiple(of: 2) {
            input.setPixel(x, y, RGBA.white.premultiplied)
        }
    }
    let preparer = CanvasPreparation(compositor: Compositor())
    let transparent = Document(size: size, background: nil)
    let clear = try #require(try preparer.prepare(transparent, dirty: nil, selection: nil, pixelFormat: .rgba16Float))
    let control = try drawCanvas(clear, viewport: Viewport(zoom: 1, center: CGPoint(x: 32, y: 32)),
                             viewSize: size.cgSize, drawableSize: IntSize(width: 128, height: 128))
    #expect(control.pixel(0, 0) == control.pixel(15, 0))
    #expect(control.pixel(15, 0) != control.pixel(16, 0))

    let layers = [Layer(name: "Black", content: .solidColor(.black)), Layer.pixels("Pattern", buffer: input)]
    let image = try #require(try preparer.prepare(Document(size: size, layers: layers), dirty: nil, selection: nil,
                                              pixelFormat: .rgba16Float))
    let small = IntSize(width: 16, height: 16)
    let reduced = try drawCanvas(image, viewport: Viewport(zoom: 0.25, center: CGPoint(x: 32, y: 32)),
                                 viewSize: small.cgSize, drawableSize: small)
    for y in 0..<16 {
        for x in 0..<16 { expectPixel(reduced.pixel(x, y), SIMD4(0.5, 0.5, 0.5, 1)) }
    }
}

@Test func fractionalRetinaZoomBlendsOnlyPixelsCrossingATexelEdge() throws {
    let size = IntSize(width: 4, height: 2)
    var pixels = PixelBuffer(width: size.width, height: size.height, fill: .black)
    for y in 0..<size.height {
        for x in 2..<size.width { pixels.setPixel(x, y, RGBA.white.premultiplied) }
    }
    let document = Document(size: size, layers: [Layer.pixels("Edge", buffer: pixels)])
    let frame = try #require(try CanvasPreparation(compositor: Compositor())
        .prepare(document, dirty: nil, selection: nil, pixelFormat: .rgba16Float))
    let view = CGSize(width: 6, height: 4)
    let drawable = IntSize(width: 12, height: 8)
    // At 70% on a 2× display, put the black-to-white edge at x = 6.2 device pixels.
    let viewport = Viewport(zoom: 0.7, center: CGPoint(x: 2 - 0.2 / 1.4, y: 1))
    let result = try drawCanvas(frame, viewport: viewport, viewSize: view, drawableSize: drawable)
    expectPixel(result.pixel(5, 3), SIMD4(0, 0, 0, 1))
    #expect(abs(result.pixel(6, 3).x - 0.8) < 0.002)
    expectPixel(result.pixel(7, 3), SIMD4(1, 1, 1, 1))
}

@Test func seventyPercentUsesFullDetailOnAStandardDisplay() {
    let canvas = IntRect(x: 0, y: 0, width: 1500, height: 500)
    let view = CGSize(width: 1100, height: 640)
    let viewport = Viewport(zoom: 0.7, center: CGPoint(x: 750, y: 250))
    let target = CanvasTarget.covering(canvas, viewport: viewport, viewSize: view, drawableSize: view)
    #expect(target.grid == .full)
}

@Test func actualPixelsOnRetinaPreservesTexelsAfterAFractionalPan() throws {
    let size = IntSize(width: 8, height: 4)
    var pixels = PixelBuffer(width: size.width, height: size.height, fill: .black)
    for y in 0..<size.height {
        for x in 0..<size.width where x.isMultiple(of: 2) { pixels.setPixel(x, y, RGBA.white.premultiplied) }
    }
    let document = Document(size: size, layers: [Layer.pixels("Stripes", buffer: pixels)])
    let frame = try #require(try CanvasPreparation(compositor: Compositor())
        .prepare(document, dirty: nil, selection: nil, pixelFormat: .rgba16Float))
    let viewport = Viewport(zoom: 0.5, center: CGPoint(x: 3.75, y: 2))
    let result = try drawCanvas(frame, viewport: viewport, viewSize: CGSize(width: 4, height: 2), drawableSize: size)
    for x in 0..<size.width {
        expectPixel(result.pixel(x, 1), pixels.pixel(x, 1))
    }
}

@Test func selectionThresholdCacheAndDashPhase() throws {
    let size = IntSize(width: 4, height: 3)
    let document = Document(size: size, layers: [Layer(name: "Fill", content: .solidColor(RGBA(white: 0.5)))])
    var buffer = GrayBuffer(size: size)
    buffer[0, 1] = 127
    buffer[1, 1] = 128
    var selection = Selection(mask: buffer)
    let preparer = CanvasPreparation(compositor: Compositor())
    let frame = try #require(try preparer.prepare(document, dirty: nil, selection: selection, pixelFormat: .rgba16Float))
    let next = try #require(try preparer.prepare(document, dirty: nil, selection: selection, pixelFormat: .rgba16Float))
    let edges = try #require(frame.edges)
    let sameEdges = try #require(next.edges)
    #expect(edges.texture === sameEdges.texture)
    let viewport = Viewport(zoom: 8, center: CGPoint(x: 2, y: 1.5))
    let screen = IntSize(width: 32, height: 24)
    let before = try drawCanvas(frame, viewport: viewport, viewSize: screen.cgSize, drawableSize: screen)
    let after = try drawCanvas(frame, viewport: viewport, viewSize: screen.cgSize, drawableSize: screen, phase: 4)
    expectPixel(before.pixel(7, 10), SIMD4(0.5, 0.5, 0.5, 1))
    expectPixel(after.pixel(7, 10), before.pixel(7, 10))
    expectPixel(before.pixel(8, 10), SIMD4(13.0 / 255, 13.0 / 255, 13.0 / 255, 1))
    expectPixel(after.pixel(8, 10), SIMD4(247.0 / 255, 247.0 / 255, 247.0 / 255, 1))
    selection.modifyMask { $0[0, 1] = 255 }
    let updated = try #require(try preparer.prepare(document, dirty: nil, selection: selection, pixelFormat: .rgba16Float))
    let newEdges = try #require(updated.edges)
    #expect(newEdges.texture !== edges.texture)
}

@MainActor @Test func canvasTagsTheDrawableAndDefaultsToOnDemandDrawing() throws {
    let view = MTKView(frame: .zero, device: MetalContext.shared.device)
    let renderer = CanvasRenderer(view: view)
    let layer = try #require(view.layer as? CAMetalLayer)
    let document = Document(size: IntSize(width: 2, height: 2), colorProfile: .displayP3)
    renderer.document = document
    #expect(layer.colorspace == document.colorSpace)
    renderer.setColorSpace(ColorProfile.adobeRGB.cgColorSpace)
    #expect(layer.colorspace == ColorProfile.adobeRGB.cgColorSpace)
    #expect(layer.maximumDrawableCount == 2)
    #expect(view.isPaused)
    #expect(!view.enableSetNeedsDisplay)
}
