import ChromaCore
import CoreGraphics
import Foundation
import Metal
import Testing
@testable import ChromaRender

@Test(arguments: [PixelFormat.rgba8, .rgba16u, .rgba32f])
func patternFillRepeatsAcrossTileBoundaries(format: PixelFormat) throws {
    let pattern = Pattern(name: "Stripe", width: 3, height: 1, rgba8: Data([
        255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255
    ]))
    let layer = Layer(name: "Pattern Fill", content: .patternFill(PatternFill(pattern: pattern)))
    let doc = Document(size: IntSize(width: 2053, height: 2), pixelFormat: format, layers: [layer])
    let rect = IntRect(x: 253, y: 0, width: 8, height: 1)
    let gpu = try Compositor().samplePrecise(doc, in: doc.bounds)
    let cpu = CPUComposite(doc)
    for x in Array(rect.minX..<rect.maxX) + Array(2044..<2053) {
        let expected = pattern.premultipliedPixel(atX: x, y: 0)
        #expect(cpu.pixel(at: IntPoint(x: x, y: 0)) == expected)
        #expect(gpu.colors[x] == expected)
    }
}

@Test(arguments: [PixelFormat.rgba8, .rgba16u, .rgba32f])
func patternFillUsesTheNativePlane(format: PixelFormat) throws {
    let size = IntSize(width: 2, height: 1)
    let pattern: Pattern = switch format {
    case .rgba16u: Pattern(name: "Exact", size: size, words: [SIMD4(34121, 7890, 24011, 54932), .zero])
    case .rgba32f: Pattern(name: "Float", size: size, floatPixels: [SIMD4(2.128437, -0.25, 0.132879, 0.58), .zero])
    default: Pattern(name: "Byte", width: size.width, height: size.height, rgba8: Data([33, 199, 106, 137, 0, 0, 0, 0]))
    }
    let fill = PatternFill(pattern: pattern)
    let layer = Layer(name: "Pattern Fill", content: .patternFill(fill))
    let doc = Document(size: IntSize(width: 3, height: 1), pixelFormat: format, layers: [layer])
    let expected: SIMD4<Float> = switch format {
    case .rgba16u: PixelConversion.unpackRGBA16(SIMD4(34121, 7890, 24011, 54932))
    case .rgba32f: SIMD4(2.128437, -0.25, 0.132879, 0.58)
    default: pattern.premultipliedPixel(atX: 0, y: 0)
    }
    let precise = try Compositor().samplePrecise(doc, in: doc.bounds)
    for x in [0, 2] {
        expectPixel(CPUComposite(doc).pixel(at: IntPoint(x: x, y: 0)), expected, tolerance: 0.000001)
        expectPixel(precise.colors[x], expected, tolerance: format == .rgba8 ? 0.0003 : 0.000003)
    }
    #expect(precise.colors[1] == .zero)
}

@Test(arguments: [(ColorMode.rgb, PixelFormat.rgba8), (.rgb, .rgba16u), (.rgb, .rgba32f),
                  (.grayscale, .rgba16u), (.lab, .rgba16u)], [1, 4])
