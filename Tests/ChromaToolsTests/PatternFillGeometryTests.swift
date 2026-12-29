import CoreGraphics
import Foundation
import Testing
@testable import ChromaCore
@testable import ChromaTools

@Test func patternFillKeepsPhaseThroughCanvasGeometry() throws {
    let pattern = Pattern(name: "Lattice", width: 3, height: 2, rgba8: Data([
        255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255,
        128, 0, 0, 255, 0, 128, 0, 255, 0, 0, 128, 255
    ]))
    let size = IntSize(width: 32, height: 20)
    let fill = PatternFill(pattern: pattern, scale: 1.33, angle: 13, offset: SIMD2(1, -3))
    var smooth = fill
    smooth.placement.usesPixelGrid = nil
    let point = IntPoint(x: 13, y: 6)
    let smoothExpected = CPUComposite(Document(size: size, pixelFormat: .rgba32f,
                                               layers: [Layer(name: "Smooth", content: .patternFill(smooth))])).pixel(at: point)
    let crop = IntRect(x: 4, y: 2, width: 22, height: 14)

    for source in [fill, smooth] {
        let layer = Layer(name: "Pattern Fill", content: .patternFill(source))
        let doc = Document(size: size, pixelFormat: .rgba32f, layers: [layer])
        let expected = CPUComposite(doc).pixel(at: point)
        for (output, destination, stretches) in [
            (ImageOps.crop(doc, to: crop), point - crop.origin, false),
            (ImageOps.resizeCanvas(doc, to: IntSize(width: 40, height: 28), anchor: .center, fill: nil), point + IntPoint(x: 4, y: 4), false),
            (ImageOps.resizeImage(doc, to: IntSize(width: 96, height: 100), interpolation: .bicubic),
             IntPoint(x: point.x * 3 + 1, y: point.y * 5 + 2), true),
            (ImageOps.flipCanvas(doc, horizontal: true), IntPoint(x: size.width - 1 - point.x, y: point.y), false),
            (ImageOps.flipLayer(doc, layer.id, horizontal: false), IntPoint(x: point.x, y: size.height - 1 - point.y), false),
            (ImageOps.rotateCanvas(doc, .clockwise90), IntPoint(x: size.height - 1 - point.y, y: point.x), false)
        ] {
            guard case .patternFill(let edited)? = output.layer(layer.id)?.content else {
                Issue.record("Expected a live pattern fill")
                continue
            }
            #expect(edited.storage === source.storage)
            // Skewed or nonuniformly stretched placements use the smooth periodic pyramid while preserving repeat phase.
            #expect(edited.drawsOnPixelGrid == (source.placement.usesPixelGrid == true && !stretches))
            let reference = stretches ? smoothExpected : expected
            let pixel = CPUComposite(output).pixel(at: destination)
            #expect((0..<4).allSatisfy { abs(pixel[$0] - reference[$0]) < 0.000002 })
        }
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

@Test func tiltedResizedCropMapsVectorPivotsAndOverlaysOnce() throws {
    let shape = ShapeContent(kind: .ellipse, rect: CGRect(x: 10, y: 8, width: 12, height: 10))
    let text = TextContent(string: "A", fontSize: 10, origin: CGPoint(x: 12, y: 10))
    var layers = [Layer(name: "Shape", content: .shape(shape, rendered: RasterContent())),
                  Layer(name: "Type", content: .text(text, rendered: RasterContent()))]
    let overlay = PatternOverlayEffect(pattern: cells, scale: 4, offset: SIMD2(3, 2))
    let pivot = CGPoint(x: 16.25, y: 13.5)
    for index in layers.indices {
        layers[index].psdReferencePoint = SIMD2(pivot.x, pivot.y)
        layers[index].style = LayerStyle()
        layers[index].style?.patternOverlay = overlay
    }
    let doc = Document(size: IntSize(width: 60, height: 40), layers: layers)
    var output = CropOutput()
    output.width = 90
    let tilt = try #require(ImageOps.rotationGeometry(doc.size, .arbitrary(degrees: 12)))
    let (cropped, transform) = try #require(try ImageOps.commitCrop(
        doc, rotation: tilt, rect: IntRect(x: 10, y: 8, width: 30, height: 20), aspect: 1.5, output: output,
        deletePixels: true, interpolation: .bilinear))
    let expected = pivot.applying(transform)
    for original in layers {
        let layer = try #require(cropped.layer(original.id))
        #expect(layer.kind == original.kind)
        #expect(layer.psdReferencePoint == SIMD2(expected.x, expected.y))
        #expect(layer.style?.patternOverlay?.fill == overlay.fill.applying(transform))
    }
}

private let stripes = Pattern(name: "Stripes", width: 4, height: 1, rgba8: Data([
    0, 0, 0, 255, 0, 0, 0, 255, 255, 255, 255, 255, 255, 255, 255, 255
]))

