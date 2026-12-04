import ChromaCore
import CoreGraphics
import Testing
@testable import ChromaTools

@Test(arguments: GradientStyle.allCases)
func gradientFillCanvasGeometry(style: GradientStyle) throws {
    let size = IntSize(width: 32, height: 20)
    let fill = GradientFill(style: style, angle: 31, scale: 1.1, offset: SIMD2(0.125, -0.1))
    let layer = Layer(name: "Gradient Fill", content: .gradientFill(fill))
    let doc = Document(size: size, pixelFormat: .rgba32f, layers: [layer])
    let point = IntPoint(x: 13, y: 6)
    let expected = CPUComposite(doc).pixel(at: point)
    let crop = IntRect(x: 4, y: 2, width: 22, height: 14)
    let cropped = ImageOps.crop(doc, to: crop)
    let enlarged = ImageOps.resizeCanvas(doc, to: IntSize(width: 40, height: 28), anchor: .center, fill: nil)
    let resized = ImageOps.resizeImage(doc, to: IntSize(width: 96, height: 60), interpolation: .nearestNeighbor)
    let mirrored = ImageOps.flipCanvas(doc, horizontal: true)
    let flippedLayer = ImageOps.flipLayer(doc, layer.id, horizontal: false)
    let rotated = ImageOps.rotateCanvas(doc, .clockwise90)
    for (output, destination) in [
        (cropped, point - crop.origin),
        (enlarged, point + IntPoint(x: 4, y: 4)),
        (resized, IntPoint(x: point.x * 3 + 1, y: point.y * 3 + 1)),
        (mirrored, IntPoint(x: size.width - 1 - point.x, y: point.y)),
        (flippedLayer, IntPoint(x: point.x, y: size.height - 1 - point.y)),
        (rotated, IntPoint(x: size.height - 1 - point.y, y: point.x))
    ] {
        #expect(output.layer(layer.id)?.kind == .gradientFill)
        #expect(abs(CPUComposite(output).pixel(at: destination).x - expected.x) < 0.000003)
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