func patternFillDisplayBackendsAndCPUAgree(configuration: (ColorMode, PixelFormat), factor: Int) throws {
    let (mode, format) = configuration
    let pattern = Pattern(name: "Weave", width: 3, height: 2, rgba8: Data([
        12, 151, 86, 255, 130, 80, 47, 192, 86, 86, 180, 12,
        22, 96, 38, 81, 116, 120, 52, 255, 32, 122, 250, 166
    ]))
    let fill = PatternFill(pattern: pattern, scale: 0.67, angle: 28, offset: SIMD2(-0.75, 2.125))
    let layer = Layer(name: "Weave", content: .patternFill(fill))
    let rect = IntRect(x: 245, y: 3, width: 22, height: 11)
    var doc = Document(size: IntSize(width: 267, height: 14), layers: [layer])
    doc.convertColorMode(to: mode, depth: format.bitDepth)
    guard case .patternFill(let converted)? = doc.layers.first?.content else {
        Issue.record("Expected a live fill after color conversion")
        return
    }
    let grid = DisplayGrid(factor: factor)
    let target = CanvasTarget(rect: rect, grid: grid)
    let reference = converted.sampler(footprint: factor)
    let modernSupported = MTLCreateSystemDefaultDevice()?.supportsFamily(.metal4) == true
    var previous: [SIMD4<Float16>]?
    for backend in modernSupported ? ["legacy", "metal4"] : ["legacy"] {
        let context = try MetalContext(frameBackend: backend)
        if backend == "metal4" { try #require(context.metal4Frames != nil) }
        let renderer = Compositor(context: context)
        let output = try renderer.renderForDisplay(doc, dirty: nil, target: target)
        let read = try context.makeTexture(width: output.width, height: output.height, format: .rgba16Float)
        let command = try context.makeFrameCommand(label: "Pattern fill parity")
        try ViewportComposite.copy(IntRect(x: 0, y: 0, width: output.width, height: output.height),
                                   from: CompositePlane(texture: output, origin: .zero),
                                   to: CompositePlane(texture: read, origin: .zero), command: command)
        try command.complete()
        var pixels = [SIMD4<Float16>](repeating: .zero, count: read.width * read.height)
        pixels.withUnsafeMutableBytes {
            read.getBytes($0.baseAddress!, bytesPerRow: read.width * 8,
                          from: MTLRegionMake2D(0, 0, read.width, read.height), mipmapLevel: 0)
        }
        if let previous { #expect(previous == pixels) }
        previous = pixels
        for y in 0..<read.height {
            for x in 0..<read.width {
                let origin = grid.covering(rect).origin
                let start = IntPoint(x: (origin.x + x) * factor, y: (origin.y + y) * factor)
                let center = SIMD2(
                    Double(start.x + min(start.x + factor, doc.size.width)) / 2,
                    Double(start.y + min(start.y + factor, doc.size.height)) / 2)
                var expected = reference.pixel(at: center)
                if mode == .grayscale {
                    let y = expected.x * 0.299 + expected.y * 0.587 + expected.z * 0.114
                    expected = SIMD4(y, y, y, expected.w)
                }
                expectPixel(SIMD4<Float>(pixels[y * read.width + x]), expected, tolerance: 0.0011)
            }
        }
    }
}

@Test func patternFillMinificationAndWorkScaleWithTheViewport() throws {
    let pattern = Pattern(name: "Checker", width: 2, height: 2, rgba8: Data([
        0, 0, 0, 255, 255, 255, 255, 255, 255, 255, 255, 255, 0, 0, 0, 255
    ]))
    let fill = PatternFill(pattern: pattern, scale: 0.25, angle: 17)
    let layer = Layer(name: "Checker", content: .patternFill(fill))
    let region = IntRect(x: 251, y: 19, width: 12, height: 14)
    for side in [600, 100_000] {
        let doc = Document(size: IntSize(width: side, height: side), layers: [layer])
        let renderer = Compositor()
        let viewport = ViewportComposite()
        let texture = try viewport.render(doc, target: CanvasTarget(rect: region, grid: .full), dirty: nil,
                                          compositor: renderer, pyramid: LayerPyramid())
        #expect(viewport.styles.cachedFillTexels == 2 * Tile.size * Tile.size)
        #expect(texture.width == region.width)
        #expect(texture.height == region.height)
        let result = try renderer.samplePrecise(doc, in: region)
        #expect(result.colors.allSatisfy { $0 == SIMD4(0.5, 0.5, 0.5, 1) })
    }
}

@Test func patternFillWithMasksEffectsAndClippingMatchesRaster() throws {
    let size = IntSize(width: 31, height: 17)
    let palette = Pattern(name: "Cells", width: 3, height: 1, rgba8: Data([
        255, 0, 0, 255, 0, 255, 0, 128, 0, 0, 255, 0
    ]))
    let fill = PatternFill(pattern: palette)
    var base = Layer(name: "Cells", content: .patternFill(fill))
    base.mask = LayerMask(size: IntSize(width: 23, height: 15), fill: 167, origin: IntPoint(x: 4, y: 1))
    let path = Subpath(anchors: [CGPoint(x: 3, y: 3), CGPoint(x: 26, y: 4), CGPoint(x: 15, y: 14)]
        .map { PathAnchor($0) }, isClosed: true)
    base.vectorMask = VectorMask(path: VectorPath(name: "Triangle", subpaths: [path]))
    base.opacity = 0.83
    base.fillOpacity = 0.61
    base.blendMode = .multiply
    var shadow = DropShadowEffect()
    shadow.distance = 2
    shadow.size = 3
    base.style = LayerStyle()
    base.style?.dropShadow = shadow
    var clipped = Layer(name: "Tint", content: .solidColor(RGBA(r: 0.8, g: 0.1, b: 0.1, a: 0.5)))
    clipped.isClippingMask = true
    clipped.blendMode = .screen
    let paper = Layer(name: "Paper", content: .solidColor(.white))
    let live = Document(size: size, pixelFormat: .rgba32f, layers: [paper, base, clipped])
    var baked = live
    baked.updateLayer(base.id) { $0.content = .pixels(fill.raster(in: live.bounds, format: .rgba32f)) }
    let renderer = Compositor()
    let a = try renderer.samplePrecise(live, in: live.bounds)
    let b = try renderer.samplePrecise(baked, in: baked.bounds)
    for (actual, expected) in zip(a.colors, b.colors) { expectPixel(actual, expected, tolerance: 0.000002) }
}

@Test func patternFillReplacesAGradientInTheSameLayerCache() throws {
    let gradient = GradientFill(gradient: .twoColor(.white, .white))
    let layer = Layer(name: "Fill", content: .gradientFill(gradient))
    var doc = Document(size: IntSize(width: 4, height: 4), layers: [layer])
    let renderer = Compositor()
    #expect(try renderer.samplePrecise(doc, in: doc.bounds).colors[0] == .one)
    let pattern = Pattern(name: "Red", width: 1, height: 1, rgba8: Data([255, 0, 0, 255]))
    doc.updateLayer(layer.id) { $0.content = .patternFill(PatternFill(pattern: pattern)) }
    #expect(try renderer.samplePrecise(doc, in: doc.bounds).colors[0] == SIMD4(1, 0, 0, 1))
    doc.updateLayer(layer.id) { $0.content = .gradientFill(gradient) }
    #expect(try renderer.samplePrecise(doc, in: doc.bounds).colors[0] == .one)
}

/// A fill turned with its canvas stops at the old canvas's edges on the GPU too.
@Test func patternFillBoundedToATurnedCanvasMatchesTheCPU() throws {
    let cells = Pattern(name: "Cells", width: 2, height: 2, rgba8: Data([
        255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 255, 255, 255, 255
    ]))
    let turn = CGAffineTransform(translationX: 300, y: 20).rotated(by: 0.5)
    let fill = PatternFill(pattern: cells, scale: 3).bounded(to: IntRect(x: 0, y: 0, width: 260, height: 90)).applying(turn)
    let doc = Document(size: IntSize(width: 560, height: 240), pixelFormat: .rgba32f,
                       layers: [Layer(name: "Cells", content: .patternFill(fill))])
    let gpu = try Compositor().samplePrecise(doc, in: doc.bounds), cpu = CPUComposite(doc)
    var empty = 0, filled = 0
    for y in stride(from: 0, to: 240, by: 3) {
        for x in stride(from: 0, to: 560, by: 3) {
            let expected = cpu.pixel(at: IntPoint(x: x, y: y))
            expectPixel(gpu.colors[y * 560 + x], expected, tolerance: 0.002)
            if expected.w == 0 { empty += 1 } else { filled += 1 }
        }
    }
    #expect(empty > 1000 && filled > 1000)
}

/// One renderer shows the right reduction at every zoom, in any order.
@Test func patternFillSwitchesReductionsWithTheZoom() throws {
    var bytes = Data()
    for i in 0..<64 { bytes.append(contentsOf: [UInt8(i * 4), UInt8((i / 8) * 36), UInt8((i % 8) * 36), 255]) }
    let pattern = Pattern(name: "Ramp", width: 8, height: 8, rgba8: bytes)
    let doc = Document(size: IntSize(width: 512, height: 512),
                       layers: [Layer(name: "Ramp", content: .patternFill(PatternFill(pattern: pattern)))])
    let context = MetalContext.shared
    let renderer = Compositor(context: context)
    func draw(_ factor: Int, _ renderer: Compositor) throws -> PixelBuffer {
        let target = CanvasTarget(rect: doc.bounds, grid: DisplayGrid(factor: factor))
        let output = try renderer.renderForDisplay(doc, dirty: nil, target: target)
        let read = try context.makeTexture(width: output.width, height: output.height)
        let command = try context.makeFrameCommand(label: "Pattern fill zoom")
        try ViewportComposite.copy(IntRect(x: 0, y: 0, width: output.width, height: output.height),
                                   from: CompositePlane(texture: output, origin: .zero),
                                   to: CompositePlane(texture: read, origin: .zero), command: command)
        try command.complete()
        return context.readback(read)
    }
    for factor in [1, 4, 2, 8, 1] {
        #expect(try draw(factor, renderer) == draw(factor, Compositor(context: context)), "zoom 1/\(factor)")
    }
}
