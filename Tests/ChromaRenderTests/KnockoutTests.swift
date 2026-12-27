import ChromaCore
import Metal
import simd
import Testing
@testable import ChromaRender

@Suite struct KnockoutTests {
    private static let size = IntSize(width: 8, height: 2)
    private static let red = RGBA(r: 1, g: 0, b: 0), green = RGBA(r: 0, g: 1, b: 0), blue = RGBA(r: 0, g: 0, b: 1)

    private func paint(_ name: String, _ color: RGBA, _ format: PixelFormat = .rgba16f) -> Layer {
        var buffer = PixelBuffer(size: Self.size)
        buffer.fill(color)
        return .pixels(name, buffer: buffer, format: format)
    }

    private func background(_ color: RGBA = .white, _ format: PixelFormat = .rgba16f) -> Layer {
        var layer = paint("Background", color, format)
        layer.locks = .position
        return layer
    }

    /// Half-filled blue that cuts through the layers below it.
    private func cutter(_ knockout: LayerKnockout, group: Bool = false, _ format: PixelFormat = .rgba16f) -> Layer {
        var layer = paint("Blue", Self.blue, format)
        if group { layer = .group("Blue group", children: [layer]); layer.blendMode = .normal }
        (layer.fillOpacity, layer.knockout) = (0.5, knockout)
        return layer
    }

