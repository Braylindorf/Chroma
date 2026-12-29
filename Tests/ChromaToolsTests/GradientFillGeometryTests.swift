import ChromaCore
import CoreGraphics
import simd
import Testing
@testable import ChromaTools

@Test(arguments: [0.0, 30, 45, 90, 135])
func gradientFillTransformsTheTwoLinearPixelEndpoints(angle: Double) {
    let old = IntRect(x: 0, y: 0, width: 128, height: 64)
    var fill = GradientFill(angle: angle)
    fill.usesPixelLine = true
    let layer = Layer(name: "Gradient", content: .gradientFill(fill))
    let before = fill.sampler(in: old, for: layer)
    // Rotate 45° and scale by √2, rotate a quarter turn, and scale nonuniformly.
    // Each mapping takes pixel centers to pixel centers.
    let cases: [(IntRect, CGAffineTransform)] = [
        (.init(x: 0, y: 0, width: 193, height: 193), .init(a: 1, b: 1, c: -1, d: 1, tx: 64.5, ty: 0.5)),
        (.init(x: 0, y: 0, width: 64, height: 128), .init(a: 0, b: 1, c: -1, d: 0, tx: 64, ty: 0)),
        (.init(x: 0, y: 0, width: 256, height: 192), .init(a: 2, b: 0, c: 0, d: 3, tx: 0.5, ty: 0))
    ]
    for (new, transform) in cases {
        let output = fill.applying(transform, from: old, to: new)
        let after = output.sampler(in: new, for: layer)
        for p in [IntPoint(x: 32, y: 16), IntPoint(x: 64, y: 32), IntPoint(x: 96, y: 48)] {
            let q = CGPoint(x: Double(p.x) + 0.5, y: Double(p.y) + 0.5).applying(transform)
            let target = IntPoint(x: Int(q.x), y: Int(q.y))
            #expect(abs(before.color(at: p).r - after.color(at: target).r) < 0.00001)
        }
    }
}

@Test(arguments: GradientStyle.allCases)
func gradientFillCanvasGeometry(style: GradientStyle) throws {
    let size = IntSize(width: 32, height: 20)
    let fill = GradientFill(style: style, angle: 31, scale: 1.1, offset: SIMD2(0.125, -0.1))
    let layer = Layer(name: "Gradient Fill", content: .gradientFill(fill))
    let doc = Document(size: size, pixelFormat: .rgba32f, layers: [layer])
    let before = CPUComposite(doc)
    let crop = IntRect(x: 4, y: 2, width: 22, height: 14)
    let cropped = ImageOps.crop(doc, to: crop)
    let enlarged = ImageOps.resizeCanvas(doc, to: IntSize(width: 40, height: 28), anchor: .center, fill: nil)
    let resized = ImageOps.resizeImage(doc, to: IntSize(width: 96, height: 60), interpolation: .nearestNeighbor)
    let mirrored = ImageOps.flipCanvas(doc, horizontal: true)
    let flippedLayer = ImageOps.flipLayer(doc, layer.id, horizontal: false)
    let rotated = ImageOps.rotateCanvas(doc, .clockwise90)
    let rotatedLayer = ImageOps.rotateLayer(doc, layer.id, degrees: 90, interpolation: .nearestNeighbor)
    let cases: [(Document, (IntPoint) -> IntPoint)] = [
        (cropped, { $0 - crop.origin }),
        (enlarged, { $0 + IntPoint(x: 4, y: 4) }),
        (resized, { IntPoint(x: $0.x * 3 + 1, y: $0.y * 3 + 1) }),
        (mirrored, { IntPoint(x: size.width - 1 - $0.x, y: $0.y) }),
        (flippedLayer, { IntPoint(x: $0.x, y: size.height - 1 - $0.y) }),
        (rotated, { IntPoint(x: size.height - 1 - $0.y, y: $0.x) }),
        (rotatedLayer, { IntPoint(x: 25 - $0.y, y: $0.x - 6) })
    ]
    for (output, destination) in cases {
        guard case .gradientFill(var actual)? = output.layer(layer.id)?.content else {
            Issue.record("Expected a live gradient")
            continue
        }
        #expect(actual.usesCoverageDrawing == true)
        let after = CPUComposite(output)
        for y in 2..<16 {
            for x in 6..<26 {
                let point = IntPoint(x: x, y: y)
                // The center pixel has no direction and the angle seam has two equivalent ends.
                let expected = before.pixel(at: point).x
                if style == .angle && (point == IntPoint(x: 20, y: 8) || expected < 0.00001 || expected > 0.99999) { continue }
                #expect(abs(after.pixel(at: destination(point)).x - expected) < 0.000003)
            }
        }
        actual.angle += 5
        var fresh = GradientFill(style: style, angle: actual.angle, scale: actual.scale, offset: actual.offset)
        fresh.reflectedAngle = actual.reflectedAngle
        var edited = output
        edited.updateLayer(layer.id) { $0.content = .gradientFill(actual) }
        var reference = output
        reference.updateLayer(layer.id) { $0.content = .gradientFill(fresh) }
        let a = CPUComposite(edited), b = CPUComposite(reference)
        for y in 0..<output.size.height {
            for x in 0..<output.size.width {
                let p = IntPoint(x: x, y: y)
                if a.pixel(at: p) != b.pixel(at: p) {
                    Issue.record("Gradient changed drawing after transform")
                    return
                }
            }
        }
    }
    #expect(TransformTarget.interactive.reason(in: doc)?.contains("Gradient fill") == true)
}

