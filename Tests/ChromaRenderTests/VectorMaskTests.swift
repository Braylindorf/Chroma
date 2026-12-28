import ChromaCore
import CoreGraphics
import Foundation
import Metal
import simd
import Testing
@testable import ChromaRender

@Suite struct VectorMaskTests {
    private static let configurations: [(ColorMode, BitDepth)] = [ColorMode.rgb, .grayscale, .lab]
        .flatMap { mode in mode.supportedDepths.map { (mode, $0) } }

    @Test(arguments: frameBackends, configurations)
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

    @Test(arguments: frameBackends, [BitDepth.eight, .sixteen, .thirtyTwo])
    func userMaskRepeatsOnlyTheEdgesOnTheCanvas(backend: String, depth: BitDepth) throws {
        let size = IntSize(width: 125, height: 91)
        var layer = Layer(name: "Fill", content: .solidColor(.white))
        var mask = LayerMask(size: IntSize(width: 80, height: 91), fill: 0)
        mask.defaultValue = 255
        mask.featherCanvas = size
        mask.adjustments = MaskAdjustments(feather: 42)
        layer.mask = mask
        var document = Document(size: size, layers: [layer])
        document.convertColorMode(to: .rgb, depth: depth)
        let compositor = Compositor(context: try MetalContext(frameBackend: backend))
        let image = try display(document, compositor: compositor)
        #expect(image.pixel(0, 0).w == 0)
        #expect(image.pixel(0, 90).w == 0)
        #expect(image.pixel(79, 0).w > 0.4)
        #expect(image.pixel(79, 0).w == image.pixel(79, 45).w)
        #expect(image.pixel(79, 0).w == image.pixel(79, 90).w)
    }

