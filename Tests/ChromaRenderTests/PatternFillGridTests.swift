import CoreGraphics
import Foundation
import simd
import Testing
@testable import ChromaCore
@testable import ChromaRender

private func noise(alpha: Bool = false, width: Int = 12, height: Int = 10) -> Pattern {
    var bytes = Data()
    for y in 0..<height {
        for x in 0..<width {
            let code = x * 37 + y * 91 + x * y * 29
            for channel in 0..<3 { bytes.append(UInt8(truncatingIfNeeded: code + channel * 53)) }
            bytes.append(alpha ? UInt8(truncatingIfNeeded: x * 71 + y * 43) : 255)
        }
    }
    return Pattern(name: "Noise", width: width, height: height, rgba8: bytes)
}

private func document(_ fill: PatternFill, overlay: Bool, size: IntSize = IntSize(width: 20, height: 14)) -> Document {
    var layer = Layer(name: "Pattern", content: overlay ? .solidColor(.black) : .patternFill(fill))
    if overlay {
        layer.style = LayerStyle()
        layer.style?.patternOverlay = PatternOverlayEffect(fill: fill)
    }
    return Document(size: size, pixelFormat: fill.pattern.fillFormat, layers: [layer])
}

private struct Placed: Sendable {
    let scale, angle, x, y: Double
    /// Codes of red in row 11 and of green in row 3.
    let red, green: [Int]

    var fill: PatternFill { PatternFill(pattern: noise(), scale: scale, angle: angle, offset: SIMD2(x, y)) }
}

// Computed by a separate Float64 model that reproduces the pictures stored in reference files.
private let placed: [Placed] = [
    Placed(scale: 0.33, angle: 0, x: 2.25, y: -1.5,
           red: [60, 115, 130, 180, 60, 115, 133, 172, 59, 114, 135, 164, 59, 113, 138, 156, 58, 112, 140, 148],
           green: [132, 100, 138, 114, 133, 100, 141, 115, 133, 101, 145, 116, 133, 101, 148, 117, 134, 101, 151, 118]),
    Placed(scale: 0.5, angle: 0, x: 2.6, y: 1,
           red: [124, 99, 138, 71, 110, 149, 124, 99, 138, 71, 110, 149, 124, 99, 138, 71, 110, 149, 124, 99],
           green: [143, 94, 109, 162, 113, 128, 143, 94, 109, 162, 113, 128, 143, 94, 109, 162, 113, 128, 143, 94]),
    Placed(scale: 0.2, angle: 0, x: 5, y: -3,
           red: [124, 110, 128, 116, 125, 122, 115, 126, 113, 130, 119, 120, 124, 110, 128, 116, 125, 122, 115, 126],
           green: [119, 115, 119, 117, 118, 119, 116, 119, 116, 119, 118, 117, 119, 115, 119, 117, 118, 119, 116, 119]),
    Placed(scale: 1.5, angle: 0, x: 1, y: 2,
           red: [45, 34, 175, 230, 200, 170, 140, 110, 80, 50, 20, 161, 216, 186, 156, 126, 96, 66, 45, 34],
           green: [129, 114, 151, 132, 56, 93, 131, 168, 206, 158, 25, 63, 100, 138, 175, 156, 80, 117, 129, 114]),
    Placed(scale: 0.5, angle: 30, x: 3, y: -2,
           red: [61, 117, 129, 159, 101, 123, 107, 51, 114, 111, 98, 70, 98, 97, 143, 72, 181, 136, 139, 206],
           green: [138, 157, 54, 103, 161, 152, 131, 118, 108, 122, 125, 112, 86, 75, 110, 97, 180, 102, 126, 91]),
    Placed(scale: 0.77, angle: -90, x: 0, y: 0,
           red: [229, 168, 109, 191, 97, 120, 139, 87, 229, 168, 109, 191, 97, 120, 139, 87, 229, 168, 109, 191],
           green: [35, 81, 150, 172, 79, 113, 170, 245, 35, 81, 150, 172, 79, 113, 170, 245, 35, 81, 150, 172]),
    Placed(scale: 0.4, angle: 65, x: 4, y: 1,
           red: [130, 170, 122, 164, 77, 101, 115, 103, 38, 139, 124, 144, 153, 128, 99, 122, 164, 116, 129, 126],
           green: [133, 130, 128, 59, 112, 99, 116, 106, 139, 145, 150, 121, 150, 125, 135, 97, 116, 124, 92, 90]),
    Placed(scale: 1.5, angle: 90, x: 0, y: 0,
           red: [137, 108, 79, 78, 45, 55, 146, 197, 176, 131, 85, 52, 53, 136, 205, 137, 108, 79, 78, 45],
           green: [142, 170, 169, 112, 112, 112, 53, 36, 103, 171, 112, 46, 105, 167, 184, 142, 170, 169, 112, 112]),
    Placed(scale: 2, angle: 180, x: 3, y: 2,
           red: [108, 161, 181, 196, 200, 196, 165, 115, 78, 76, 124, 167, 132, 44, 4, 48, 118, 168, 197, 196],
           green: [95, 77, 72, 83, 71, 57, 94, 167, 206, 192, 162, 143, 126, 107, 90, 71, 41, 27, 66, 139]),
    Placed(scale: 1, angle: -30, x: 1, y: 4,
           red: [159, 153, 111, 44, 13, 147, 210, 109, 80, 199, 72, 94, 105, 71, 134, 230, 69, 33, 36, 8],
           green: [1, 118, 35, 131, 152, 231, 158, 212, 94, 94, 197, 38, 172, 78, 36, 61, 147, 170, 100, 147])
]

