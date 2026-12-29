import CoreGraphics
import Foundation
import simd
import Testing
@testable import ChromaCore
@testable import ChromaIO

private func noise(_ width: Int, _ height: Int) -> Pattern {
    var bytes = Data()
    for y in 0..<height {
        for x in 0..<width {
            let code = UInt8(truncatingIfNeeded: x * 37 + y * 91 + x * y * 29)
            bytes.append(contentsOf: [code, code, code, 255])
        }
    }
    return Pattern(name: "Noise", width: width, height: height, rgba8: bytes)
}

/// What decides the pixels of a placement, without drawing them.
private struct Choices: Equatable {
    let axes: simd_double2x2, offset: SIMD2<Double>, source: PatternFillSource
    let size: SIMD2<Int32>?, start: SIMD2<Int32>?, angle: SIMD4<Int64>?, quarters: Int32?

    init(_ fill: PatternFill) {
        let sampler = fill.sampler(loadsPixels: false)
        axes = sampler.axes
        offset = sampler.offset
        source = sampler.firstSource
        size = sampler.turn?.size
        start = sampler.turn?.start
        angle = sampler.turn?.angle
        quarters = sampler.turn?.quarters
    }

    /// The smooth sampler has no choices to lose, so its axes only have to stay close.
    static func == (a: Self, b: Self) -> Bool {
        let smooth = if case .pyramid = a.source { true } else { false }
        return (smooth ? simd_almost_equal_elements(a.axes, b.axes, 1e-9) : a.axes == b.axes) && a.offset == b.offset
            && a.source == b.source && a.size == b.size && a.start == b.start && a.angle == b.angle && a.quarters == b.quarters
    }
}

/// A fixed sequence, so a failure comes back.
private struct Numbers: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}

private func fill(_ layer: Layer?) -> PatternFill? {
    if case .patternFill(let fill)? = layer?.content { return fill }
    return nil
}

/// Every whole percent and whole degree on the pixel grid, as a fill and as an overlay.
@Test(arguments: ["psd", "psb", "chroma"], [IntSize(width: 10, height: 6), IntSize(width: 7, height: 9)])
func everyWholePlacementSurvivesASavedCopy(fileExtension: String, size: IntSize) throws {
    let storage = PatternFillPixels(noise(size.width, size.height))
    var placements: [(Int, Int)] = []
    for percent in 1...100 { for degrees in 0..<360 { placements.append((percent, degrees)) } }
    for percent in stride(from: 101, through: 1000, by: 1) { for degrees in [0, 90, 180, 270] { placements.append((percent, degrees)) } }
    let count = 4000
    try withIOTestDirectory { directory in
        for first in stride(from: 0, to: placements.count, by: count) {
            let layers = placements[first..<min(first + count, placements.count)].map { percent, degrees in
                var value = PatternFill(storage: storage, placement: PatternFill.Placement(
                    scale: Double(percent) / 100, angle: Double(degrees), offset: SIMD2(0.5, -2), linkWithLayer: true))
                var layer = Layer(name: "", content: .patternFill(value))
                value.angle -= 180
                layer.style = LayerStyle()
                layer.style?.patternOverlay = PatternOverlayEffect(fill: value)
                return layer
            }
            let document = Document(size: IntSize(width: 1, height: 1), layers: layers)
            let url = directory.appendingPathComponent("placements.\(fileExtension)")
            if fileExtension == "chroma" {
                try DocumentIO.writeNative(document, to: url)
            } else {
                try DocumentIO.writePSD(document, flattened: PixelBuffer(width: 1, height: 1), to: url)
            }
            let opened = try DocumentIO.read(from: url).layers
            try #require(opened.count == layers.count)
            var moved: [String] = []
            for (before, after) in zip(layers, opened) {
                guard let a = fill(before), let b = fill(after), let c = before.style?.patternOverlay?.fill,
                      let d = after.style?.patternOverlay?.fill else { moved.append("lost"); continue }
                if Choices(a) != Choices(b) { moved.append("fill \(a.scale) \(a.angle)") }
                if Choices(c) != Choices(d) { moved.append("overlay \(c.scale) \(c.angle)") }
            }
            #expect(moved.isEmpty, "\(moved.count): \(moved.prefix(5))")
        }
    }
}