private func patterns(_ document: Document) throws -> [PatternFill] {
    let layer = try #require(document.layers.first)
    return [try #require(patternFill(layer)), try #require(layer.style?.patternOverlay?.fill)]
}

private func filled(_ fill: PatternFill, side: Int) -> Document {
    var layer = Layer(name: "Pattern", content: .patternFill(fill))
    layer.style = LayerStyle()
    layer.style?.patternOverlay = PatternOverlayEffect(fill: fill)
    return Document(size: IntSize(width: side, height: side), layers: [layer])
}

/// The first pixel of the canvas that two fills draw differently.
private func difference(_ a: Document, _ b: Document) throws -> String? {
    for (first, second) in zip(try patterns(a), try patterns(b)) {
        let one = first.sampler(), two = second.sampler()
        for y in stride(from: 0, to: a.size.height, by: max(1, a.size.height / 40)) {
            for x in stride(from: 0, to: a.size.width, by: max(1, a.size.width / 200)) {
                let point = IntPoint(x: x, y: y)
                if one.pixel(at: point) != two.pixel(at: point) { return "\(point) \(first.placement.basis) \(second.placement.basis)" }
            }
        }
    }
    return nil
}

/// Image Size through another size gives the picture of the direct route, also when the last bits of a ratio differ.
@Test func patternsSurviveImageSizeThroughAnotherSize() throws {
    var bytes = Data()
    for i in 0..<1536 { bytes.append(contentsOf: [UInt8(truncatingIfNeeded: i &* 157 ^ i >> 3), UInt8(truncatingIfNeeded: i &* 91), 0, 255]) }
    let wide = Pattern(name: "Wide", width: 512, height: 3, rgba8: bytes)
    func resized(_ document: Document, _ side: Int) -> Document {
        ImageOps.resizeImage(document, to: IntSize(width: side, height: side), interpolation: .bicubic)
    }
    for (fill, side, targets) in [
        (PatternFill(pattern: stripes, offset: SIMD2(3, 0)), 100, [50, 25, 75, 100, 150]),
        (PatternFill(pattern: stripes, scale: 0.75, angle: 30, offset: SIMD2(3, -5)), 100, [50, 90, 100, 130]),
        (PatternFill(pattern: wide, angle: 90, offset: SIMD2(512, 7)), 1024, [95, 219, 343, 512, 901, 963]),
        (PatternFill(pattern: wide, angle: 30), 1024, [219, 343, 1024])
    ] {
        let start = filled(fill, side: side)
        for target in targets {
            let direct = resized(start, target)
            for middle in [1, 3, 10, 15, 30, 77, 300, 700, 3000] {
                let found = try difference(direct, resized(resized(start, middle), target))
                #expect(found == nil, "\(fill.scale) \(fill.angle) \(side) to \(target) through \(middle): \(found ?? "")")
            }
        }
    }
}

/// A free transform and its inverse, alone and around exact edits, give back the first picture.
@Test func patternsSurviveAFreeTransformAndItsInverse() throws {
    func free(_ document: Document, _ transform: CGAffineTransform) throws -> Document {
        let layers = try TransformLayers(document, target: .interactive, selected: [document.layers[0].id])
        let quad = document.bounds.cgRect.corners.map { $0.applying(transform) }
        let mapping = try #require(ImageMapping(source: document.bounds, quad: quad))
        let members = layers.members.map {
            TransformContent($0, bounds: document.bounds, format: .rgba8, lifted: nil, preparePreview: false)
        }
        return try TransformCommit(base: document, members: members, mapping: mapping, quad: quad, surface: nil, lifted: nil,
                                   interpolation: .bicubic, preferPermutation: false, selection: nil).finish().get().document
    }
    let shapes = [0.1, 0.3, 0.7, 1.7, 10].map { CGAffineTransform(scaleX: $0, y: $0) } + [
        CGAffineTransform(translationX: 50, y: 50).scaledBy(x: 0.3, y: 0.3).translatedBy(x: -50, y: -50),
        CGAffineTransform(rotationAngle: 0.3), CGAffineTransform(rotationAngle: -1.1).scaledBy(x: 0.2, y: 0.2),
        CGAffineTransform(translationX: 0.37, y: -8.61)
    ]
    for fill in [PatternFill(pattern: stripes, scale: 0.5, offset: SIMD2(1.5, 0)), PatternFill(pattern: stripes, offset: SIMD2(0.5, 2.5)),
                 PatternFill(pattern: stripes, scale: 0.75, angle: 30, offset: SIMD2(-2.5, 0.49999)),
                 PatternFill(pattern: stripes, scale: 1.5, angle: 90, offset: SIMD2(7, -0.5))] {
        let start = filled(fill, side: 100), id = start.layers[0].id
        for shape in shapes {
            let there = try free(start, shape)
            #expect(try difference(start, free(there, shape.inverted())) == nil, "\(fill.scale) \(fill.angle) \(shape)")
            // Flip and turn while it is transformed, and take both back on the way.
            var edited = ImageOps.rotateCanvas(ImageOps.flipCanvas(there, horizontal: true), .clockwise90)
            edited = ImageOps.flipCanvas(ImageOps.rotateCanvas(edited, .counterClockwise90), horizontal: true)
            #expect(try difference(start, free(edited, shape.inverted())) == nil, "edited \(fill.scale) \(fill.angle) \(shape)")
            // Or first there and back, and then the same edits as the picture that never moved.
            let back = ImageOps.rotateLayer(try free(there, shape.inverted()), id, degrees: 90, interpolation: .bicubic)
            #expect(try difference(ImageOps.rotateLayer(start, id, degrees: 90, interpolation: .bicubic), back) == nil,
                    "turned \(fill.scale) \(fill.angle) \(shape)")
        }
    }
}