@Test(arguments: placed.indices, [false, true])
func scaledAndTurnedPatternsLandOnWholePixels(index: Int, overlay: Bool) throws {
    let sample = placed[index], doc = document(sample.fill, overlay: overlay), cpu = CPUComposite(doc)
    let gpu = try Compositor().samplePrecise(doc, in: doc.bounds).colors
    for x in 0..<20 {
        for (y, channel, code) in [(11, 0, sample.red[x]), (3, 1, sample.green[x])] {
            #expect(abs(cpu.pixel(at: IntPoint(x: x, y: y))[channel] * 255 - Float(code)) < 0.51, "CPU \(x) \(y)")
            #expect(abs(gpu[y * 20 + x][channel] * 255 - Float(code)) < 0.51, "Metal \(x) \(y)")
        }
    }
}

/// Partly transparent bytes, words and float color outside 0–1, at every way a tile can be read and across render tiles.
@Test(arguments: [PixelFormat.rgba8, .rgba16u, .rgba32f], [false, true])
func patternPlacementsAgreeOnTheCPUAndMetal(format: PixelFormat, overlay: Bool) throws {
    let source = noise(alpha: true, width: 13, height: 9)
    var words: [SIMD4<UInt16>] = [], floats: [SIMD4<Float>] = []
    for i in 0..<117 {
        var word = SIMD4<UInt16>.zero, float = SIMD4<Float>.zero
        for channel in 0..<4 {
            let code = source.rgba8[4 * i + channel]
            word[channel] = UInt16(code) * 251 + UInt16(i)
            float[channel] = channel == 3 ? Float(code) / 255 : Float(code) / 90 - 0.4
        }
        words.append(word)
        floats.append(float)
    }
    let pattern: Pattern = switch format {
    case .rgba16u: Pattern(name: "Words", size: source.size, words: words)
    case .rgba32f: Pattern(name: "Float", size: source.size, floatPixels: floats)
    default: source
    }
    let flip = CGAffineTransform(scaleX: -1, y: 1), turn = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 40, ty: 3)
    for (scale, angle) in [(0.19, 0.0), (0.4, 12), (0.5, -57), (0.7, 180), (0.83, 341), (1, 45), (1, 90), (2.3, 0), (3.1, -90), (2.6, 20)] {
        let base = PatternFill(pattern: pattern, scale: scale, angle: angle, offset: SIMD2(-3.25, 7.75))
        for fill in [base, base.applying(flip), base.applying(turn)] {
            let doc = document(fill, overlay: overlay, size: IntSize(width: 270, height: 24)), cpu = CPUComposite(doc)
            let region = IntRect(x: 236, y: 0, width: 34, height: 24)
            let gpu = try Compositor().samplePrecise(doc, in: region).colors
            var worst: Float = 0
            for y in 0..<region.height {
                for x in 0..<region.width {
                    let d = cpu.pixel(at: IntPoint(x: region.minX + x, y: y)) - gpu[y * region.width + x]
                    for channel in 0..<4 { worst = max(worst, Swift.abs(d[channel])) }
                }
            }
            #expect(worst < (format == .rgba32f ? 0.0002 : 0.0006), "\(scale) \(angle) \(fill.placement.basis)")
        }
    }
}