/// Values between and right at the steps that placements count in, and both ends of the scale at every whole degree,
/// through three generations of copies.
@Test(arguments: ["psd", "psb", "chroma"])
func unusualPlacementsSurviveThreeSavedCopies(fileExtension: String) throws {
    var random = Numbers(state: 283)
    let storages = [(40, 40), (3, 1), (7, 9)].map { PatternFillPixels(noise($0.0, $0.1)) }
    var placements: [(Double, Double)] = [(0.83332999949999, 90), (0.75, 270.00049999), (0.75, 44.99999999999999), (0.7, 337.4995), (0.7, 200.000005)]
    for degrees in 0..<360 { placements += [(0.01, Double(degrees)), (10, Double(degrees))] }
    for _ in 0..<1500 {
        let scale = Double.random(in: 0.01...1.2, using: &random), angle = Double.random(in: 0...360, using: &random)
        // Halfway between two steps, and one rounding step to either side.
        let halfScale = ((scale * 1.024e9).rounded() + 0.5) / 1.024e9, halfAngle = ((angle * 1e5).rounded() + 0.5) / 1e5
        placements += [(scale, angle), (halfScale, (angle / 90).rounded() * 90), (halfScale.nextUp, halfAngle), (halfScale.nextDown, halfAngle.nextDown),
                       ((scale * 40).rounded() / 40 + 0.0125, halfAngle.nextUp)]
    }
    let layers = placements.enumerated().map { index, value in
        var fill = PatternFill(storage: storages[index % 3], placement: PatternFill.Placement(
            scale: min(max(value.0, 0.01), 10), angle: value.1, offset: SIMD2(Double.random(in: -3...3, using: &random), 0.49999), linkWithLayer: true))
        var layer = Layer(name: "", content: .patternFill(fill))
        if index % 5 == 0 { fill = fill.applying(CGAffineTransform(rotationAngle: Double(index))) }
        layer.style = LayerStyle()
        layer.style?.patternOverlay = PatternOverlayEffect(fill: fill)
        return layer
    }
    var document = Document(size: IntSize(width: 1, height: 1), layers: layers)
    try withIOTestDirectory { directory in
        for generation in 1...3 {
            let url = directory.appendingPathComponent("\(generation).\(fileExtension)")
            if fileExtension == "chroma" {
                try DocumentIO.writeNative(document, to: url)
            } else {
                try DocumentIO.writePSD(document, flattened: PixelBuffer(width: 1, height: 1), to: url)
            }
            document = try DocumentIO.read(from: url)
            try #require(document.layers.count == layers.count)
            var moved: [String] = []
            for (before, after) in zip(layers, document.layers) {
                guard let a = fill(before), let b = fill(after), let c = before.style?.patternOverlay?.fill,
                      let d = after.style?.patternOverlay?.fill else { moved.append("lost"); continue }
                if Choices(a) != Choices(b) { moved.append("fill \(a.scale) \(a.angle)") }
                if Choices(c) != Choices(d) { moved.append("overlay \(c.scale) \(c.angle)") }
            }
            #expect(moved.isEmpty, "generation \(generation), \(moved.count): \(moved.prefix(5))")
        }
    }
}

/// Canvas edits and free turns that a file holds as one angle and scale must not choose another way to draw.
@Test(arguments: ["psd", "psb", "chroma"])
func editedPlacementsSurviveASavedCopy(fileExtension: String) throws {
    let quarter = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 32, ty: 0)
    let half = CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: 32, ty: 32)
    let edits = [quarter, half, half.concatenating(quarter), CGAffineTransform(rotationAngle: -.pi / 4), CGAffineTransform(rotationAngle: 0.3).scaledBy(x: 0.7, y: 0.7)]
    var layers: [Layer] = []
    for (scale, angle) in [(1.0, 0.0), (0.75, 0), (0.75, 45), (0.5, 30), (1, 90), (1.5, 0)] {
        for offset in [SIMD2<Double>.zero, SIMD2(0.5, 0.5)] {
            for edit in edits {
                let value = PatternFill(pattern: noise(8, 6), scale: scale, angle: angle, offset: offset).applying(edit)
                var layer = Layer(name: "\(scale) \(angle) \(offset) \(edit)", content: .patternFill(value))
                layer.style = LayerStyle()
                layer.style?.patternOverlay = PatternOverlayEffect(fill: value)
                layers.append(layer)
            }
        }
    }
    let document = Document(size: IntSize(width: 32, height: 32), layers: layers)
    try withIOTestDirectory { directory in
        let url = directory.appendingPathComponent("edited.\(fileExtension)")
        if fileExtension == "chroma" {
            try DocumentIO.writeNative(document, to: url)
        } else {
            try DocumentIO.writePSD(document, flattened: PixelBuffer(width: 32, height: 32), to: url)
        }
        for (before, after) in zip(layers, try DocumentIO.read(from: url).layers) {
            for (a, b) in [(fill(before), fill(after)), (before.style?.patternOverlay?.fill, after.style?.patternOverlay?.fill)] {
                let a = try #require(a).sampler(), b = try #require(b).sampler()
                var worst: Float = 0
                for y in 0..<32 {
                    for x in 0..<32 {
                        let p = IntPoint(x: x, y: y)
                        worst = max(worst, simd_reduce_max(simd_abs(a.pixel(at: p) - b.pixel(at: p))))
                    }
                }
                #expect(worst < 0.0001, "\(before.name)")
            }
        }
    }
}

/// Quarter turns either way fit the standard fields, which other apps read too.
@Test func plainQuarterTurnsNeedNoExtraGeometry() throws {
    try withIOTestDirectory { directory in
        for angle in [-180.0, -90, 0, 90, 180, 270, 360] {
            let authored = PatternFill(pattern: noise(10, 6), scale: 0.75, angle: angle)
            var layer = Layer(name: "", content: .patternFill(authored))
            layer.style = LayerStyle()
            layer.style?.patternOverlay = PatternOverlayEffect(fill: authored)
            let document = Document(size: IntSize(width: 1, height: 1), layers: [layer]), url = directory.appendingPathComponent("a.psd")
            try DocumentIO.writePSD(document, flattened: PixelBuffer(width: 1, height: 1), to: url)
            #expect(try Data(contentsOf: url).range(of: Data("chromaPatternGeometry".utf8)) == nil, "\(angle)")
            let copy = try DocumentIO.read(from: url).layers.first
            #expect(try Choices(#require(fill(copy))) == Choices(authored), "\(angle)")
            #expect(try Choices(#require(copy?.style?.patternOverlay?.fill)) == Choices(authored), "\(angle)")
        }
    }
}
