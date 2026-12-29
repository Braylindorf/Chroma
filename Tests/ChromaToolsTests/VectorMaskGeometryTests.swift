import ChromaCore
import CoreGraphics
import Testing
@testable import ChromaTools

@Suite struct VectorMaskGeometryTests {
    private func fixture(linked: Bool = true) throws -> (Document, Layer) {
        var layer = Layer.pixels("Paint", buffer: PixelBuffer(width: 20, height: 12, fill: .white))
        let path = VectorPath(name: "Clip", subpaths: [
            Subpath(anchors: [CGPoint(x: 2, y: 3), CGPoint(x: 8, y: 3), CGPoint(x: 8, y: 7), CGPoint(x: 2, y: 7)]
                .map { PathAnchor($0) }, isClosed: true)
        ])
        let mask: VectorMask = try #require(VectorMask(path: path, isLinked: linked))
        layer.vectorMask = mask
        return (Document(size: IntSize(width: 20, height: 12), layers: [layer]), layer)
    }

    @Test(arguments: [false, true])
    func imageAndLayerGeometry(linked: Bool) throws {
        let (base, layer) = try fixture(linked: linked)
        let id = layer.id
        let initial = try #require(layer.vectorMask)
        func check(_ doc: Document, _ bounds: IntRect) {
            #expect(doc.layer(id)?.vectorMask?.path == initial.path)
            #expect(doc.layer(id)?.vectorMask?.bounds == bounds)
        }
        check(ImageOps.resizeImage(base, to: IntSize(width: 40, height: 24), interpolation: .nearestNeighbor),
              IntRect(x: 4, y: 6, width: 12, height: 8))
        check(ImageOps.resizeCanvas(base, to: IntSize(width: 24, height: 16), anchor: .center, fill: nil),
              IntRect(x: 4, y: 5, width: 6, height: 4))
        check(ImageOps.crop(base, to: IntRect(x: 1, y: 2, width: 10, height: 9)),
              IntRect(x: 1, y: 1, width: 6, height: 4))
        check(ImageOps.trim(base), IntRect(x: 0, y: 0, width: 6, height: 4))
        check(ImageOps.flipCanvas(base, horizontal: true), IntRect(x: 12, y: 3, width: 6, height: 4))
        check(ImageOps.rotateCanvas(base, .clockwise90), IntRect(x: 5, y: 2, width: 4, height: 6))
        let mirrored = ImageOps.flipLayer(base, id, horizontal: true)
        check(mirrored, linked ? IntRect(x: 12, y: 3, width: 6, height: 4) : initial.bounds)
        var history = History(initial: base)
        history.record("Flip", mirrored)
        #expect(history.undo()?.layer(id)?.vectorMask == initial)
        #expect(history.redo()?.layer(id)?.vectorMask == mirrored.layer(id)?.vectorMask)
    }

    @Test func artboardTranslationCarriesItsMaskAndNestedMasks() throws {
        let (_, child) = try fixture(linked: false)
        var group = Layer.group("Artboard", children: [child])
        group.vectorMask = child.vectorMask
        let delta = IntPoint(x: 11, y: 19)
        ArtboardTools.translate(&group, by: delta)
        let expected = child.vectorMask?.bounds.offset(by: delta)
        #expect(group.vectorMask?.bounds == expected)
        #expect(group.children?.first?.vectorMask?.bounds == expected)
        #expect(group.children?.first?.vectorMask?.path == child.vectorMask?.path)
    }

    @Test func explicitRasterizationUsesWordCoverageAndRespectsLocks() throws {
        let (base, layer) = try fixture()
        var document = base
        let id = layer.id
        document.convertColorMode(to: .rgb, depth: .sixteen)
        let old = try #require(document.layer(id)?.vectorMask)
        try document.setVectorMaskEnabled(old.isEnabled, for: id)
        #expect(document.layer(id)?.vectorMask?.revision == old.revision)
        document.updateLayer(id) { $0.locks = [.pixels] }
        #expect(throws: VectorMaskError.self) { try document.rasterizeVectorMask(for: id) }
        document.updateLayer(id) { $0.locks = [] }
        try document.rasterizeVectorMask(for: id)
        let pixel = try #require(document.layer(id)?.mask)
        #expect(pixel.is16Bit)
        #expect(pixel.code(atDocument: IntPoint(x: 4, y: 4)) == 65535)
        #expect(pixel.code(atDocument: .zero) == 0)
        #expect(document.layer(id)?.vectorMask == nil)
    }

    @Test func flipMovesVectorOnlyMasksOnFillsAdjustmentsAndGroups() throws {
        let (_, exemplar) = try fixture()
        let children = [Layer(name: "Fill", content: .solidColor(.white))]
        for content in [LayerContent.solidColor(.white), .adjustment(.invert), .group(GroupContent(children: children))] {
            var layer = Layer(name: "Masked", content: content)
            layer.vectorMask = exemplar.vectorMask
            let size = IntSize(width: 30, height: 20)
            let doc = Document(size: size, layers: [layer])
            let flipped = ImageOps.flipLayer(doc, layer.id, horizontal: true)
            #expect(flipped.layer(layer.id)?.vectorMask?.bounds == IntRect(x: 22, y: 3, width: 6, height: 4))
        }
    }