/// Large enlargements are read through their weights. They match the tile that a small one would store.
@Test(arguments: [false, true])
func largeEnlargedPatternsMatchAStoredTile(overlay: Bool) throws {
    let fill = PatternFill(pattern: noise(alpha: true, width: 500, height: 420), scale: 2.5, angle: -90)
    let sampler = fill.sampler()
    #expect(sampler.turn?.enlarges == true)
    let stored = fill.storage.level(.turned(halvings: 0, size: IntSize(width: 1250, height: 1050), scale: 2.5, quarters: 3))
    #expect(stored.size == IntSize(width: 1050, height: 1250))
    let doc = document(fill, overlay: overlay, size: IntSize(width: 270, height: 40))
    let gpu = try Compositor().samplePrecise(doc, in: doc.bounds).colors
    for y in stride(from: 0, to: 40, by: 3) {
        for x in stride(from: 0, to: 270, by: 7) {
            // Turned clockwise, the tile lies left of its origin, and its last column also covers the origin's own.
            let expected = stored.pixels[y * 1050 + (x == 0 ? 1049 : x)]
            expectPixel(sampler.pixel(at: IntPoint(x: x, y: y)), expected, tolerance: 0.0001)
            let paint = overlay ? expected + SIMD4(0, 0, 0, 1 - expected.w) : expected
            expectPixel(gpu[y * 270 + x], paint, tolerance: 0.0006)
        }
    }
}

/// Turning or flipping the canvas moves pixels without drawing the pattern again.
@Test func canvasTurnsAndFlipsMovePatternPixels() {
    let size = IntSize(width: 20, height: 14)
    for sample in placed {
        let fill = sample.fill, before = fill.sampler()
        let flipped = fill.applying(CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: 20, ty: 0)).sampler()
        let turned = fill.applying(CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 14, ty: 0)).sampler()
        for y in 0..<size.height {
            for x in 0..<size.width {
                let expected = before.pixel(at: IntPoint(x: x, y: y))
                expectPixel(flipped.pixel(at: IntPoint(x: 19 - x, y: y)), expected, tolerance: 0.0001)
                expectPixel(turned.pixel(at: IntPoint(x: 13 - y, y: x)), expected, tolerance: 0.0001)
            }
        }
    }
}

