import ChromaCore
import CoreGraphics
import Metal
import simd
import Testing
@testable import ChromaRender

@Suite struct VectorMaskTests {
    private static let configurations: [(ColorMode, BitDepth)] = [ColorMode.rgb, .grayscale, .lab]
        .flatMap { mode in mode.supportedDepths.map { (mode, $0) } }

    @Test(arguments: ["legacy", "metal4"], configurations)
    func clipsGroupWithPixelMask(backend: String, configuration: (ColorMode, BitDepth)) throws {
        let (mode, depth) = configuration
        let context = try MetalContext(frameBackend: backend)
        if backend == "metal4" { try #require(context.metal4Frames != nil) }
        let size = IntSize(width: 8, height: 4)
        var document = Document(size: size, background: .clear)
        document.convertColorMode(to: mode, depth: depth)
        let fill = Layer(name: "Fill", content: .solidColor(.white))
        var group = Layer.group("Group", children: [fill])
        group.mask = LayerMask(size: size, fill: 128)
        let vector: VectorMask = try #require(VectorMask(path: VectorPath(name: "Rectangle", subpaths: [
            Subpath(anchors: [CGPoint(x: 1.25, y: -1), CGPoint(x: 6, y: -1),
                              CGPoint(x: 6, y: 5), CGPoint(x: 1.25, y: 5)].map { PathAnchor($0) },
                    isClosed: true)
        ])))
        group.vectorMask = vector
        document.layers = [group]
        let compositor = Compositor(context: context)
        let cpu = CPUComposite(document)
        let pixels = try display(document, compositor: compositor)
        for (x, coverage) in [Float(0), 0.75, 1, 1, 1, 1, 0, 0].enumerated() {
            let expected = coverage * 128 / 255
            #expect(abs(pixels.pixel(x, 2).w - expected) < 0.012)
            #expect(abs(cpu.pixel(at: IntPoint(x: x, y: 2)).w - expected) < 0.012)
        }
    }

    @Test(arguments: ["legacy", "metal4"])
    func viewportUpdatesClippingBaseAndAdjustment(backend: String) throws {
        let context = try MetalContext(frameBackend: backend)
        let size = IntSize(width: 12, height: 6)
        let baseMask = try mask(in: CGRect(x: 3, y: 0, width: 5, height: 6))
        var base = Layer(name: "Base", content: .solidColor(.white))
        base.vectorMask = baseMask
        var clip = Layer(name: "Clip", content: .solidColor(RGBA(r: 1, g: 0, b: 0)))
        clip.isClippingMask = true
        var adjustment = Layer(name: "Invert", content: .adjustment(.invert))
        adjustment.vectorMask = try mask(in: CGRect(x: 5, y: 0, width: 3, height: 6))
        var document = Document(size: size, layers: [base, clip, adjustment])
        let compositor = Compositor(context: context)
        func check(_ expected: [SIMD4<Float>]) throws {
            let pixels = try display(document, compositor: compositor)
            let cpu = CPUComposite(document)
            for (point, value) in zip([2, 3, 6, 9], expected) {
                #expect(pixels.pixel(point, 2) == value)
                #expect(cpu.pixel(at: IntPoint(x: point, y: 2)) == value)
            }
        }
        let red: SIMD4<Float> = SIMD4(1, 0, 0, 1), cyan: SIMD4<Float> = SIMD4(0, 1, 1, 1)
        try check([.zero, red, cyan, .zero])
        try document.setVectorMaskEnabled(false, for: base.id)
        try check([red, red, cyan, red])
        try document.setVectorMask(try #require(baseMask.applying(CGAffineTransform(translationX: 3, y: 0))), for: base.id)
        try check([.zero, .zero, cyan, red])
    }

    @Test(arguments: ["legacy", "metal4"])
    func stylesUseTheSameCoverageAsAPixelMask(backend: String) throws {
        let context = try MetalContext(frameBackend: backend)
        let size = IntSize(width: 32, height: 24)
        let rect = IntRect(x: 7, y: 5, width: 13, height: 12)
        var layer = Layer.pixels("Paint", buffer: PixelBuffer(width: 19, height: 16, fill: .white),
                                 at: IntPoint(x: 3, y: 3))
        var stroke = StrokeEffect()
        stroke.size = 3
        stroke.position = .inside
        stroke.color = .black
        layer.style = LayerStyle()
        layer.style?.stroke = stroke
        layer.vectorMask = try mask(in: rect.cgRect)
        let vector = Document(size: size, layers: [layer])
        layer.vectorMask = nil
        layer.mask = LayerMask(size: rect.size, fill: 255, origin: rect.origin)
        layer.mask?.defaultValue = 0
        let raster = Document(size: size, layers: [layer])
        let first = try display(vector, compositor: Compositor(context: context))
        let second = try display(raster, compositor: Compositor(context: context))
        #expect(first.data == second.data)
    }

    @Test(arguments: ["legacy", "metal4"], CMYKFormat.allCases)
    func nativeInksUseVectorCoverage(backend: String, format: CMYKFormat) throws {
        let context = try MetalContext(frameBackend: backend)
        let size = IntSize(width: 12, height: 8)
        let inks = CMYKSample(ink: SIMD4(format.maximum, 0, 0, 0), alpha: format.maximum)
        var document = Document(size: size, inkFormat: format, profile: try .generic(), background: inks)
        let id = try #require(document.activeLayerID)
        try document.setVectorMask(try mask(in: CGRect(x: 2, y: 1, width: 6, height: 6)), for: id)
        let compositor = Compositor(context: context)
        let result = context.readback(try compositor.render(document))
        let inside = IntPoint(x: 4, y: 4)
        #expect(result.pixel(inside.x, inside.y).w == 1)
        #expect(result.pixel(1, 4).w == 0)
        #expect(document.mergedInks(at: inside).quantized(to: format) == inks)
        #expect(document.mergedInkRow(at: IntPoint(x: 0, y: 4), width: size.width)[1].alpha == 0)
    }

    @Test(arguments: ["legacy", "metal4"])
    func freeTransformPreviewCombinesBothLinkedMasks(backend: String) throws {
        let context = try MetalContext(frameBackend: backend)
        let size = IntSize(width: 20, height: 16)
        var layer = Layer.pixels("Paint", buffer: PixelBuffer(width: 12, height: 8, fill: .white))
        let raster = try #require(layer.raster)
        let bounds = IntRect(x: 0, y: 0, width: 12, height: 8)
        let pixel = IntRect(x: 3, y: 1, width: 6, height: 6)
        layer.mask = LayerMask(size: pixel.size, fill: 153, origin: pixel.origin)
        layer.mask?.defaultValue = 0
        layer.vectorMask = try mask(in: CGRect(x: 1, y: 2, width: 6, height: 4))
        let document = Document(size: size, layers: [layer])
        let delta = IntPoint(x: 4, y: 3)
        let moved = bounds.offset(by: delta)
        let quad = [CGPoint(x: moved.minX, y: moved.minY), CGPoint(x: moved.maxX, y: moved.minY),
                    CGPoint(x: moved.maxX, y: moved.maxY), CGPoint(x: moved.minX, y: moved.maxY)]
        let inverse = simd_double3x3(SIMD3(1, 0, 0), SIMD3(0, 1, 0), SIMD3(-4, -3, 1))
        let source = TransformPreview.Source(layerID: layer.id, raster: raster, bounds: bounds,
                                             remainder: nil, selection: nil, linkedMaskBounds: pixel)
        let preview = TransformPreview(source: source, quad: quad, inverse: inverse, bounds: moved,
                                       linkedMaskBounds: pixel.offset(by: delta), nearest: true, isIdentity: false)
        let result = try display(document, compositor: Compositor(context: context), transform: preview)
        #expect(abs(result.pixel(8, 7).w - 0.6) < 0.005)
        #expect(result.pixel(6, 7).w == 0)
        #expect(result.pixel(11, 7).w == 0)
        #expect(result.pixel(4, 4).w == 0)
    }

    private func mask(in rect: CGRect) throws -> VectorMask {
        let points = [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
                      CGPoint(x: rect.maxX, y: rect.maxY), CGPoint(x: rect.minX, y: rect.maxY)]
        return try #require(VectorMask(path: VectorPath(name: "Clip", subpaths: [
            Subpath(anchors: points.map { PathAnchor($0) }, isClosed: true)
        ])))
    }

    private func display(_ document: Document, compositor: Compositor, transform: TransformPreview? = nil) throws -> PixelBuffer {
        let context = compositor.context
        let target = CanvasTarget(rect: document.bounds, grid: .full)
        let texture = try compositor.renderForDisplay(document, dirty: .zero, target: target, transform: transform)
        let destination = try context.makeTexture(width: texture.width, height: texture.height, format: texture.pixelFormat)
        let command = try context.makeFrameCommand(label: "Vector mask display readback")
        try ViewportComposite.copy(document.bounds, from: CompositePlane(texture: texture, origin: .zero),
                                   to: CompositePlane(texture: destination, origin: .zero), command: command)
        try command.complete()
        return context.readback(destination)
    }
}