@MainActor
@Test func gradientFillAutoSelectFollowsTransparencyAndMasks() {
    let size = IntSize(width: 12, height: 5)
    let alpha = Gradient(stops: [
        .init(location: 0, color: .clear),
        .init(location: 0.5, color: .clear),
        .init(location: 0.75, color: .white),
        .init(location: 1, color: .white)
    ])
    let base = Layer(name: "Base", content: .solidColor(.black))
    var fill = Layer(name: "Gradient Fill", content: .gradientFill(GradientFill(gradient: alpha, angle: 0)))
    var mask = LayerMask(size: IntSize(width: 9, height: 4), fill: 255, origin: IntPoint(x: 1, y: 1))
    mask.defaultValue = 0
    fill.mask = mask
    var doc = Document(size: size, layers: [base, fill])
    var options = SelectionOptions()
    options.autoSelectLayer = true
    #expect(MoveTargeting.autoSelectTarget(in: doc, at: IntPoint(x: 2, y: 2), options: options)?.id == base.id)
    #expect(MoveTargeting.autoSelectTarget(in: doc, at: IntPoint(x: 8, y: 2), options: options)?.id == fill.id)
    #expect(MoveTargeting.autoSelectTarget(in: doc, at: IntPoint(x: 10, y: 2), options: options)?.id == base.id)
    doc.updateLayer(fill.id) { $0.isVisible = false }
    #expect(MoveTargeting.autoSelectTarget(in: doc, at: IntPoint(x: 8, y: 2), options: options)?.id == base.id)
}

@Test func gradientFillPerspectiveCropBakesIntoExactStorage() throws {
    let size = IntSize(width: 36, height: 28)
    let fill = GradientFill(style: .linear, angle: 0)
    let layer = Layer(name: "Gradient Fill", content: .gradientFill(fill))
    let doc = Document(size: size, pixelFormat: .rgba16u, layers: [layer])
    let corners = [CGPoint(x: 4, y: 3), CGPoint(x: 28, y: 3), CGPoint(x: 28, y: 19), CGPoint(x: 4, y: 19)]
    let output = IntSize(width: 24, height: 16)
    let (cropped, notice) = try ImageOps.perspectiveCrop(doc, corners: corners, size: output, resolution: 72,
                                                         interpolation: .nearestNeighbor, shouldContinue: { true })
    let raster = try #require(cropped.layer(layer.id)?.raster)
    #expect(notice?.contains("gradient fill") == true)
    #expect(raster.surface.format == .rgba16u)
    #expect(raster.exact16Pixel(at: IntPoint(x: 5, y: 6))?.x == UInt16((9.5 / 36 * 65535).rounded()))
}

@Test(arguments: GradientStyle.allCases)
func gradientFillTransformedHandles(style: GradientStyle) {
    let old = IntRect(x: 0, y: 0, width: 31, height: 19)
    let new = IntRect(x: 0, y: 0, width: 42, height: 31)
    let transform = CGAffineTransform(scaleX: 42.0 / 31, y: 31.0 / 19)
    var fill = GradientFill(style: style, angle: 37, scale: 0.74)
    let output = fill.applying(transform, from: old, to: new)
    if style != .linear {
        #expect(output.usesPixelAxis)
        let original = GradientFill.pixelAxis(size: SIMD2(31, 19), direction: fill.direction, scale: Float(fill.scale))
        let axis = GradientFill.pixelAxis(size: SIMD2(42, 31), direction: output.direction, scale: Float(output.scale))
        let scale = SIMD2<Float>(42.0 / 31, 31.0 / 19)
        let inverse = original / scale
        let moved = style == .reflected ? inverse * (simd_length_squared(original) / simd_length_squared(inverse))
                                        : original * scale
        #expect(simd_distance(moved, axis) < 1)
    }
    fill.usesCoverageDrawing = nil
    let legacy = fill.applying(transform, from: old, to: new)
    #expect(legacy.usesCoverageDrawing == nil)
    #expect(legacy.reflectedAngle == fill.reflectedAngle)
}