@Test func patternsKeepTheirEarlierDrawing() throws {
    // Smooth samples at pixel centers, by hand: 200% puts pixel 0 at texel −0.25 and pixel 1 at texel 0.25.
    let stripes = Pattern(name: "Stripes", width: 2, height: 1, rgba8: Data([0, 0, 0, 255, 255, 255, 255, 255]))
    var fill = PatternFill(pattern: stripes, scale: 2)
    fill.placement.usesPixelGrid = nil
    let earlier = fill.sampler()
    for (x, value) in [Float(0.25), 0.25, 0.75, 0.75].enumerated() { #expect(earlier.pixel(at: IntPoint(x: x, y: 0)).x == value) }
    fill.placement.usesPixelGrid = true
    let current = fill.sampler()
    for (x, value) in [0, 128.0 / 255, 1, 128.0 / 255].enumerated() {
        #expect(abs(current.pixel(at: IntPoint(x: x, y: 0)).x - Float(value)) < 0.003)
    }
    #expect(fill.drawsOnPixelGrid)

    let base = PatternFill(pattern: noise(alpha: true), offset: SIMD2(-2, 5))
    var fractional = base, diagonal = base
    fractional.offset = SIMD2(0.25, -1.625)
    diagonal.scale = 1.75
    diagonal.angle = 33
    var oldDiagonal = diagonal
    oldDiagonal.placement.usesPixelGrid = nil
    #expect(oldDiagonal.sampler().turn == nil)
    #expect(diagonal.drawsOnPixelGrid)
    // Aligned 100% tiles and stretched ones read the same samples either way.
    for same in [base, fractional, base.applying(CGAffineTransform(scaleX: 2, y: 1))] {
        var old = same
        old.placement.usesPixelGrid = nil
        #expect(!same.drawsOnPixelGrid)
        let a = same.sampler(), b = old.sampler()
        for y in 0..<14 { for x in 0..<20 { #expect(a.pixel(at: IntPoint(x: x, y: y)) == b.pixel(at: IntPoint(x: x, y: y))) } }
    }
}

/// A transform can enlarge a tile far beyond what a panel sets. Repeats too large to place are sampled smoothly.
@Test func hugePatternPlacementsDrawWithoutResizing() throws {
    let huge = CGAffineTransform(scaleX: 1e8, y: 1e8)
    for (side, overlay) in [(4, false), (4, true), (3, false), (1, false), (1, true)] {
        let tile = Pattern(name: "White", width: side, height: side, rgba8: Data(repeating: 255, count: side * side * 4))
        for angle in [90.0, 180, 0, 30] {
            let fill = PatternFill(pattern: tile, scale: 10, angle: angle).applying(huge)
            #expect(fill.isValid)
            #expect(fill.sampler().turn == nil)
            let doc = document(fill, overlay: overlay, size: IntSize(width: 2, height: 2)), cpu = CPUComposite(doc)
            for (index, pixel) in try Compositor().samplePrecise(doc, in: doc.bounds).colors.enumerated() {
                expectPixel(pixel, .one, tolerance: 0.0001)
                expectPixel(cpu.pixel(at: IntPoint(x: index % 2, y: index / 2)), .one, tolerance: 0.0001)
            }
        }
    }
    // The longest tile a panel can enlarge still lands on whole pixels.
    let long = Pattern(name: "Long", width: 16384, height: 256, rgba8: Data(repeating: 255, count: 16384 * 256 * 4))
    let turn = PatternFill(pattern: long, scale: 10, angle: 90).sampler(loadsPixels: false).turn
    #expect(turn?.size == SIMD2(2560, 163_840))
}

/// The zoomed-out canvas shows the averages of the pixels that a file or a full view gets, down to fine bars whose
/// pixels form wide bands.
@Test(arguments: [2, 4, 8], [false, true])
func zoomedOutPatternsShowTheFullView(factor: Int, overlay: Bool) throws {
    func bars(_ width: Int) -> Pattern {
        var bytes = Data()
        for x in 0..<width { bytes.append(contentsOf: x < width / 2 ? [0, 0, 0, 255] : [255, 255, 255, 255]) }
        return Pattern(name: "Bars", width: width, height: 1, rgba8: bytes)
    }
    let rect = IntRect(x: 1040, y: 1040, width: 128, height: 128), compositor = Compositor()
    for (width, scale, angle) in [(31, 0.75, 0.0), (31, 0.75, 90), (31, 0.75, 180), (31, 0.75, 30), (31, 0.25, 45), (31, 0.51, 270), (2, 0.51, 0), (400, 3, 90)] {
        let doc = document(PatternFill(pattern: bars(width), scale: scale, angle: angle), overlay: overlay, size: IntSize(width: 1200, height: 1200))
        let target = CanvasTarget(rect: rect, grid: DisplayGrid(factor: factor)), side = 128 / factor
        let view = try readPrivateDrawable(try compositor.renderForDisplay(doc, dirty: nil, target: target), compositor: compositor)
        let full = try compositor.samplePrecise(doc, in: rect).colors
        var worst: Float = 0
        for y in 0..<side {
            for x in 0..<side {
                var average: Float = 0
                for j in 0..<factor { for i in 0..<factor { average += full[(factor * y + j) * 128 + factor * x + i].x } }
                worst = max(worst, abs(average / Float(factor * factor) - view.pixel(x, y).x))
            }
        }
        #expect(worst < 0.003, "\(width) \(scale) \(angle)")
    }
}

/// A cell at the right or bottom edge averages only the pixels that are on the canvas.
@Test(arguments: frameBackends, [false, true])
func partialCellsOfAZoomedOutPatternStayOnTheCanvas(backend: String, overlay: Bool) throws {
    let context = try MetalContext(frameBackend: backend)
    if backend == "metal4" { try #require(context.metal4Frames != nil) }
    func view(_ doc: Document, _ factor: Int) throws -> PixelBuffer {
        let compositor = Compositor(context: context), target = CanvasTarget(rect: doc.bounds, grid: DisplayGrid(factor: factor))
        return try readPrivateDrawable(try compositor.renderForDisplay(doc, dirty: nil, target: target), compositor: compositor)
    }
    let bar = Data([255, 255, 255, 255] + [0, 0, 0, 255] + [0, 0, 0, 255] + [0, 0, 0, 255])
    for (length, shade) in [(64, 0.25), (65, 1), (66, 0.5), (67, 1.0 / 3)] as [(Int, Float)] {
        let columns = PatternFill(pattern: Pattern(name: "Columns", width: 4, height: 1, rgba8: bar))
        let wide = try view(document(columns, overlay: overlay, size: IntSize(width: length, height: 8)), 4)
        #expect(abs(wide.pixel(wide.width - 1, 1).x - shade) < 0.001 && wide.pixel(wide.width - 1, 1).w == 1, "width \(length)")
        let rows = PatternFill(pattern: Pattern(name: "Rows", width: 1, height: 4, rgba8: bar))
        let tall = try view(document(rows, overlay: overlay, size: IntSize(width: 8, height: length)), 4)
        #expect(abs(tall.pixel(1, tall.height - 1).x - shade) < 0.001, "height \(length)")
    }
    // Every way of reading a pattern, down to corners where both sides are partial.
    let long = Pattern(name: "Bars", width: 400, height: 1, rgba8: Data((0..<400).flatMap { x -> [UInt8] in x % 7 < 3 ? [0, 0, 0, 255] : [255, 255, 255, 255] }))
    let fills = [(noise(), 1, 0), (noise(), 0.75, 30), (noise(), 0.6, 90), (noise(), 2.3, 20), (long, 3, 90)].map {
        PatternFill(pattern: $0.0, scale: $0.1, angle: $0.2, offset: SIMD2(2.25, -1.5))
    }
    for (factor, size) in [(2, IntSize(width: 33, height: 31)), (4, IntSize(width: 35, height: 29)), (8, IntSize(width: 71, height: 67)),
                           (16, IntSize(width: 69, height: 71)), (16, IntSize(width: 76, height: 77))] {
        for (index, fill) in fills.enumerated() {
            let doc = document(fill, overlay: overlay, size: size), reduced = try view(doc, factor), cpu = CPUComposite(doc)
            let sampler = fill.sampler(footprint: factor)
            for y in 0..<reduced.height {
                for x in 0..<reduced.width where x == reduced.width - 1 || y == reduced.height - 1 {
                    let cell = IntRect(x: x * factor, y: y * factor, width: factor, height: factor), seen = cell.intersection(doc.bounds)
                    let actual = reduced.pixel(x, y), reference = sampler.pixel(over: seen)
                    #expect(simd_reduce_max(simd_abs(actual - reference)) < 0.002, "CPU \(index) \(factor) \(x) \(y)")
                    // A side of more than 8 pixels is estimated, and a smooth pattern reads a smaller level in such a view.
                    guard seen.width <= 8, seen.height <= 8, factor <= 8 || index > 0 else { continue }
                    var average = SIMD4<Float>.zero
                    for j in seen.y..<seen.maxY { for i in seen.x..<seen.maxX { average += cpu.pixel(at: IntPoint(x: i, y: j)) } }
                    #expect(simd_reduce_max(simd_abs(actual - average / Float(seen.area))) < 0.002, "\(index) \(factor) \(x) \(y)")
                }
            }
        }
    }
}

/// The pattern's pixels on the grid, blended as the layer's mode, Fill and both blending settings say. Every way of reading a
/// pattern has a kernel of its own for this, in full and zoomed-out views.
@Test(arguments: [BlendMode.multiply, .linearDodge, .luminosity], [1, 2, 8])
func placedOverlaysBlendWithTheirLayer(mode: BlendMode, factor: Int) throws {
    let ground = SIMD3<Float>(0.8, 0.6, 0.4), paint = SIMD3<Float>(0.3, 0.55, 0.9), over = SIMD3<Float>(0.2, 0.9, 0.6)
    func solid(_ color: SIMD3<Float>) -> Layer { Layer(name: "Solid", content: .solidColor(RGBA(r: color.x, g: color.y, b: color.z))) }
    func overlaid(_ color: SIMD3<Float>, _ pattern: SIMD4<Float>) -> SIMD3<Float> {
        let result = BlendMath.composite(src: pattern * 0.7, dst: SIMD4(color, 1), mode: .screen, opacity: 1, dissolveNoise: 0)
        return SIMD3(result.x, result.y, result.z)
    }
    func clipped(_ color: SIMD3<Float>) -> SIMD3<Float> { (color + over) / 2 }
    func blended(_ color: SIMD3<Float>) -> SIMD3<Float> {
        if let neutral = mode.fillNeutral { return BlendMath.blendColor(ground, neutral + (color - neutral) * 0.6, mode) }
        return ground + (BlendMath.blendColor(ground, color, mode) - ground) * 0.6
    }
    let large = noise(alpha: true, width: 500, height: 420), small = noise(alpha: true), compositor = Compositor()
    for (pattern, scale, angle, usesGrid) in [(small, 0.33, 0.0, true), (small, 1.5, 0, true), (noise(), 0.77, -90, true), (small, 0.5, 30, true),
                                              (small, 2, 180, true), (small, 2.6, 20, true), (large, 2.5, -90, true), (small, 0.77, 30, nil)] as [(Pattern, Double, Double, Bool?)] {
        var fill = PatternFill(pattern: pattern, scale: scale, angle: angle, offset: SIMD2(2.25, -1.5))
        fill.placement.usesPixelGrid = usesGrid
        let sampler = fill.sampler(footprint: factor)
        for (clipsAsGroup, effectsAsGroup) in [(true, false), (false, false), (true, true), (false, true)] {
            var base = solid(paint), clip = solid(over)
            (base.blendMode, base.fillOpacity, clip.isClippingMask, clip.opacity) = (mode, 0.6, true, 0.5)
            (base.blendsClippedLayersAsGroup, base.blendsInteriorEffectsAsGroup) = (clipsAsGroup, effectsAsGroup)
            var effect = PatternOverlayEffect(fill: fill)
            (effect.blendMode, effect.opacity) = (.screen, 0.7)
            base.style = LayerStyle()
            base.style?.patternOverlay = effect
            let side = 24 * factor, doc = Document(size: IntSize(width: side, height: side), pixelFormat: .rgba32f, layers: [solid(ground), base, clip])
            let target = CanvasTarget(rect: doc.bounds, grid: DisplayGrid(factor: factor)), cpu = CPUComposite(doc)
            let gpu = factor == 1 ? try compositor.samplePrecise(doc, in: doc.bounds).colors : []
            let view = factor == 1 ? nil : try readPrivateDrawable(try compositor.renderForDisplay(doc, dirty: nil, target: target), compositor: compositor)
            var worst: Float = 0
            for y in 0..<24 {
                for x in 0..<24 {
                    let pixel = sampler.pixel(at: SIMD2(Double(x) + 0.5, Double(y) + 0.5) * Double(factor))
                    let expected = switch (clipsAsGroup, effectsAsGroup) {
                    case (true, false): overlaid(blended(clipped(paint)), pixel)
                    case (false, false): overlaid(clipped(blended(paint)), pixel)
                    case (true, true): blended(overlaid(clipped(paint), pixel))
                    case (false, true): clipped(blended(overlaid(paint, pixel)))
                    }
                    let metal = view?.pixel(x, y) ?? gpu[y * 24 + x]
                    worst = max(worst, simd_reduce_max(simd_abs(metal - SIMD4(expected, 1))))
                    if factor == 1 { worst = max(worst, simd_reduce_max(simd_abs(cpu.pixel(at: IntPoint(x: x, y: y)) - SIMD4(expected, 1)))) }
                }
            }
            #expect(worst < 0.002, "\(scale) \(angle), clips \(clipsAsGroup), effects \(effectsAsGroup): \(worst)")
        }
    }
}

private struct Reduced: Sendable {
    let scale, angle, x, y: Double
    /// Codes of red in row 2 of the view, for cells of 2, 4, 8 and 16 pixels.
    let codes: [[Float]]
}

// Measured before patterns were placed on whole pixels.
private let reduced = [
    Reduced(scale: 1, angle: 0, x: 3.5, y: 2, codes: [
        [141.00, 143.50, 97.00, 108.00, 103.00],
        [140.61, 133.30, 88.58, 140.61, 133.30],
        [121.15, 121.15, 121.15, 121.15, 121.15],
        [121.15, 121.15, 121.15, 121.15, 121.15]
    ]),
    Reduced(scale: 0.33, angle: 0, x: 2.25, y: -1.5, codes: [
        [121.03, 122.28, 121.52, 121.95, 122.00],
        [121.15, 121.15, 121.15, 121.15, 121.15],
        [121.15, 121.15, 121.15, 121.15, 121.15],
        [121.15, 121.15, 121.15, 121.15, 121.15]
    ]),
    Reduced(scale: 0.85, angle: 30, x: -0.5, y: 3.75, codes: [
        [95.12, 114.99, 121.28, 90.34, 177.82],
        [136.40, 118.22, 127.59, 130.87, 123.39],
        [121.15, 121.15, 121.15, 121.15, 121.15],
        [121.15, 121.15, 121.15, 121.15, 121.15]
    ]),
    Reduced(scale: 0.75, angle: -90, x: 0, y: 0, codes: [
        [75.38, 91.37, 136.38, 115.41, 75.96],
        [134.07, 115.00, 131.13, 117.94, 128.20],
        [121.15, 121.15, 121.15, 121.15, 121.15],
        [121.15, 121.15, 121.15, 121.15, 121.15]
    ]),
    Reduced(scale: 2, angle: 90, x: 1, y: 2, codes: [
        [164.50, 176.50, 173.50, 170.50, 167.50],
        [104.75, 142.50, 111.50, 128.50, 97.50],
        [111.85, 119.85, 119.85, 111.85, 127.85],
        [121.15, 121.15, 121.15, 121.15, 121.15]
    ]),
    Reduced(scale: 6, angle: 20, x: 3, y: -2, codes: [
        [117.19, 86.55, 72.79, 72.81, 88.00],
        [132.07, 135.85, 162.45, 95.19, 56.03],
        [173.70, 111.12, 58.80, 119.75, 162.38],
        [152.88, 138.10, 146.31, 90.09, 112.87]
    ])
]

/// Documents without the pixel grid keep their single smooth sample in every zoomed-out view.
@Test(arguments: reduced.indices, [false, true])
func earlierPatternsKeepTheirZoomedOutView(index: Int, overlay: Bool) throws {
    let sample = reduced[index], compositor = Compositor()
    var fill = PatternFill(pattern: noise(), scale: sample.scale, angle: sample.angle, offset: SIMD2(sample.x, sample.y))
    fill.placement.usesPixelGrid = nil
    let doc = document(fill, overlay: overlay, size: IntSize(width: 128, height: 128))
    for (factor, codes) in zip([2, 4, 8, 16], sample.codes) {
        let target = CanvasTarget(rect: doc.bounds, grid: DisplayGrid(factor: factor))
        let view = try readPrivateDrawable(try compositor.renderForDisplay(doc, dirty: nil, target: target), compositor: compositor)
        let sampler = fill.sampler(footprint: factor)
        for (x, code) in codes.enumerated() {
            let center = SIMD2(Double(x) + 0.5, 2.5) * Double(factor)
            #expect(abs(sampler.pixel(at: center).x * 255 - code) < 0.01, "CPU \(factor) \(x)")
            #expect(abs(view.pixel(x, 2).x * 255 - code) < 0.2, "Metal \(factor) \(x)")
        }
    }
}

/// The two enlarged turns measured in stored pictures, using synthetic texels at the same positions.
/// The large intermediate tiles are read through the resize tables even on an oblique turn.
@Test(arguments: [false, true])
func enlargedPatternsResizeBeforeAnObliqueTurn(overlay: Bool) throws {
    let tile = noise(width: 946, height: 946)
    let compositor = Compositor()
    for (scale, angle, x, y, red) in [
        (1.5, 30.0, 330, 204, [220, 221, 117, 33, 93, 169, 191, 156]),
        (1.5, 30.0, -10, -20, [164, 88, 97, 159, 94, 94, 213, 243]),
        (3.63, -30.85, 28, 19, [88, 91, 105, 115, 208, 174, 122, 79])
    ] {
        let fill = PatternFill(pattern: tile, scale: scale, angle: angle, offset: SIMD2(-Double(x), -Double(y)))
        let doc = document(fill, overlay: overlay, size: IntSize(width: red.count, height: 1))
        let cpu = CPUComposite(doc)
        let gpu = try compositor.samplePrecise(doc, in: doc.bounds).colors
        #expect(fill.sampler().turn?.enlarges == true)
        for (i, code) in red.enumerated() {
            let value = cpu.pixel(at: IntPoint(x: i, y: 0))
            #expect(abs(value.x * 255 - Float(code)) < 0.51)
            expectPixel(gpu[i], value, tolerance: 0.0006)
        }
    }
}

/// Nonuniformly stretching an enlarged oblique pattern switches it from the turned pixel grid to the
/// smooth periodic pyramid while preserving repeat phase identically across CPU and both Metal backends.
@Test(arguments: frameBackends)
func nonuniformlyStretchedTurnedPatternAgreesAcrossBackends(backend: String) throws {
    let context = try MetalContext(frameBackend: backend)
    if backend == "metal4" { try #require(context.metal4Frames != nil) }
    let pattern = Pattern(name: "Lattice", width: 3, height: 2, rgba8: Data([
        255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255,
        128, 0, 0, 255, 0, 128, 0, 255, 0, 0, 128, 255
    ]))
    let fill = PatternFill(pattern: pattern, scale: 1.33, angle: 13, offset: SIMD2(1, -3))
    let stretched = fill.applying(CGAffineTransform(scaleX: 3, y: 5))
    var smooth = fill
    smooth.placement.usesPixelGrid = nil
    #expect(fill.drawsOnPixelGrid)
    #expect(!stretched.drawsOnPixelGrid)

    let compositor = Compositor(context: context)
    let beforeDoc = Document(size: IntSize(width: 32, height: 20), pixelFormat: .rgba32f,
                             layers: [Layer(name: "Fill", content: .patternFill(fill))])
    let afterDoc = Document(size: IntSize(width: 96, height: 100), pixelFormat: .rgba32f,
                            layers: [Layer(name: "Fill", content: .patternFill(stretched))])
    let smoothDoc = Document(size: IntSize(width: 32, height: 20), pixelFormat: .rgba32f,
                             layers: [Layer(name: "Smooth", content: .patternFill(smooth))])

    let src = IntPoint(x: 13, y: 6), dst = IntPoint(x: src.x * 3 + 1, y: src.y * 5 + 2)
    let beforeCPU = CPUComposite(beforeDoc).pixel(at: src)
    let afterCPU = CPUComposite(afterDoc).pixel(at: dst)
    let smoothCPU = CPUComposite(smoothDoc).pixel(at: src)
    expectPixel(afterCPU, smoothCPU, tolerance: 0.000002)

    let beforeGPU = try compositor.samplePrecise(beforeDoc, in: IntRect(x: src.x, y: src.y, width: 1, height: 1)).colors[0]
    let afterGPU = try compositor.samplePrecise(afterDoc, in: IntRect(x: dst.x, y: dst.y, width: 1, height: 1)).colors[0]
    expectPixel(beforeGPU, beforeCPU, tolerance: 0.0001)
    expectPixel(afterGPU, afterCPU, tolerance: 0.0001)

    let beforeDisplay = try readPrivateDrawable(
        try compositor.renderForDisplay(beforeDoc, dirty: nil, target: CanvasTarget(rect: beforeDoc.bounds, grid: .full)),
        compositor: compositor)
    let afterDisplay = try readPrivateDrawable(
        try compositor.renderForDisplay(afterDoc, dirty: nil, target: CanvasTarget(rect: afterDoc.bounds, grid: .full)),
        compositor: compositor)
    expectPixel(beforeDisplay.pixel(src.x, src.y), beforeCPU, tolerance: 0.001)
    expectPixel(afterDisplay.pixel(dst.x, dst.y), afterCPU, tolerance: 0.001)
}