    @Test(arguments: frameBackends, configurations)
    func featherAcrossStoredEdgesAndDisplayChunks(backend: String, configuration: (ColorMode, BitDepth)) throws {
        let (mode, depth) = configuration
        let context = try MetalContext(frameBackend: backend)
        let size = IntSize(width: 530, height: 17)
        let origin = IntPoint(x: 512, y: 2)
        var layer = Layer(name: "Subject", content: .solidColor(.white))
        var mask = LayerMask(size: IntSize(width: 12, height: 12), fill: 0, origin: origin)
        mask.buffer.data = [UInt8](repeating: 255, count: mask.size.area)
        mask.adjustments = MaskAdjustments(density: 0.75, feather: 3)
        layer.mask = mask
        var document = Document(size: size, layers: [layer])
        document.convertColorMode(to: mode, depth: depth)
        let compositor = Compositor(context: context)
        let image = try display(document, compositor: compositor)
        let cpu = CPUComposite(document)
        // A 3 px feather is three 3×3 box passes. At this row the vertical sums are full.
        let weights = [1, 3, 6, 7, 6, 3, 1]
        func expected(_ x: Int) -> Float {
            let sum = zip(-3...3, weights).reduce(0) { sum, entry in
                (512..<524).contains(x + entry.0) ? sum + entry.1 : sum
            }
            return 0.25 + 0.75 * Float(sum) / 27
        }
        for x in 508...527 {
            #expect(abs(image.pixel(x, 8).w - expected(x)) < 0.005, "GPU at \(x)")
            #expect(abs(cpu.pixel(at: IntPoint(x: x, y: 8)).w - expected(x)) < 0.005, "CPU at \(x)")
        }
        let coarse = try display(document, compositor: compositor, grid: DisplayGrid(factor: 2))
        for x in 254...263 {
            #expect(abs(coarse.pixel(x, 4).w - (expected(x * 2) + expected(x * 2 + 1)) / 2) < 0.006)
        }

        // Simulate publication of one painted sample, with the same damage provenance as the brush.
        let point = IntPoint(x: 512, y: 8)
        document.updateLayer(layer.id) { layer in
            guard var edited = layer.mask else { return }
            if edited.is16Bit { edited.wordBuffer?.data[6 * 12] = 0 }
            else { edited.buffer[0, 6] = 0 }
            edited.touch(paintRect: IntRect(origin: point, size: IntSize(width: 1, height: 1)))
            layer.mask = edited
        }
        let incremental = try display(document, compositor: compositor, grid: DisplayGrid(factor: 2))
        let fresh = try display(document, compositor: Compositor(context: context), grid: DisplayGrid(factor: 2))
        for x in 253...264 { #expect(incremental.pixel(x, 4) == fresh.pixel(x, 4)) }
        #expect(incremental.pixel(256, 4).w < coarse.pixel(256, 4).w)
    }

    @Test(arguments: frameBackends)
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

    @Test(arguments: frameBackends)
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

    @Test(arguments: frameBackends, [BitDepth.eight, .sixteen, .thirtyTwo])
    func styledMaskCutoutMatchesTransparentPixels(backend: String, depth: BitDepth) throws {
        let context = try MetalContext(frameBackend: backend)
        if backend == "metal4" { try #require(context.metal4Frames != nil) }
        let size = IntSize(width: 64, height: 48)
        let cutout = IntRect(x: 16, y: 12, width: 24, height: 24)
        var pixel = LayerMask(size: cutout.size, fill: 255, origin: cutout.origin)
        pixel.defaultValue = 0
        let vector = try mask(in: cutout.cgRect)
        let raw = PixelBuffer(width: size.width, height: size.height, fill: .white)
        let baked = PixelBuffer(width: cutout.width, height: cutout.height, fill: .white)
        let effects: [(String, (inout LayerStyle) -> Void)] = [
            ("Drop Shadow", { $0.dropShadow = DropShadowEffect() }),
            ("Inner Shadow", { $0.innerShadow = InnerShadowEffect() }),
            ("Outer Glow", { $0.outerGlow = OuterGlowEffect() }),
            ("Inner Glow", { $0.innerGlow = InnerGlowEffect() }),
            ("Bevel & Emboss", { $0.bevelEmboss = BevelEmbossEffect() }),
            ("Satin", { $0.satin = SatinEffect() }),
            ("Color Overlay", { $0.colorOverlay = ColorOverlayEffect() }),
            ("Gradient Overlay", { $0.gradientOverlay = GradientOverlayEffect() }),
            ("Pattern Overlay", { $0.patternOverlay = PatternOverlayEffect(pattern:
                Pattern(name: "Red", width: 1, height: 1, rgba8: Data([255, 0, 0, 255]))) }),
            ("Stroke", { $0.stroke = StrokeEffect() })
        ]
        let compositor = Compositor(context: context)
        for (name, effect) in effects {
            var style = LayerStyle()
            effect(&style)
            var layer = Layer.pixels("Subject", buffer: raw)
            layer.style = style
            var clipped = layer
            clipped.content = .pixels(RasterContent(buffer: baked, at: cutout.origin))
            var expected = Document(size: size, layers: [clipped])
            expected.convertColorMode(to: .rgb, depth: depth)
            for vectorOnly in [false, true] {
                layer.mask = vectorOnly ? nil : pixel
                layer.vectorMask = vectorOnly ? vector : nil
                var document = Document(size: size, layers: [layer])
                document.convertColorMode(to: .rgb, depth: depth)
                for grid in [DisplayGrid.full, .init(factor: 2)] {
                    let first = try display(document, compositor: compositor, grid: grid)
                    let reference = try display(expected, compositor: compositor, grid: grid)
                    let peakError = zip(first.data, reference.data).map { abs(Float($0) - Float($1)) }.max() ?? 0
                    #expect(peakError < 0.006, "\(name), vector \(vectorOnly), grid \(grid.factor)")
                }
            }
        }
    }

    @Test(arguments: frameBackends)
    func maskEffectFlagsPartitionCoverageIndependently(backend: String) throws {
        let context = try MetalContext(frameBackend: backend)
        let size = IntSize(width: 32, height: 24)
        var layer = Layer(name: "Fill", content: .solidColor(.white))
        layer.fillOpacity = 0
        layer.mask = LayerMask(size: IntSize(width: 12, height: 24), fill: 255, origin: IntPoint(x: 8, y: 0))
        layer.mask?.defaultValue = 0
        layer.vectorMask = try mask(in: CGRect(x: 0, y: 0, width: 16, height: 24))
        var shadow = DropShadowEffect()
        shadow.size = 0
        shadow.distance = 6
        shadow.useGlobalLight = false
        shadow.angle = 180
        shadow.layerKnocksOut = false
        shadow.opacity = 1
        layer.style = LayerStyle()
        layer.style?.dropShadow = shadow
        let cases: [(Bool, Bool, [Float])] = [
            (false, false, [0, 1, 1, 1]),
            (true, false, [1, 1, 1, 0]),
            (false, true, [0, 1, 0, 0]),
            (true, true, [1, 1, 0, 0])
        ]
        let compositor = Compositor(context: context)
        for (pixelHides, vectorHides, alpha) in cases {
            layer.layerMaskHidesEffects = pixelHides
            layer.vectorMaskHidesEffects = vectorHides
            let result = try display(Document(size: size, layers: [layer]), compositor: compositor)
            for (x, expected) in zip([11, 14, 17, 21], alpha) {
                #expect(abs(result.pixel(x, 12).w - expected) < 0.006)
            }
        }
    }

    @Test(arguments: frameBackends)
    func adjustedMasksShapeEffectsBeforeLayerOpacity(backend: String) throws {
        let context = try MetalContext(frameBackend: backend)
        let compositor = Compositor(context: context)
        let size = IntSize(width: 64, height: 48)
        for vectorOnly in [false, true] {
            var layer = Layer(name: "Fill", content: .solidColor(.white))
            let rect = IntRect(x: 16, y: 12, width: 24, height: 24)
            let settings = MaskAdjustments(density: 0.65, feather: 3)
            if vectorOnly {
                layer.vectorMask = try mask(in: rect.cgRect)
                layer.vectorMask?.adjustments = settings
            } else {
                layer.mask = LayerMask(size: rect.size, fill: 255, origin: rect.origin)
                layer.mask?.defaultValue = 0
                layer.mask?.adjustments = settings
            }
            let pixels = try display(Document(size: size, layers: [layer]), compositor: compositor)
            var baked = layer
            baked.mask = nil
            baked.vectorMask = nil
            baked.content = .pixels(RasterContent(buffer: pixels))
            var style = LayerStyle()
            style.dropShadow = DropShadowEffect()
            style.outerGlow = OuterGlowEffect()
            layer.style = style
            baked.style = style
            layer.opacity = 0.75
            baked.opacity = layer.opacity
            let masked = try display(Document(size: size, layers: [layer]), compositor: compositor)
            let expected = try display(Document(size: size, layers: [baked]), compositor: compositor)
            let peakError = zip(masked.data, expected.data).map { abs(Float($0) - Float($1)) }.max() ?? 0
            #expect(peakError < 0.006)
        }
    }

    @Test(arguments: frameBackends, CMYKFormat.allCases)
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

    @Test(arguments: frameBackends)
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

    enum LinkedMask: CaseIterable { case layer, vector, layerWithCutout }

    /// A gradient fill aligned with its layer spans its masks, so it looks the same while they are dragged as once they land.
    @Test(arguments: LinkedMask.allCases) func aGradientFillFollowsItsMasksDuringATransform(masks: LinkedMask) throws {
        let context = try MetalContext(frameBackend: "legacy")
        let size = IntSize(width: 48, height: 24), delta = IntPoint(x: 15, y: 4)
        let pixel = IntRect(x: 4, y: 3, width: 14, height: 12)
        var layer = Layer(name: "Gradient Fill", content: .gradientFill(GradientFill(angle: 0)))
        if masks != .vector {
            layer.mask = LayerMask(size: pixel.size, fill: 255, origin: pixel.origin)
            layer.mask?.defaultValue = 0
        }
        if masks == .vector { layer.vectorMask = try mask(in: pixel.cgRect) }
        if masks == .layerWithCutout { layer.vectorMask = try mask(in: CGRect(x: 8, y: 6, width: 4, height: 4), operation: .subtract) }
        let move = CGAffineTransform(translationX: CGFloat(delta.x), y: CGFloat(delta.y))
        var landed = layer
        landed.mask?.origin = pixel.origin + delta
        landed.vectorMask = layer.vectorMask?.applying(move)

        let hasLayerMask = masks != .vector
        let source = TransformPreview.Source(layerID: layer.id, raster: RasterContent(format: .rgba8), bounds: .zero, remainder: nil,
                                             selection: nil, linkedMaskBounds: hasLayerMask ? pixel : nil)
        let moved = pixel.offset(by: delta).cgRect
        let quad = [CGPoint(x: moved.minX, y: moved.minY), CGPoint(x: moved.maxX, y: moved.minY),
                    CGPoint(x: moved.maxX, y: moved.maxY), CGPoint(x: moved.minX, y: moved.maxY)]
        let inverse = simd_double3x3(SIMD3(1, 0, 0), SIMD3(0, 1, 0), SIMD3(Double(-delta.x), Double(-delta.y), 1))
        let preview = TransformPreview(source: source, quad: quad, inverse: inverse, bounds: .zero,
                                       linkedMaskBounds: hasLayerMask ? pixel.offset(by: delta) : nil, nearest: true, isIdentity: false)
        let dragged = try display(Document(size: size, layers: [layer]), compositor: Compositor(context: context), transform: preview)
        let placed = try display(Document(size: size, layers: [landed]), compositor: Compositor(context: context))
        #expect(placed.pixel(20, 8).w == 1 && placed.pixel(6, 8).w == 0)
        #expect(placed.pixel(24, 11).w == (masks == .layerWithCutout ? 0 : 1))
        var worst: Float = 0
        for y in 0..<size.height {
            for x in 0..<size.width {
                let difference = dragged.pixel(x, y) - placed.pixel(x, y)
                worst = max(worst, max(abs(difference.x), abs(difference.w)))
            }
        }
        #expect(worst < 0.005)
    }

    /// The same outline can switch from showing its inside to hiding it, which changes everything around it.
    @Test func turningAMaskInsideOutRedrawsItsSurroundings() throws {
        let context = try MetalContext(frameBackend: "legacy")
        let live = Compositor(context: context)
        let rect = CGRect(x: 4, y: 3, width: 14, height: 10)
        var layer = Layer(name: "Ink", content: .solidColor(.white))
        layer.vectorMask = try mask(in: rect)
        var document = Document(size: IntSize(width: Tile.size * 3, height: 24), layers: [layer])
        #expect(try display(document, compositor: live).pixel(Tile.size + 6, 5).w == 0)
        try document.setVectorMask(try mask(in: rect, operation: .subtract), for: layer.id)
        let after = try display(document, compositor: live)
        #expect(after.pixel(Tile.size + 6, 5).w == 1 && after.pixel(6, 5).w == 0)
    }

    @Test func movingVectorMaskInvalidatesTheLiveDisplay() throws {
        let context = try MetalContext(frameBackend: "legacy")
        let live = Compositor(context: context)
        let size = IntSize(width: Tile.size * 3, height: 24)
        var base = Layer(name: "Ink", content: .solidColor(.white))
        base.vectorMask = try mask(in: CGRect(x: 4, y: 3, width: 14, height: 10))
        var top = Layer(name: "Top", content: .solidColor(.clear))
        var document = Document(size: size, layers: [base, top])
        let before = try display(document, compositor: live)
        #expect(before.pixel(6, 5).w == 1)
        let next = try mask(in: CGRect(x: Tile.size + 4, y: 3, width: 14, height: 10))
        try document.setVectorMask(next, for: base.id)
        let after = try display(document, compositor: live)
        let fresh = try display(document, compositor: Compositor(context: context))
        #expect(after.pixel(6, 5).w == 0)
        #expect(after.pixel(Tile.size + 6, 5).w == 1)
        #expect(after.data == fresh.data)
        // Move the split above the edited mask again so the old lower checkpoint is considered.
        top.opacity = 0.5
        document.updateLayer(top.id) { $0.opacity = top.opacity }
        let revisited = try display(document, compositor: live)
        #expect(revisited.data == fresh.data)
    }

    @Test func styledGroupRebuildsItsChildVectorCoverage() throws {
        let context = try MetalContext(frameBackend: "legacy")
        let live = Compositor(context: context)
        let size = IntSize(width: 80, height: 32)
        var child = Layer.pixels("Child", buffer: PixelBuffer(width: 80, height: 32, fill: .white))
        child.vectorMask = try mask(in: CGRect(x: 8, y: 4, width: 12, height: 16))
        var group = Layer.group("Group", children: [child])
        group.blendMode = .normal
        var stroke = StrokeEffect()
        stroke.size = 2
        stroke.position = .inside
        group.style = LayerStyle()
        group.style?.stroke = stroke
        var document = Document(size: size, layers: [group])
        #expect(try display(document, compositor: live).pixel(10, 8).w == 1)
        try document.setVectorMask(try mask(in: CGRect(x: 35, y: 4, width: 12, height: 16)), for: child.id)
        let after = try display(document, compositor: live)
        #expect(after.pixel(10, 8).w == 0)
        #expect(after.pixel(40, 8).w == 1)
        #expect(after.data == (try display(document, compositor: Compositor(context: context))).data)
    }

    @Test func nativeInkVectorMaskSeparatesSharedTilesAndInvalidatesEdits() throws {
        let context = try MetalContext(frameBackend: "legacy")
        let live = Compositor(context: context)
        let side = Tile.size
        let format = CMYKFormat.cmyk8
        let size = IntSize(width: side * 2, height: side)
        var document = Document(size: size, inkFormat: format, profile: try .generic(), background: .black(format))
        let id = try #require(document.activeLayerID)
        let first = try #require(document.activeLayer?.inkRaster?.tiles[TileCoord(x: 0, y: 0)])
        document.updateLayer(id) { $0.withInks { $0.setTile(first, at: TileCoord(x: 1, y: 0)) } }
        try document.setVectorMask(try mask(in: CGRect(x: 4, y: 4, width: 10, height: 10)), for: id)
        let initial = context.readback(try live.render(document))
        #expect(initial.pixel(6, 6).w == 1)
        #expect(initial.pixel(side + 6, 6).w == 0)
        try document.setVectorMask(try mask(in: CGRect(x: side + 4, y: 4, width: 10, height: 10)), for: id)
        let updated = context.readback(try live.render(document))
        #expect(updated.pixel(6, 6).w == 0)
        #expect(updated.pixel(side + 6, 6).w == 1)
        #expect(updated.data == context.readback(try Compositor(context: context).render(document)).data)
    }

    @Test(arguments: [false, true])
    func reducedVectorCoverageMatchesTheFullResolutionBox(withPixelMask: Bool) throws {
        let context = try MetalContext(frameBackend: "legacy")
        let compositor = Compositor(context: context)
        let size = IntSize(width: 24, height: 12)
        var layer = Layer(name: "Fill", content: .solidColor(.white))
        layer.vectorMask = try mask(in: CGRect(x: 2, y: 0, width: 12, height: 12))
        if withPixelMask {
            layer.mask = LayerMask(size: size)
            for y in 0..<size.height { layer.mask?.buffer[0, y] = 0; layer.mask?.buffer[1, y] = 0 }
        }
        let document = Document(size: size, layers: [layer])
        let full = try display(document, compositor: compositor)
        let reduced = try display(document, compositor: compositor, grid: .init(factor: 4))
        for x in 0..<reduced.width {
            let exact = (0..<4).reduce(Float.zero) { $0 + full.pixel(x * 4 + $1, 5).w } / 4
            #expect(abs(reduced.pixel(x, 1).w - exact) < 0.006, "box at x=\(x)")
        }
    }

    @Test func clippedAdjustmentInputUsesTheUnmaskedBase() throws {
        let context = try MetalContext(frameBackend: "legacy")
        var base = Layer(name: "Base", content: .solidColor(.white))
        base.vectorMask = try mask(in: CGRect(x: 2, y: 2, width: 3, height: 3))
        var adjustment = Layer(name: "Invert", content: .adjustment(.invert))
        adjustment.isClippingMask = true
        let document = Document(size: IntSize(width: 8, height: 8), layers: [base, adjustment])
        let input = try #require(document.inputOfAdjustment(adjustment.id))
        let pixels = try display(input, compositor: Compositor(context: context))
        #expect(pixels.pixel(0, 0) == SIMD4<Float>(repeating: 1))
        #expect(pixels.pixel(3, 3) == SIMD4<Float>(repeating: 1))
    }

    private func mask(in rect: CGRect, operation: PathOperation? = nil) throws -> VectorMask {
        let points = [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
                      CGPoint(x: rect.maxX, y: rect.maxY), CGPoint(x: rect.minX, y: rect.maxY)]
        return try #require(VectorMask(path: VectorPath(name: "Clip", subpaths: [
            Subpath(anchors: points.map { PathAnchor($0) }, isClosed: true, operation: operation)
        ])))
    }

    private func display(_ document: Document, compositor: Compositor, transform: TransformPreview? = nil, grid: DisplayGrid = .full) throws -> PixelBuffer {
        let context = compositor.context
        let target = CanvasTarget(rect: document.bounds, grid: grid)
        let texture = try compositor.renderForDisplay(document, dirty: .zero, target: target, transform: transform)
        let destination = try context.makeTexture(width: texture.width, height: texture.height, format: texture.pixelFormat)
        let command = try context.makeFrameCommand(label: "Vector mask display readback")
        try ViewportComposite.copy(IntRect(x: 0, y: 0, width: texture.width, height: texture.height), from: CompositePlane(texture: texture, origin: .zero),
                                   to: CompositePlane(texture: destination, origin: .zero), command: command)
        try command.complete()
        return context.readback(destination)
    }
}