    private func row(_ document: Document, _ note: String, sourceLocation: SourceLocation = #_sourceLocation) -> [SIMD4<Float>] {
        let metal = Compositor().flatten(document), cpu = CPUComposite(document)
        return (0..<Self.size.width).map { x in
            let color = metal.pixel(x, 1), reference = cpu.pixel(at: IntPoint(x: x, y: 1))
            #expect(simd_reduce_max(simd_abs(color - reference)) <= 1.5 / 255,
                    "\(note), column \(x): \(color) on Metal, \(reference) on the CPU", sourceLocation: sourceLocation)
            return color
        }
    }

    private func check(_ layers: [Layer], _ expected: SIMD4<Float>, _ note: String, _ format: PixelFormat = .rgba16f,
                       sourceLocation: SourceLocation = #_sourceLocation) {
        let color = row(Document(size: Self.size, pixelFormat: format, layers: layers), note, sourceLocation: sourceLocation)[3]
        #expect(simd_reduce_max(simd_abs(color - expected)) <= 1.5 / 255, "\(note): \(color)", sourceLocation: sourceLocation)
    }

    private func outer(_ mode: BlendMode, _ child: Layer, _ format: PixelFormat = .rgba16f) -> Layer {
        var group = Layer.group("Outer", children: [paint("Green", Self.green, format), child])
        group.blendMode = mode
        return group
    }

    @Test(arguments: [PixelFormat.rgba8, .rgba16f, .rgba16u, .rgba32f])
    func shallowExposesWhatIsBelowTheGroup(_ format: PixelFormat) {
        let base = [background(.white, format), paint("Red", Self.red, format)]
        for group in [false, true] {
            for mode in [BlendMode.normal, .passThrough] {
                check(base + [outer(mode, cutter(.shallow, group: group, format), format)], SIMD4(0.5, 0, 0.5, 1), "in \(mode), group \(group)", format)
                check(base + [outer(mode, cutter(.none, group: group, format), format)], SIMD4(0, 0.5, 0.5, 1), "without, in \(mode)", format)
            }
        }
    }

    @Test func deepExposesTheBackground() {
        let red = paint("Red", Self.red)
        for group in [false, true] {
            let blue = cutter(.deep, group: group)
            check([background(), red, blue], SIMD4(0.5, 0.5, 1, 1), "white")
            check([background(RGBA(r: 0, g: 1, b: 1)), red, blue], SIMD4(0, 0.5, 1, 1), "cyan")
            check([paint("Base", .white), red, blue], SIMD4(0, 0, 0.5, 0.5), "no Background")
            check([background(), red, outer(.passThrough, blue)], SIMD4(0.5, 0.5, 1, 1), "in Pass Through")
            check([background(), red, outer(.normal, blue)], SIMD4(0.5, 0, 0.5, 1), "stopped by an isolated group")
            check([background(), red, cutter(.shallow, group: group)], SIMD4(0.5, 0.5, 1, 1), "shallow outside a group")
        }
        var hidden = background()
        hidden.isVisible = false
        check([hidden, red, cutter(.deep)], SIMD4(0, 0, 0.5, 0.5), "hidden Background")
        var passing = cutter(.deep, group: true)
        passing.blendMode = .passThrough
        check([background(), red, passing], SIMD4(0.5, 0.5, 1, 1), "a Pass Through group that cuts")
    }

    @Test func emptyFillStillCuts() {
        var hole = cutter(.shallow)
        hole.fillOpacity = 0
        check([background(), paint("Red", Self.red), outer(.normal, hole)], SIMD4(1, 0, 0, 1), "isolated")
        check([background(), paint("Red", Self.red), outer(.passThrough, hole)], SIMD4(1, 0, 0, 1), "Pass Through")
        hole.opacity = 0
        check([background(), paint("Red", Self.red), outer(.passThrough, hole)], SIMD4(0, 1, 0, 1), "transparent")
    }

    /// Coverage, opacity and masks mix the cut result with what was there.
    @Test func softShapesAndBlendModesCutInProportion() {
        var ramp = PixelBuffer(size: Self.size)
        let source = SIMD3<Float>(0.3, 0.75, 0.6)
        for y in 0..<2 { for x in 0..<8 { ramp.setPixel(x, y, SIMD4(source, 1) * Float(x) / 7) } }
        var mask = LayerMask(size: Self.size)
        for y in 0..<2 { mask.buffer[5, y] = 128 }
        let below = RGBA(r: 0.8, g: 0.4, b: 0.2), over = RGBA(r: 0.1, g: 0.6, b: 0.9)
        for mode in BlendMode.allCases where mode != .passThrough && mode != .dissolve {
            var soft = Layer.pixels("Soft", buffer: ramp)
            (soft.blendMode, soft.opacity, soft.fillOpacity, soft.mask, soft.knockout) = (mode, 0.8, 0.6, mask, .shallow)
            for (note, opacity) in [("full", Float(1)), ("faded", 0.5)] {
                var group = Layer.group("Outer", children: [paint("Over", over), soft])
                group.opacity = opacity
                let colors = row(Document(size: Self.size, layers: [background(), paint("Below", below), group]), "\(mode) \(note)")
                for x in 0..<8 {
                    let weight = Float(x) / 7 * 0.8 * (x == 5 ? 128.0 / 255 : 1)
                    let cut = BlendMath.composite(src: SIMD4(source, 1), dst: below.premultiplied, mode: mode, opacity: 1, fill: 0.6)
                    let inside = over.premultiplied * (1 - weight) + cut * weight
                    let expected = below.premultiplied + (inside - below.premultiplied) * opacity
                    #expect(simd_reduce_max(simd_abs(colors[x] - expected)) <= 1.5 / 255, "\(mode) \(note), column \(x): \(colors[x])")
                }
            }
        }
    }

    @Test func dissolveCutsWhereItsPatternFalls() {
        var speckled = cutter(.shallow)
        (speckled.id, speckled.blendMode, speckled.opacity) = (LayerID(patternSeed: 1), .dissolve, 0.5)
        let colors = row(Document(size: Self.size, layers: [background(), paint("Red", Self.red), outer(.passThrough, speckled)]), "dissolve")
        for color in colors {
            let distance = min(simd_reduce_max(simd_abs(color - SIMD4(0, 1, 0, 1))), simd_reduce_max(simd_abs(color - SIMD4(0.5, 0, 0.5, 1))))
            #expect(distance <= 1.5 / 255, "\(color)")
        }
    }

    @Test func clippedLayersAndClippingBases() {
        var clipped = cutter(.shallow)
        clipped.isClippingMask = true
        check([background(), paint("Red", Self.red), outer(.normal, paint("Base", Self.red)), clipped], SIMD4(0.5, 0, 0.5, 1), "ignored on a clip")
        var base = cutter(.shallow), clip = paint("Clip", Self.green)
        base.fillOpacity = 0.5
        clip.isClippingMask = true
        var group = Layer.group("Outer", children: [paint("White", .white), base, clip])
        group.blendMode = .passThrough
        check([background(), paint("Red", Self.red), group], SIMD4(0.5, 0.5, 0, 1), "a base cuts with its clipped colors")
    }

    /// Inside a clipping chain nothing knocks out, however deep in groups that pass through.
    @Test(arguments: [LayerKnockout.shallow, .deep]) func aClippedPassThroughGroupIgnoresKnockouts(_ knockout: LayerKnockout) {
        var solid = paint("Blue", Self.blue)
        solid.fillOpacity = 0.5
        for (note, cuts) in [("a child", false), ("the group", true)] {
            for fill in [Float(1), 0.5] {
                func chain(_ knockout: LayerKnockout) -> Document {
                    var child = solid, invert = Layer(name: "Invert", content: .adjustment(.invert))
                    invert.opacity = 0.25
                    child.knockout = cuts ? .none : knockout
                    var group = Layer.group("Clipped", children: [paint("Green", Self.green), child, invert])
                    (group.isClippingMask, group.fillOpacity, group.knockout) = (true, fill, cuts ? knockout : .none)
                    return Document(size: Self.size, layers: [background(), paint("Red", Self.red), paint("Base", Self.red), group])
                }
                #expect(row(chain(knockout), "\(note), Fill \(fill)") == row(chain(.none), "\(note) without"), "\(note), Fill \(fill)")
            }
        }
    }

    /// Rendering some of the layers, as Merge Down does, exposes the Background without including it.
    @Test(arguments: [PixelFormat.rgba8, .rgba16u, .rgba32f]) func aSubsetExposesTheBackground(_ format: PixelFormat) throws {
        let green = paint("Green", Self.green, format), blue = cutter(.deep, format)
        func merged(_ layers: [Layer]) throws -> SIMD4<Float> {
            let document = Document(size: Self.size, pixelFormat: format, layers: layers), ids: Set = [green.id, blue.id]
            let raster = switch format {
            case .rgba16u: try Compositor().rasterizingExact16(document, only: ids)
            case .rgba32f: try Compositor().rasterizingFloat32(document, only: ids)
            default: RasterContent(buffer: Compositor().flatten(document, only: ids), at: .zero, format: .rgba16f)
            }
            return raster.pixel(atDocument: IntPoint(x: 3, y: 1))
        }
        func near(_ color: SIMD4<Float>, _ expected: SIMD4<Float>, _ note: String) {
            #expect(simd_reduce_max(simd_abs(color - expected)) <= 1.5 / 255, "\(note): \(color)")
        }
        let base = [background(.white, format), paint("Red", Self.red, format)], cut = SIMD4<Float>(0, 0, 0.5, 0.5)
        near(try merged(base + [green, blue]), SIMD4(0.5, 0.5, 1, 1), "at the top")
        var group = Layer.group("Group", children: [green, blue])
        near(try merged(base + [group]), SIMD4(0.5, 0.5, 1, 1), "in Pass Through")
        group.blendMode = .normal
        near(try merged(base + [group]), cut, "in an isolated group")
        group.blendMode = .passThrough
        var clip = paint("Clip", Self.red, format)
        clip.isClippingMask = true
        near(try merged(base + [group, clip]), cut, "in a clipping base")
        group.isClippingMask = true
        near(try merged(base + [group]), SIMD4(0, 0.5, 0.5, 1), "in a clipped group")
        group.isClippingMask = false
        group.fillOpacity = 0.5
        near(try merged(base + [group]), cut, "in a group with reduced Fill")
        near(try merged([paint("White", .white, format), green, blue]), cut, "no Background")
        var hidden = background(.white, format)
        hidden.isVisible = false
        near(try merged([hidden, green, blue]), cut, "hidden Background")
    }

    private func pixels(_ texture: any MTLTexture, _ compositor: Compositor) throws -> PixelBuffer {
        let copy = try compositor.context.makeTexture(width: texture.width, height: texture.height, format: .rgba16Float)
        let command = try compositor.context.makeFrameCommand(label: "Read the canvas")
        try ViewportComposite.copy(IntRect(x: 0, y: 0, width: texture.width, height: texture.height),
                                   from: CompositePlane(texture: texture, origin: .zero),
                                   to: CompositePlane(texture: copy, origin: .zero), command: command)
        try command.complete()
        return compositor.context.readback(copy)
    }

    /// The canvas caches the layers below an edit, and the Background may be among them.
    @Test(arguments: [LayerKnockout.shallow, .deep]) func theCanvasFollowsEditsAroundACut(_ knockout: LayerKnockout) throws {
        let compositor = Compositor(), viewport = ViewportComposite(), pyramid = LayerPyramid()
        let full = IntRect(origin: .zero, size: Self.size)
        var document = Document(size: Self.size, layers: [background(), paint("Red", Self.red), paint("Green", Self.green), cutter(knockout)])
        /// `render` commits to the shared queue and returns before the frame is drawn.
        func whole() throws -> PixelBuffer {
            let texture = try compositor.render(document)
            let command = try #require(compositor.context.queue.makeCommandBuffer())
            command.commit()
            command.waitUntilCompleted()
            return compositor.context.readback(texture)
        }
        func check(_ expected: SIMD4<Float>, _ note: String) throws {
            let whole = try whole().pixel(3, 1)
            let visible = try pixels(viewport.render(document, target: CanvasTarget(rect: full, grid: .full), dirty: nil,
                                                     compositor: compositor, pyramid: pyramid), compositor).pixel(3, 1)
            let panel = try compositor.panelPreview(document, maxDimension: 8).encoded.pixel(3, 1)
            #expect(simd_reduce_max(simd_abs(panel - expected)) <= 1.5 / 255, "\(note), panels: \(panel)")
            #expect(simd_reduce_max(simd_abs(whole - expected)) <= 1.5 / 255, "\(note), whole canvas: \(whole)")
            #expect(simd_reduce_max(simd_abs(visible - expected)) <= 1.5 / 255, "\(note), visible part: \(visible)")
        }
        try check(SIMD4(0.5, 0.5, 1, 1), "cut")
        let blue = document.layers[3].id
        document.activeLayerID = blue
        document.updateLayer(blue) { $0.fillOpacity = 0.25 }
        try check(SIMD4(0.75, 0.75, 1, 1), "an edit above the cached layers")
        document.updateLayer(blue) { $0.knockout = .none }
        try check(SIMD4(0, 0.75, 0.25, 1), "no cut")
        document.updateLayer(blue) { $0.knockout = knockout }
        try check(SIMD4(0.75, 0.75, 1, 1), "cut again")
        document.updateLayer(document.layers[0].id) { $0.content = paint("", RGBA(r: 0, g: 1, b: 1)).content }
        try check(SIMD4(0, 0.75, 1, 1), "another Background")
        let bottom = document.layers[0].id
        document.updateLayer(bottom) { $0.locks = [] }
        try check(SIMD4(0, 0, 0.25, 0.25), "an unlocked layer is no Background")
        document.updateLayer(bottom) { $0.locks = .position }
        try check(SIMD4(0, 0.75, 1, 1), "locked again")
        document.updateLayer(bottom) { $0.isVisible = false }
        try check(SIMD4(0, 0, 0.25, 0.25), "hidden Background")
    }

    /// Transparent 8-bit pixels keep the color they were stored with, which nothing may draw.
    @Test(arguments: [false, true], [1, 2]) func hiddenColorsStayHidden(_ everywhere: Bool, factor: Int) throws {
        func raster(_ hidden: [UInt8]) -> LayerContent {
            var bytes = [UInt8]()
            for i in 0..<Tile.size * Tile.size {
                bytes += everywhere || (i % Tile.size) % 4 < 2 ? hidden + [0] : [40, 200, 90, i % 2 == 0 ? 255 : 128]
            }
            var surface = TiledSurface(format: .rgba8)
            surface.setTile(bytes.withUnsafeBytes { Tile(format: .rgba8, bytes: $0) }, at: TileCoord(x: 0, y: 0))
            return .pixels(RasterContent(surface: surface, offset: .zero))
        }
        let stored = raster([250, 10, 160]), clear = raster([0, 0, 0])
        func soft(_ mode: BlendMode, _ knockout: LayerKnockout = .none) -> Layer {
            var layer = Layer(name: "Soft", content: stored)
            // Fixed Dissolve speckles. One right at its threshold falls differently with Metal's half floats than on the CPU.
            layer.id = LayerID(patternSeed: 1)
            (layer.blendMode, layer.fillOpacity, layer.knockout) = (mode, 0.5, knockout)
            return layer
        }
        func grouped(_ child: Layer, fill: Float = 1) -> Layer {
            var group = outer(.passThrough, child, .rgba8)
            group.fillOpacity = fill
            return group
        }
        var stacks: [(String, [Layer])] = []
        for mode in [BlendMode.normal, .dissolve, .colorBurn, .linearBurn, .colorDodge, .linearDodge, .vividLight] {
            stacks += [("\(mode)", [soft(mode)]), ("\(mode) in a faded group", [grouped(soft(mode), fill: 0.5)]),
                       ("\(mode), shallow", [grouped(soft(mode, .shallow))]), ("\(mode), deep", [soft(mode, .deep)])]
        }
        var clipped = paint("Clipped", Self.blue, .rgba8), base = soft(.normal, .deep)
        clipped.isClippingMask = true
        base.fillOpacity = 1
        stacks += [("a clipping base", [base, clipped])]
        let compositor = Compositor(), full = IntRect(origin: .zero, size: Self.size)
        func canvas(_ document: Document) throws -> [SIMD4<Float>] {
            let texture = try ViewportComposite().render(document, target: CanvasTarget(rect: full, grid: DisplayGrid(factor: factor)),
                                                         dirty: nil, compositor: compositor, pyramid: LayerPyramid())
            let buffer = try pixels(texture, compositor)
            return (0..<Self.size.width / factor).map { buffer.pixel($0, 0) }
        }
        for exposed in [false, true] {
            for (note, layers) in stacks {
                var bottom = background(.white, .rgba8)
                if exposed { bottom.content = stored }
                let document = Document(size: Self.size, pixelFormat: .rgba8, layers: [bottom, paint("Red", Self.red, .rgba8)] + layers)
                var expected = document
                for layer in document.allLayers where layer.name == "Soft" || (exposed && layer.name == "Background") {
                    expected.updateLayer(layer.id) { $0.content = clear }
                }
                #expect(row(document, note) == row(expected, note), "\(note), exposed \(exposed)")
                #expect(try canvas(document) == canvas(expected), "\(note) on the canvas, exposed \(exposed)")
            }
        }
    }
}
