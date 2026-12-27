import CoreGraphics
import Foundation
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
           red: [87, 168, 109, 191, 97, 120, 139, 87, 87, 168, 109, 191, 97, 120, 139, 87, 87, 168, 109, 191],
           green: [245, 81, 150, 172, 79, 113, 170, 245, 245, 81, 150, 172, 79, 113, 170, 245, 245, 81, 150, 172]),
    Placed(scale: 0.4, angle: 65, x: 4, y: 1,
           red: [130, 170, 122, 164, 77, 101, 115, 103, 38, 139, 124, 144, 153, 128, 99, 122, 164, 116, 129, 126],
           green: [133, 130, 128, 59, 112, 99, 116, 106, 139, 145, 150, 121, 150, 125, 135, 97, 116, 124, 92, 90]),
    Placed(scale: 1.5, angle: 90, x: 0, y: 0,
           red: [137, 108, 79, 78, 45, 55, 146, 197, 176, 131, 85, 52, 53, 136, 205, 137, 108, 79, 78, 45],
           green: [142, 170, 169, 112, 112, 112, 53, 36, 103, 171, 112, 46, 105, 167, 184, 142, 170, 169, 112, 112]),
    Placed(scale: 2, angle: 180, x: 3, y: 2,
           red: [108, 161, 181, 181, 200, 196, 165, 115, 78, 76, 124, 167, 132, 44, 4, 48, 118, 168, 197, 196],
           green: [95, 77, 72, 72, 71, 57, 94, 167, 206, 192, 162, 143, 126, 107, 90, 71, 41, 27, 66, 139]),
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
    let stored = fill.storage.level(.turned(halvings: 0, scale: 2.5, quarters: 3))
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

    // Aligned 100% tiles, enlarged diagonal ones and stretched ones read the same samples either way.
    let base = PatternFill(pattern: noise(alpha: true), offset: SIMD2(-2, 5))
    var fractional = base, diagonal = base
    fractional.offset = SIMD2(0.25, -1.625)
    diagonal.scale = 1.75
    diagonal.angle = 33
    for same in [base, fractional, diagonal, base.applying(CGAffineTransform(scaleX: 2, y: 1))] {
        var old = same
        old.placement.usesPixelGrid = nil
        #expect(!same.drawsOnPixelGrid)
        let a = same.sampler(), b = old.sampler()
        for y in 0..<14 { for x in 0..<20 { #expect(a.pixel(at: IntPoint(x: x, y: y)) == b.pixel(at: IntPoint(x: x, y: y))) } }
    }
}
