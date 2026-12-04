import ChromaCore
import Foundation
import Testing
@testable import ChromaTools

@Test func patternFillKeepsPhaseThroughCanvasGeometry() throws {
    let pattern = Pattern(name: "Lattice", width: 3, height: 2, rgba8: Data([
        255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255,
        128, 0, 0, 255, 0, 128, 0, 255, 0, 0, 128, 255
    ]))
    let size = IntSize(width: 32, height: 20)
    let fill = PatternFill(pattern: pattern, scale: 1.33, angle: 13, offset: SIMD2(1, -3))
    let layer = Layer(name: "Pattern Fill", content: .patternFill(fill))
    let doc = Document(size: size, pixelFormat: .rgba32f, layers: [layer])
    let point = IntPoint(x: 13, y: 6)
    let expected = CPUComposite(doc).pixel(at: point)
    let crop = IntRect(x: 4, y: 2, width: 22, height: 14)
    for (output, destination) in [
        (ImageOps.crop(doc, to: crop), point - crop.origin),
        (ImageOps.resizeCanvas(doc, to: IntSize(width: 40, height: 28), anchor: .center, fill: nil), point + IntPoint(x: 4, y: 4)),
        (ImageOps.resizeImage(doc, to: IntSize(width: 96, height: 100), interpolation: .bicubic),
         IntPoint(x: point.x * 3 + 1, y: point.y * 5 + 2)),
        (ImageOps.flipCanvas(doc, horizontal: true), IntPoint(x: size.width - 1 - point.x, y: point.y)),
        (ImageOps.flipLayer(doc, layer.id, horizontal: false), IntPoint(x: point.x, y: size.height - 1 - point.y)),
        (ImageOps.rotateCanvas(doc, .clockwise90), IntPoint(x: size.height - 1 - point.y, y: point.x))
    ] {
        guard case .patternFill(let edited)? = output.layer(layer.id)?.content else {
            Issue.record("Expected a live pattern fill")
            continue
        }
        #expect(edited.storage === fill.storage)
        let pixel = CPUComposite(output).pixel(at: destination)
        #expect((0..<4).allSatisfy { abs(pixel[$0] - expected[$0]) < 0.000002 })
    }
}

@Test func patternFillArbitraryCanvasRotationKeepsTransparentCorners() throws {
    let fill = PatternFill(pattern: Pattern(name: "White", width: 1, height: 1, rgba8: Data(repeating: 255, count: 4)))
    let layer = Layer(name: "Pattern", content: .patternFill(fill))
    let doc = Document(size: IntSize(width: 30, height: 20), layers: [layer])
    let turned = ImageOps.rotateCanvas(doc, .arbitrary(degrees: 35))
    #expect(turned.layer(layer.id)?.kind == .patternFill)
    let cpu = CPUComposite(turned)
    #expect(cpu.pixel(at: .zero) == .zero)
    #expect(cpu.pixel(at: IntPoint(x: turned.size.width / 2, y: turned.size.height / 2)) == .one)
}

private let cells = Pattern(name: "Cells", width: 2, height: 1, rgba8: Data([255, 0, 0, 255, 0, 0, 255, 0]))

private func patternFill(_ layer: Layer?) -> PatternFill? {
    if case .patternFill(let fill)? = layer?.content { fill } else { nil }
}

@Test func patternFillFollowsATiltedCropAtANewSize() throws {
    let fill = PatternFill(pattern: cells, scale: 4, offset: SIMD2(3, 2))
    let layer = Layer(name: "Pattern", content: .patternFill(fill))
    let doc = Document(size: IntSize(width: 60, height: 40), layers: [layer])
    var output = CropOutput()
    output.width = 90
    let tilt = try #require(ImageOps.rotationGeometry(doc.size, .arbitrary(degrees: 12)))
    let (cropped, transform) = try #require(try ImageOps.commitCrop(
        doc, rotation: tilt, rect: IntRect(x: 10, y: 8, width: 30, height: 20), aspect: 1.5, output: output,
        deletePixels: true, interpolation: .bilinear))
    #expect(patternFill(cropped.layer(layer.id)) == fill.bounded(to: doc.bounds).applying(transform))
}

/// Layer commands leave an unlinked pattern where it is. Canvas commands carry it along.
@Test func patternFillUnlinkedStaysInLayerCommands() {
    let fill = PatternFill(pattern: cells, scale: 4, offset: SIMD2(3, 2), linkWithLayer: false)
    var layer = Layer(name: "Pattern", content: .patternFill(fill))
    layer.mask = LayerMask(size: IntSize(width: 10, height: 10), fill: 255, origin: IntPoint(x: 5, y: 5))
    let doc = Document(size: IntSize(width: 60, height: 40), layers: [layer])
    #expect(patternFill(ImageOps.flipLayer(doc, layer.id, horizontal: true).layer(layer.id)) == fill)
    #expect(patternFill(ImageOps.rotateLayer(doc, layer.id, degrees: 30, interpolation: .bilinear).layer(layer.id)) == fill)
    #expect(patternFill(ImageOps.flipCanvas(doc, horizontal: true).layer(layer.id)) != fill)
    var linked = fill
    linked.linkWithLayer = true
    for (link, expected) in [(fill, fill.offset), (linked, SIMD2(10, -2))] {
        var board = Layer.group("Board", children: [Layer(name: "Pattern", content: .patternFill(link))])
        ArtboardTools.translate(&board, by: IntPoint(x: 7, y: -4))
        #expect(patternFill(board.children?.first)?.offset == expected)
    }
}

