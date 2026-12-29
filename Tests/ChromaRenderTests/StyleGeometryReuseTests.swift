import ChromaCore
@testable import ChromaRender
import CoreGraphics
import Metal
import simd
import Testing

private enum StyleStack: CaseIterable {
    case layer, group, clippedBase, styledChild
}

@Test(arguments: frameBackends, StyleStack.allCases)
private func styleMasksFollowContentAndSurviveAppearanceEdits(backend: String, stack: StyleStack) throws {
    let context = try MetalContext(frameBackend: backend)
    if backend == "metal4" { try #require(context.metal4Frames != nil) }
    let compositor = Compositor(context: context)
    let viewport = ViewportComposite()
    let pyramid = LayerPyramid()
    let rect = IntRect(x: 8, y: 8, width: 16, height: 12)
    var paint = Layer.pixels("Paint", buffer: PixelBuffer(width: 16, height: 12, fill: RGBA(white: 0.7)), at: rect.origin)
    if stack == .styledChild {
        paint.style = LayerStyle()
        paint.style?.dropShadow = DropShadowEffect()
    }
    let base = Layer.pixels("Base", buffer: PixelBuffer(width: 10, height: 10, fill: RGBA(white: 0.3)), at: rect.origin)
    let group = stack == .group || stack == .styledChild
    var root = group ? Layer.group("Group", children: [base, paint]) : paint
    root.style = LayerStyle()
    root.style?.dropShadow = DropShadowEffect()
    let backdrop = Layer(name: "Backdrop", content: .solidColor(RGBA(white: 0.4)))
    var document = Document(size: IntSize(width: group ? 640 : 48, height: 40), layers: [backdrop, root])
    if stack == .clippedBase {
        var tint = Layer(name: "Tint", content: .solidColor(RGBA(r: 1, g: 0, b: 0, a: 0.5)))
        tint.isClippingMask = true
        document.layers.append(tint)
    }
    let target = CanvasTarget(rect: IntRect(x: 0, y: 0, width: 48, height: 40), grid: .full)
    var previousMask: (any MTLTexture)?
    var previousImage: PixelBuffer?

    func mask(_ node: RenderLayer) throws -> any MTLTexture {
        let styles = viewport.styles
        let core = TiledSurface.tileRect(TileCoord(x: 0, y: 0)).intersection(styles.domain)
        let padding = try #require(styles.parameters[node.layer.id]).padding
        let dependencies = styles.dependencies(node, region: core.insetBy(dx: -padding, dy: -padding))
        let key = LayerStyleCache.TileKey(layer: node.layer.id, rect: core)
        return try #require(styles.lookup(key, dependencies: dependencies)?.masks)
    }

    func check(_ edit: String, reuse: Bool = false, transform: TransformPreview? = nil) throws {
        let texture = try viewport.render(document, target: target, dirty: nil, compositor: compositor,
                                          pyramid: pyramid, transform: transform)
        let image = try readPrivateDrawable(texture, compositor: compositor)
        let fresh = Compositor(context: context)
        let reference = try fresh.renderForDisplay(document, dirty: nil, target: target, transform: transform)
        #expect(image == (try readPrivateDrawable(reference, compositor: fresh)), "\(edit)")
        if reuse { #expect(image != previousImage, "\(edit)") }
        previousImage = image
        // Zero opacity skips the style pass. Check its retained mask on the next visible frame.
        guard document.layers[1].opacity > 0 else { return }
        let node = RenderLayer.plan(document, transform: transform)[1]
        let current = try mask(node)
        #expect((current === previousMask) == reuse, "\(edit)")
        previousMask = current
    }

    try check("initial")
    if stack == .styledChild {
        let childMask = try mask(RenderLayer.plan(document, transform: nil)[1].children[1])
        let before = previousImage
        document.updateLayer(paint.id) { $0.opacity = 0.5 }
        try check("styled child opacity")
        #expect(previousImage != before)
        let after = try mask(RenderLayer.plan(document, transform: nil)[1].children[1])
        #expect(after === childMask)
        document.updateLayer(paint.id) {
            $0.layerMaskHidesEffects = true
            $0.mask = LayerMask(size: rect.size, origin: rect.origin)
            $0.mask?.defaultValue = 0
        }
        try check("child final mask")
        document.updateLayer(paint.id) { $0.mask?.origin.x += 3 }
        try check("move child final mask")
        return
    }
    document.layers[1].opacity = 0
    try check("hidden by opacity", reuse: true)
    document.layers[1].opacity = 0.6
    try check("opacity", reuse: true)
    document.layers[1].fillOpacity = 0
    try check("zero Fill", reuse: true)
    document.layers[1].fillOpacity = 0.8
    try check("Fill", reuse: true)
    document.layers[1].blendMode = .multiply
    try check("blend mode", reuse: true)
    if stack == .clippedBase { return }
    if group {
        document.layers[1].blendMode = .passThrough
        try check("Pass Through", reuse: true)
        document.updateLayer(paint.id) { $0.opacity = 0.5 }
        try check("child opacity")
        document.updateLayer(paint.id) { $0.fillOpacity = 0.7 }
        try check("child Fill")
        document.updateLayer(paint.id) { $0.blendMode = .screen }
        try check("child mode")
        document.updateLayer(paint.id) {
            $0.style = LayerStyle()
            $0.style?.gradientOverlay = GradientOverlayEffect()
            $0.style?.gradientOverlay?.angle = 0
        }
        try check("aligned overlay")
        // Change the child gradient's bounds outside the cached tile and its entire sampling halo.
        document.updateLayer(paint.id) {
            $0.withRaster { $0.write(PixelBuffer(width: 1, height: 1, fill: .white), atDocument: IntPoint(x: 600, y: 8)) }
        }
        try check("child alignment")
    }
    document.updateLayer(paint.id) {
        $0.withRaster { $0.write(PixelBuffer(width: 1, height: 1, fill: .clear), atDocument: rect.origin) }
    }
    try check("paint")
    document.layers[1].style?.dropShadow?.spread = 0.5
    try check("shadow shape")
    document.globalLight.angle = 15
    try check("light")
    document.layers[1].mask = LayerMask(size: rect.size, origin: rect.origin)
    try check("add mask")
    document.layers[1].mask?.buffer[4, 4] = 0
    document.layers[1].mask?.touch()
    try check("edit mask")
    document.layers[1].mask?.origin.x += 1
    try check("move mask")
    document.layers[1].mask?.isEnabled = false
    try check("disable mask")
    document.layers[1].mask?.isEnabled = true
    try check("enable mask")
    document.layers[1].layerMaskHidesEffects = true
    try check("clip effects")
    document.layers[1].mask?.defaultValue = 0
    try check("change outside coverage", reuse: true)
    document.layers[1].mask?.origin.x += 3
    try check("move final mask", reuse: true)
    document.layers[1].mask?.adjustments = MaskAdjustments(feather: 2)
    try check("feather final mask", reuse: true)
    document.layers[1].mask?.isEnabled = false
    try check("disable final mask", reuse: true)
    document.layers[1].mask?.isEnabled = true
    try check("enable final mask", reuse: true)
    document.layers[1].mask?.promoteTo16Bit()
    try check("word mask changes style precision")
    document.layers[1].layerMaskHidesEffects = false
    try check("shape effects again")

    document.layers[1].mask = nil
    let corners = [CGPoint(x: 9, y: 6), CGPoint(x: 20, y: 6), CGPoint(x: 20, y: 24), CGPoint(x: 9, y: 24)]
    let path = Subpath(anchors: corners.map { PathAnchor($0) }, isClosed: true)
    let vector = try #require(VectorMask(path: VectorPath(name: "Clip", subpaths: [path])))
    document.layers[1].vectorMask = vector
    try check("vector shape")
    document.layers[1].vectorMaskHidesEffects = true
    try check("clip vector effects")
    let moved = try #require(vector.applying(CGAffineTransform(translationX: 3, y: 0)))
    document.layers[1].vectorMask = moved
    try check("move final vector mask", reuse: true)
    document.layers[1].vectorMask?.adjustments = MaskAdjustments(feather: 2)
    try check("feather final vector mask", reuse: true)
    document.layers[1].vectorMask?.isEnabled = false
    try check("disable final vector mask", reuse: true)
    document.layers[1].vectorMask?.isEnabled = true
    try check("enable final vector mask", reuse: true)
    document.layers[1].vectorMaskHidesEffects = false
    try check("shape vector effects again")
    document.layers[1].vectorMaskHidesEffects = true
    try check("hide transformed vector effects")

    document.layers[0].opacity = 0.5
    document.layers[1].isClippingMask = true
    try check("clip styled layer to backdrop", reuse: true)
    document.layers[1].isClippingMask = false
    try check("release clipping", reuse: true)

    if !group {
        document.layers[1].mask = LayerMask(size: rect.size, origin: rect.origin)
        document.layers[1].mask?.defaultValue = 0
        document.layers[1].layerMaskHidesEffects = true
    }
    let raster = try #require(document.layer(paint.id)?.raster)
    let source = TransformPreview.Source(layerID: paint.id, raster: raster, bounds: rect, remainder: nil, selection: nil)
    for x in [2, 5] {
        let inverse = simd_double3x3(SIMD3(1, 0, 0), SIMD3(0, 1, 0), SIMD3(-Double(x), 0, 1))
        let preview = TransformPreview(source: source, quad: [], inverse: inverse, bounds: rect.offsetBy(dx: x, dy: 0),
                                       linkedMaskBounds: group ? nil : rect.offsetBy(dx: x, dy: 0), nearest: true, isIdentity: false)
        try check("transform \(x)", transform: preview)
    }
}

@Test func styleGeometryFollowsGradientFillAlignedToFinalMask() throws {
    var layer = Layer(name: "Gradient", content: .gradientFill(GradientFill(angle: 0)))
    layer.style = LayerStyle()
    layer.style?.dropShadow = DropShadowEffect()
    layer.layerMaskHidesEffects = true
    layer.mask = LayerMask(size: IntSize(width: 24, height: 16))
    layer.mask?.defaultValue = 0
    var document = Document(size: IntSize(width: 48, height: 16), layers: [layer])
    let compositor = Compositor()
    let before = try compositor.sample(document, in: document.bounds)
    document.layers[0].mask?.origin.x += 8
    let after = try compositor.sample(document, in: document.bounds)
    #expect(after.pixel(16, 8) != before.pixel(16, 8))
    #expect(after == (try Compositor().sample(document, in: document.bounds)))
}

/// A group draws its effects in Float32 as soon as any layer in it has a word mask, also a hidden one.
@Test(arguments: frameBackends)
func styleGeometryFollowsThePrecisionOfHiddenLayers(backend: String) throws {
    let context = try MetalContext(frameBackend: backend)
    if backend == "metal4" { try #require(context.metal4Frames != nil) }
    let size = IntSize(width: 48, height: 40)
    let paint = Layer.pixels("Paint", buffer: PixelBuffer(width: 16, height: 12, fill: RGBA(white: 0.7, a: 0.6)), at: IntPoint(x: 8, y: 8))
    var hidden = Layer.pixels("Hidden", buffer: PixelBuffer(width: 10, height: 10, fill: .white))
    hidden.isVisible = false
    hidden.mask = LayerMask(size: size)
    var group = Layer.group("Group", children: [paint, hidden])
    group.style = LayerStyle()
    group.style?.dropShadow = DropShadowEffect()
    var document = Document(size: size, layers: [Layer(name: "Backdrop", content: .solidColor(RGBA(white: 0.4))), group])
    let compositor = Compositor(context: context), viewport = ViewportComposite(), pyramid = LayerPyramid()
    let target = CanvasTarget(rect: document.bounds, grid: .full)

    for (isWord, format) in [(false, MTLPixelFormat.rg16Float), (true, .rg32Float), (false, .rg16Float)] {
        document.updateLayer(hidden.id) { isWord ? $0.mask?.promoteTo16Bit() : $0.mask?.narrowTo8Bit() }
        let image = try readPrivateDrawable(try viewport.render(document, target: target, dirty: nil, compositor: compositor, pyramid: pyramid),
                                            compositor: compositor)
        let fresh = Compositor(context: context)
        #expect(image == (try readPrivateDrawable(try fresh.renderForDisplay(document, dirty: nil, target: target), compositor: fresh)))

        let styles = viewport.styles, node = RenderLayer.plan(document, transform: nil)[1]
        let core = TiledSurface.tileRect(TileCoord(x: 0, y: 0)).intersection(styles.domain)
        let padding = try #require(styles.parameters[group.id]).padding
        let dependencies = styles.dependencies(node, region: core.insetBy(dx: -padding, dy: -padding))
        let geometry = try #require(styles.lookup(.init(layer: group.id, rect: core), dependencies: dependencies))
        #expect(geometry.masks?.pixelFormat == format, "word mask \(isWord)")
    }
}