    @MainActor @Test func artboardDoesNotAdoptContentOutsideItsVectorClip() throws {
        let (base, layer) = try fixture()
        var document = base
        ArtboardTools.insert(in: &document, rect: IntRect(x: 11, y: 0, width: 8, height: 10),
                             background: .transparent, adoptingSelection: true)
        #expect(document.layers.map(\.id).contains(layer.id))
        #expect(document.activeLayer?.children?.isEmpty == true)
    }

    @Test func rotatedCropMapsSampledBezierPoints() throws {
        let (document, layer) = try curvedFixture()
        let angle = Double.pi / 6
        let rotate = CGAffineTransform(rotationAngle: angle).concatenating(.init(translationX: 32, y: 0))
        var output = CropOutput()
        output.width = 40
        output.height = 24
        let size = IntSize(width: 86, height: 86)
        let result = try #require(try ImageOps.commitCrop(document, rotation: (rotate, size, false),
            rect: IntRect(x: 8, y: 4, width: 20, height: 12), aspect: 5.0 / 3, output: output,
            deletePixels: false, interpolation: .nearestNeighbor)).0
        let actual = try #require(result.layer(layer.id)?.vectorMask)
        let samples = bezierSamples().map { point in
            CGPoint(x: 2 * (point.x * cos(angle) - point.y * sin(angle) + 24),
                    y: 2 * (point.x * sin(angle) + point.y * cos(angle) - 4))
        }
        expectCurve(actual, through: samples)
    }

    @Test func perspectiveCropProjectsSampledBezierPointsAndRejectsAPole() throws {
        let (document, layer) = try curvedFixture()
        let corners = [CGPoint.zero, CGPoint(x: 40, y: 0), CGPoint(x: 30, y: 20), CGPoint(x: 10, y: 20)]
        let size = IntSize(width: 40, height: 20)
        let (result, _) = try ImageOps.perspectiveCrop(document, corners: corners, size: size, resolution: 72,
                                                      interpolation: .nearestNeighbor, shouldContinue: { true })
        let actual = try #require(result.layer(layer.id)?.vectorMask)
        // Analytic inverse for this trapezoid. The vanishing line is y = 40.
        let samples = bezierSamples().map { p in
            CGPoint(x: (40 * p.x - 20 * p.y) / (40 - p.y), y: 20 * p.y / (40 - p.y))
        }
        expectCurve(actual, through: samples)
        var crossesPole = document
        let initial = try #require(layer.vectorMask)
        let crossing = try #require(initial.applying(CGAffineTransform(translationX: 0, y: 34)))
        try crossesPole.setVectorMask(crossing, for: layer.id)
        #expect(throws: PerspectiveCropError.self) {
            try ImageOps.perspectiveCrop(crossesPole, corners: corners, size: size, resolution: 72,
                                         interpolation: .nearestNeighbor, shouldContinue: { true })
        }
    }

    @Test func perspectiveCropScalesFeathers() throws {
        var (document, layer) = try curvedFixture()
        let mask = LayerMask(size: document.size, fill: 255)
        document.updateLayer(layer.id) {
            $0.mask = mask
            $0.mask?.adjustments = MaskAdjustments(density: 0.75, feather: 4)
            $0.vectorMask?.adjustments = MaskAdjustments(density: 0.25, feather: 6)
        }
        let corners = [CGPoint.zero, CGPoint(x: 20, y: 0), CGPoint(x: 20, y: 10), CGPoint(x: 0, y: 10)]
        let (result, _) = try ImageOps.perspectiveCrop(document, corners: corners, size: IntSize(width: 60, height: 30),
                                                       resolution: 72, interpolation: .bilinear, shouldContinue: { true })
        layer = try #require(result.layer(layer.id))
        let pixel = try #require(layer.mask?.adjustments), vector = try #require(layer.vectorMask?.adjustments)
        #expect(pixel.density == 0.75 && abs(pixel.feather - 12) < 1e-6)
        #expect(vector.density == 0.25 && abs(vector.feather - 18) < 1e-6)
    }

    @Test func firstContourReplacesEmptyMaskFill() throws {
        let (_, layer) = try curvedFixture()
        let contour = try #require(layer.vectorMask?.path.subpaths.first)
        for fill: Bool? in [nil, false, true] {
            var path = VectorPath(name: "Clip")
            path.initialFill = fill
            let mask = try #require(VectorMask(path: path))
            path.subpaths.append(contour)
            let drawn = try #require(mask.replacingOutline(with: path))
            #expect(drawn.path.initialFill == nil)
            #expect(!drawn.isInverted)
        }
    }

    @Test func anotherOutlineKeepsDensityAndFeather() throws {
        let (_, layer) = try curvedFixture()
        var mask = try #require(layer.vectorMask)
        mask.adjustments = MaskAdjustments(density: 0.25, feather: 6)
        let outline = try #require(mask.outline)
        let moved = outline.applying(CGAffineTransform(translationX: 1, y: 2))
        #expect(mask.replacingOutline(with: moved)?.adjustments == mask.adjustments)
    }

    private func curvedFixture() throws -> (Document, Layer) {
        let path = VectorPath(name: "Curve", subpaths: [Subpath(anchors: [
            PathAnchor(CGPoint(x: 6, y: 7), out: CGPoint(x: 7, y: 1)),
            PathAnchor(CGPoint(x: 22, y: 8), in: CGPoint(x: 18, y: 2)),
            PathAnchor(CGPoint(x: 12, y: 15))
        ], isClosed: true)])
        var layer = Layer.pixels("Pixels")
        layer.vectorMask = try #require(VectorMask(path: path))
        return (Document(size: IntSize(width: 64, height: 64), layers: [layer]), layer)
    }

    private func bezierSamples() -> [CGPoint] {
        (0...12).map { i in
            let t = Double(i) / 12, u = 1 - t
            let x = 6 * u*u*u + 21 * u*u*t + 54 * u*t*t + 22 * t*t*t
            let y = 7 * u*u*u + 3 * u*u*t + 6 * u*t*t + 8 * t*t*t
            return CGPoint(x: x, y: y)
        }
    }

    private func expectCurve(_ mask: VectorMask, through samples: [CGPoint]) {
        var points: [CGPoint] = []
        mask.drawing.applyWithBlock { element in
            let item = element.pointee
            switch item.type {
            case .moveToPoint, .addLineToPoint:
                points.append(item.points[0].applying(mask.transform))
            case .addCurveToPoint:
                guard let p = points.last else { return }
                let b = item.points[0].applying(mask.transform)
                let c = item.points[1].applying(mask.transform)
                let d = item.points[2].applying(mask.transform)
                for i in 1...96 {
                    let t = Double(i) / 96, u = 1 - t
                    let x = p.x*u*u*u + 3*b.x*u*u*t + 3*c.x*u*t*t + d.x*t*t*t
                    let y = p.y*u*u*u + 3*b.y*u*u*t + 3*c.y*u*t*t + d.y*t*t*t
                    points.append(CGPoint(x: x, y: y))
                }
            default: break
            }
        }
        func distance(_ p: CGPoint, to a: CGPoint, _ b: CGPoint) -> Double {
            let dx = b.x - a.x, dy = b.y - a.y
            let length = dx*dx + dy*dy
            let t = length == 0 ? 0 : clamp(((p.x-a.x)*dx + (p.y-a.y)*dy) / length, 0, 1)
            return hypot(p.x - a.x - t*dx, p.y - a.y - t*dy)
        }
        let segments = Array(zip(points, points.dropFirst()))
        for sample in samples {
            let nearest = segments.map { distance(sample, to: $0, $1) }.min() ?? .infinity
            #expect(nearest < 0.02, "Projected curve at \(sample)")
        }
    }

    @MainActor @Test func anIndependentClipCanBePickedBeyondItsBasePixels() throws {
        let (document, paint) = try fixture()
        var base = Layer.pixels("Empty")
        base.vectorMask = paint.vectorMask
        base.transparencyShapesLayer = false
        base.blendsClippedLayersAsGroup = false
        base.mask = LayerMask(size: document.size)
        base.mask?.buffer[4, 4] = 0
        var clip = Layer.pixels("Clip", buffer: PixelBuffer(width: 6, height: 4, fill: .white), at: IntPoint(x: 1, y: 3))
        clip.isClippingMask = true
        func target(_ x: Int) -> LayerID? {
            MoveTargeting.target(in: [base, clip], at: IntPoint(x: x, y: 4), mode: .layer, documentBounds: document.bounds)?.id
        }
        #expect(target(1) == nil)
        #expect(target(4) == nil)
        #expect(target(3) == clip.id)
        let group = Layer.group("Group", children: [base, clip])
        #expect(MoveTargeting.contentBounds(of: group, documentBounds: document.bounds) == CGRect(x: 2, y: 3, width: 5, height: 4))
        base.blendsClippedLayersAsGroup = true
        #expect(target(3) == nil)
    }

    @MainActor @Test func hitTestUsesBothMasksAndSelectPixelsUsesRawAlpha() throws {
        var (base, layer) = try fixture()
        layer.mask = LayerMask(size: base.size)
        layer.mask?.buffer[4, 4] = 0
        base.layers = [layer]
        #expect(MoveTargeting.target(in: base.layers, at: .zero, mode: .layer) == nil)
        let inside = IntPoint(x: 3, y: 4)
        #expect(MoveTargeting.target(in: base.layers, at: inside, mode: .layer)?.id == layer.id)
        let selected = try #require(SelectionOps.fromAlpha(of: layer, canvas: base.size))
        #expect(MoveTargeting.target(in: base.layers, at: IntPoint(x: 4, y: 4), mode: .layer) == nil)
        #expect(selected.mask[0, 0] == 255)
        #expect(selected.mask[4, 4] == 255)
        #expect(selected.mask[inside.x, inside.y] == 255)
    }
}