@MainActor
@Test func patternFillAutoSelectsWhereItsCellsShow() {
    let base = Layer(name: "Base", content: .solidColor(.black))
    let dots = Pattern(name: "Dots", width: 3, height: 1, rgba8: Data([255, 0, 0, 255, 0, 0, 0, 0, 0, 0, 0, 0]))
    let fill = Layer(name: "Pattern", content: .patternFill(PatternFill(pattern: dots, scale: 4)))
    let doc = Document(size: IntSize(width: 16, height: 8), layers: [base, fill])
    var options = SelectionOptions()
    options.autoSelectLayer = true
    #expect(MoveTargeting.autoSelectTarget(in: doc, at: IntPoint(x: 2, y: 2), options: options)?.id == fill.id)
    #expect(MoveTargeting.autoSelectTarget(in: doc, at: IntPoint(x: 8, y: 2), options: options)?.id == base.id)
}

@Test func patternFillPerspectiveCropBakesIntoExactStorage() throws {
    let layer = Layer(name: "Pattern", content: .patternFill(PatternFill(pattern: cells)))
    let doc = Document(size: IntSize(width: 36, height: 28), pixelFormat: .rgba16u, layers: [layer])
    let corners = [CGPoint(x: 4, y: 3), CGPoint(x: 28, y: 3), CGPoint(x: 28, y: 19), CGPoint(x: 4, y: 19)]
    let (cropped, notice) = try ImageOps.perspectiveCrop(doc, corners: corners, size: IntSize(width: 24, height: 16), resolution: 72,
                                                         interpolation: .nearestNeighbor, shouldContinue: { true })
    let raster = try #require(cropped.layer(layer.id)?.raster)
    #expect(notice == "Rasterized pattern fill layers.")
    #expect(raster.surface.format == .rgba16u)
    #expect(raster.exact16Pixel(at: IntPoint(x: 6, y: 5)) == SIMD4(65535, 0, 0, 65535))
    #expect(raster.exact16Pixel(at: IntPoint(x: 7, y: 5))?.w == 0)
}

@Test(arguments: [true, false])
func patternOverlayUsesCanvasPhaseWhenUnlinkedAndScalesWithImageSize(linked: Bool) throws {
    var layer = Layer.pixels("Pattern", buffer: PixelBuffer(width: 10, height: 6, fill: .white),
                             at: IntPoint(x: 2, y: 3))
    layer.style = LayerStyle()
    let overlay = PatternOverlayEffect(pattern: cells, scale: 4, angle: 20, offset: SIMD2(1, 3), linkWithLayer: linked)
    layer.style?.patternOverlay = overlay
    let size = IntSize(width: 24, height: 20)
    let document = Document(size: size, layers: [layer])
    let flipped = ImageOps.flipLayer(document, layer.id, horizontal: true)
    let transform = CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: Double(size.width), ty: 0)
    let flippedPattern = try #require(flipped.layer(layer.id)?.style?.patternOverlay)
    #expect(flippedPattern.fill == (linked ? overlay.fill.applying(transform) : overlay.fill))

    let resized = ImageOps.resizeImage(document, to: IntSize(width: 48, height: 60), interpolation: .nearestNeighbor)
    let resizedPattern = try #require(resized.layer(layer.id)?.style?.patternOverlay)
    #expect(resizedPattern.fill == overlay.fill.applying(CGAffineTransform(scaleX: 2, y: 3)))
    #expect(resizedPattern.fill.storage === overlay.fill.storage)
    let noOp = ImageOps.resizeImage(document, to: size, interpolation: .nearestNeighbor)
    #expect(noOp.layer(layer.id)?.style?.patternOverlay == overlay)
}

/// A linked overlay goes where its layer goes: tilted crops, artboards, quarter turns and groups that move.
@Test func patternOverlayFollowsItsLayer() throws {
    let overlay = PatternOverlayEffect(pattern: cells, scale: 4, offset: SIMD2(3, 2))
    var layer = Layer.pixels("Pixels", buffer: PixelBuffer(width: 20, height: 12, fill: .white), at: IntPoint(x: 8, y: 6))
    layer.style = LayerStyle()
    layer.style?.patternOverlay = overlay
    let doc = Document(size: IntSize(width: 60, height: 40), layers: [layer])
    var output = CropOutput()
    output.width = 90
    let tilt = try #require(ImageOps.rotationGeometry(doc.size, .arbitrary(degrees: 12)))
    let (cropped, transform) = try #require(try ImageOps.commitCrop(
        doc, rotation: tilt, rect: IntRect(x: 10, y: 8, width: 30, height: 20), aspect: 1.5, output: output,
        deletePixels: true, interpolation: .bilinear))
    #expect(cropped.layer(layer.id)?.style?.patternOverlay?.fill == overlay.fill.applying(transform))

    var board = Layer.group("Board", children: [layer])
    board.style = layer.style
    ArtboardTools.translate(&board, by: IntPoint(x: 7, y: -4))
    #expect(board.style?.patternOverlay?.offset == SIMD2(10, -2))
    #expect(board.children?.first?.style?.patternOverlay?.offset == SIMD2(10, -2))
}
