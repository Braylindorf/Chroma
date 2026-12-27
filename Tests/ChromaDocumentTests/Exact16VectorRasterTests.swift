import ChromaCore
@testable import ChromaTestSupport
@testable import ChromaTools
import CoreGraphics
import Foundation
@testable import ChromaUI
import Testing

@MainActor @Suite struct Exact16VectorRasterTests {
    private let color = RGBA(r: 0.94137, g: 0.58373, b: 0.12723, a: 0.02349)
    private let second = RGBA(r: 0.13111, g: 0.95741, b: 0.67319, a: 0.48113)

    @Test func textAuthoringAndEditingKeepExactCacheWords() throws {
        let session = makeSession()
        #expect(session.observedToolUnavailableReason(.text) == nil)
        session.setActiveTool(.text)
        let e = ToolEvent(location: CGPoint(x: 12, y: 8))
        session.activeTool.mouseDown(e, session)
        session.activeTool.mouseUp(e, session)
        let id = try #require(session.textEditingLayerID)
        guard case .text(var text, _)? = session.document.layer(id)?.content else {
            Issue.record("The Type tool did not create a text layer.")
            return
        }
        text.fontName = "HelveticaNeue-Bold"
        text.fontSize = 44
        text.string = "H"
        text.color = color
        text.antialiased = false
        session.updateText(id, text, commit: "Type Layer")
        session.endTextEditing(commit: true)
        let original = try #require(session.document.layer(id)?.raster)
        let bounds = try #require(original.contentBounds())
        let visiblePoint = (bounds.minY..<bounds.maxY).lazy.compactMap { y in
            (bounds.minX..<bounds.maxX).first { x in
                (original.exact16Pixel(at: .init(x: x, y: y))?.w ?? 0) > 0
            }.map { IntPoint(x: $0, y: y) }
        }.first
        let visible = try #require(visiblePoint)
        try verify(original, at: visible, color: color)
        #expect(original.exact16Pixel(at: .init(x: bounds.minX - 1, y: bounds.minY)) == .zero)
        let tile = TileCoord(x: 0, y: 0)
        var recolored = text
        recolored.color = second
        session.updateTextLive(id, recolored)
        try verify(try #require(session.document.layer(id)?.raster), at: visible, color: second)
        session.updateTextLive(id, text)
        #expect(session.document.layer(id)?.raster?.surface.tiles[tile]?.storage === original.surface.tiles[tile]?.storage)
        #expect(session.document.layer(id)?.raster?.surface.tiles[tile]?.version == original.surface.tiles[tile]?.version)
        session.updateText(id, recolored, commit: "Type Color")
        let after = try #require(session.document.layer(id)?.raster)
        try verify(after, at: visible, color: second)
        session.undo()
        #expect(session.document.layer(id)?.raster?.surface.tiles[tile]?.storage === original.surface.tiles[tile]?.storage)
        session.redo()
        #expect(session.document.layer(id)?.raster?.surface.tiles[tile]?.storage === after.surface.tiles[tile]?.storage)
    }

    @Test func shapeToolAndEditedFillEncodeStraightColorOnce() throws {
        let session = makeSession()
        session.options.vector.fillEnabled = true
        session.options.vector.fillColor = color
        session.options.vector.strokeEnabled = false
        let start = ToolEvent(location: CGPoint(x: 14, y: 10), modifiers: .control)
        let end = ToolEvent(location: CGPoint(x: 72, y: 49), modifiers: .control)
        #expect(session.observedToolUnavailableReason(.rectangle) == nil)
        session.setActiveTool(.rectangle)
        session.activeTool.mouseDown(start, session)
        session.activeTool.mouseDragged(end, session)
        session.activeTool.mouseUp(end, session)
        let layer = try #require(session.document.activeLayer)
        let original = try #require(layer.raster)
        guard case .shape(var shape, _) = layer.content else {
            Issue.record("The Rectangle tool did not create a shape layer.")
            return
        }
        let point = IntPoint(x: 20, y: 18)
        try verify(original, at: point, color: color)
        #expect(original.exact16Pixel(at: .init(x: 13, y: 18)) == .zero)
        shape.fill = second
        session.updateShape(layer.id, shape, commit: nil)
        try verify(try #require(session.document.activeLayer?.raster), at: point, color: second)
        shape.fill = color
        session.updateShape(layer.id, shape, commit: nil)
        let tile = TileCoord(x: 0, y: 0)
        #expect(session.document.activeLayer?.raster?.surface.tiles[tile]?.storage === original.surface.tiles[tile]?.storage)
        shape.fill = second
        session.updateShape(layer.id, shape, commit: "Shape Fill")
        let after = try #require(session.document.activeLayer?.raster)
        session.undo()
        #expect(session.document.activeLayer?.raster?.surface.tiles[tile]?.storage === original.surface.tiles[tile]?.storage)
        session.redo()
        #expect(session.document.activeLayer?.raster?.surface.tiles[tile]?.storage === after.surface.tiles[tile]?.storage)
        #expect(session.availability.rasterize == nil)
        session.rasterizeLayer(layer.id)
        #expect(session.document.activeLayer?.kind == .pixels)
        #expect(session.document.activeLayer?.raster?.surface.tiles[tile]?.storage === after.surface.tiles[tile]?.storage)
        session.undo()
        #expect(session.document.activeLayer?.kind == .shape)
    }

    @Test(arguments: [false, true], [(false, PixelFormat.rgba16u), (true, PixelFormat.rgba16u),
                                     (false, PixelFormat.rgba16f), (true, PixelFormat.rgba16f)])
    func geometryMatchesFreshVectorRender(isText: Bool, route: (imageSize: Bool, documentFormat: PixelFormat)) throws {
        let session = makeSession(format: route.documentFormat)
        let space = session.document.colorSpace
        let style = TextRunStyle(fontName: "HelveticaNeue-Bold", fontSize: 23, color: second, isUnderlined: true)
        let text = TextContent(string: "Type", fontSize: 19, color: color, origin: CGPoint(x: 24, y: 25))
            .applyingCharacterStyle(style, to: NSRange(location: 1, length: 2))
        let shape = ShapeContent(kind: .rectangle(cornerRadius: 4.25),
                                 rect: CGRect(x: 25, y: 25, width: 40, height: 30),
                                 fill: color, stroke: second, strokeWidth: 2.25)
        var layer = isText
            ? Layer(name: "Type", content: .text(text, rendered: TextRenderer.render(text, colorSpace: space, format: .rgba16u)))
            : Layer(name: "Shape", content: .shape(shape, rendered: ShapeRenderer.render(shape, colorSpace: space, format: .rgba16u)))
        var mask = LayerMask(size: .init(width: 38, height: 27), fill: 143, origin: .init(x: 24, y: 24))
        mask.promoteTo16Bit()
        layer.mask = mask
        let original = layer
        session.perform("Add vector") { $0.layers = [original]; $0.setActiveLayer(original.id) }
        if route.imageSize {
            session.resizeImage(to: .init(width: 237, height: 156), interpolation: .bilinear, resolution: 72)
        } else {
            SelectionTools.beginFreeTransform(session)
            let box = try #require(SelectionTools.transformReadout(session)?.box)
            SelectionTools.enterTransformNumber(134.5, for: .width, box: box, in: session)
            SelectionTools.enterTransformNumber(11.25, for: .angle, box: box, in: session)
            session.activeTool.commitPending(session)
        }
        let output = try #require(session.document.layer(layer.id))
        let actual = try #require(output.raster)
        #expect(actual.surface.format == .rgba16u)
        let fresh: RasterContent
        switch output.content {
        case .text(let edited, _): fresh = TextRenderer.render(edited, colorSpace: space, format: .rgba16u)
        case .shape(let edited, _): fresh = ShapeRenderer.render(edited, colorSpace: space, format: .rgba16u)
        default: Issue.record("The layer lost its editable content."); return
        }
        let bounds = try #require(fresh.planeBounds()).union(try #require(actual.planeBounds()))
        let differs = (bounds.minY..<bounds.maxY).contains { y in
            (bounds.minX..<bounds.maxX).contains { x in
                let p = IntPoint(x: x, y: y)
                return fresh.exact16Pixel(at: p) != actual.exact16Pixel(at: p)
            }
        }
        #expect(!differs)
        #expect(output.mask?.revision != mask.revision && output.mask?.wordBuffer != nil)
        session.undo()
        #expect(session.document.layer(layer.id)?.raster?.surface.storageRevision == original.raster?.surface.storageRevision)
        #expect(session.document.layer(layer.id)?.mask?.wordBuffer == mask.wordBuffer)
        session.redo()
        #expect(session.document.layer(layer.id)?.raster?.surface.storageRevision == actual.surface.storageRevision)
        #expect(session.document.layer(layer.id)?.mask?.wordBuffer == output.mask?.wordBuffer)
    }

    @Test(arguments: [false, true])
    func imageSizeKeepsADeclaredPlaneOrMissingFontCache(missingFont: Bool) throws {
        let session = makeSession()
        let bounds = IntRect(x: 24, y: 24, width: 8, height: 8)
        let words = SIMD4<UInt16>(43149, 39523, 57931, 62017)
        var cache = RasterContent(format: .rgba16u)
        cache.editExact16(in: bounds) { _, _ in words }
        if !missingFont { cache.declaredExtent = bounds }
        let text = TextContent(string: "T", fontSize: 19, origin: bounds.origin.cgPoint)
            .applyingCharacterStyle(.init(fontName: "Chroma Test Missing Typeface"), to: NSRange(location: 0, length: 1))
        let shape = ShapeContent(kind: .ellipse, rect: CGRect(x: 25, y: 25, width: 30, height: 20))
        let layer = missingFont
            ? Layer(name: "Type", content: .text(text, rendered: cache))
            : Layer(name: "Shape", content: .shape(shape, rendered: cache))
        session.perform("Add vector") { $0.layers = [layer]; $0.setActiveLayer(layer.id) }
        session.resizeImage(to: .init(width: 320, height: 220), interpolation: .nearestNeighbor, resolution: 72)
        let raster = try #require(session.document.activeLayer?.raster)
        #expect(raster.exact16Pixel(at: .init(x: 52, y: 52)) == words)
        #expect(raster.contentBounds() == IntRect(x: 48, y: 48, width: 16, height: 16))
    }

    /// Deleting cropped pixels leaves a shape's outline whole, so its drawing stays whole too. Moving it inwards shows
    /// the same shape as resizing the image, which draws it again.
    @Test(arguments: [PixelFormat.rgba8, .rgba16u], [false, true])
    func croppingKeepsAShapeWhole(format: PixelFormat, rotated: Bool) throws {
        let shape = ShapeContent(kind: .rectangle(cornerRadius: 0), rect: CGRect(x: 16, y: 24, width: 32, height: 16), fill: color)
        let document = Document(size: IntSize(width: 120, height: 80), pixelFormat: format)
        let layer = Layer(name: "Shape", content: .shape(shape, rendered: ShapeRenderer.render(
            shape, colorSpace: document.colorSpace, format: format)))
        var doc = document
        doc.layers = [layer]
        doc.setActiveLayer(layer.id)
        let rect = IntRect(x: 32, y: 0, width: 80, height: 55)
        var cropped = ImageOps.crop(doc, to: rect)
        var whole = IntRect(x: -16, y: 24, width: 32, height: 16)
        if rotated {
            // Half a turn puts the shape at x 72 to 104, and the crop cuts it at 88.
            var output = CropOutput()
            output.width = 176
            let turn = try #require(ImageOps.rotationGeometry(doc.size, .half))
            cropped = try #require(try ImageOps.commitCrop(doc, rotation: turn, rect: IntRect(x: 0, y: 0, width: 88, height: 80), aspect: 1.1,
                                                           output: output, deletePixels: true, interpolation: .nearestNeighbor)).0
            whole = IntRect(x: 144, y: 80, width: 64, height: 32)
        }
        #expect(cropped.activeLayer?.raster?.contentBounds() == whole)
        let doubled = ImageOps.resizeImage(cropped, to: IntSize(width: cropped.size.width * 2, height: cropped.size.height * 2),
                                           interpolation: .nearestNeighbor)
        #expect(doubled.activeLayer?.raster?.contentBounds()
                == IntRect(x: whole.x * 2, y: whole.y * 2, width: whole.width * 2, height: whole.height * 2))
    }

    /// Editing a shape with imported samples draws it again, so a later resize has no reason to keep them.
    @Test func anEditedShapeIsDrawnAgainByALaterImageSize() throws {
        let session = makeSession()
        let shape = ShapeContent(kind: .ellipse, rect: CGRect(x: 16, y: 12, width: 33, height: 21), fill: color)
        let space = session.document.colorSpace
        var imported = ShapeRenderer.render(shape, colorSpace: space, format: .rgba16u)
        imported.declaredExtent = imported.planeBounds()?.offset(by: .zero - imported.offset)
        let layer = Layer(name: "Shape", content: .shape(shape, rendered: imported))
        session.perform("Add vector") { $0.layers = [layer]; $0.setActiveLayer(layer.id) }
        guard case .shape(var edited, let cut)? = session.document.activeLayer?.content else {
            Issue.record("The layer lost its editable content.")
            return
        }
        #expect(cut.declaredExtent != nil)
        edited.fill = second
        session.updateShape(layer.id, edited, commit: "Fill")
        session.resizeImage(to: .init(width: 160, height: 110), interpolation: .nearestNeighbor, resolution: 72)
        guard case .shape(let resized, let actual)? = session.document.activeLayer?.content else {
            Issue.record("The layer lost its editable content.")
            return
        }
        let fresh = ShapeRenderer.render(resized, colorSpace: space, format: .rgba16u)
        let bounds = try #require(fresh.planeBounds()).union(try #require(actual.planeBounds()))
        let differs = (bounds.minY..<bounds.maxY).contains { y in
            (bounds.minX..<bounds.maxX).contains { x in
                fresh.exact16Pixel(at: IntPoint(x: x, y: y)) != actual.exact16Pixel(at: IntPoint(x: x, y: y))
            }
        }
        #expect(!differs)
    }

    @Test func exactVectorPermutationsKeepCacheWords() throws {
        let session = makeSession()
        let p = IntPoint(x: 24, y: 29)
        let words = SIMD4<UInt16>(43149, 39523, 57931, 62017)
        var cache = RasterContent(format: .rgba16u)
        cache.editExact16(in: IntRect(origin: p, size: .init(width: 1, height: 1))) { _, _ in words }
        let shape = ShapeContent(kind: .ellipse, rect: CGRect(x: 24, y: 29, width: 2, height: 2))
        let layer = Layer(name: "Shape", content: .shape(shape, rendered: cache))
        session.perform("Add vector") { $0.layers = [layer]; $0.setActiveLayer(layer.id) }
        for turn: TransformRepeat in [.turn(.clockwise90), .flip(horizontal: true)] {
            SelectionTools.applyLayerTransform(turn, named: "Permute shape", in: session)
            let raster = try #require(session.document.activeLayer?.raster)
            let point = try #require(raster.contentBounds()?.origin)
            #expect(raster.exact16Pixel(at: point) == words)
            #expect(session.document.activeLayer?.kind == .shape)
        }
    }

    private func verify(_ raster: RasterContent, at point: IntPoint, color: RGBA) throws {
        #expect(raster.surface.format == .rgba16u)
        let actual = try #require(raster.exact16Pixel(at: point))
        let expected = SIMD4<Double>(color.simd)
        for c in 0..<4 {
            #expect(abs(Int(actual[c]) - Int(Exact16ResamplingReference.code(expected[c]))) <= 1, "\(point), channel \(c)")
        }
    }

    private func makeSession(format: PixelFormat = .rgba16u) -> EditorSession {
        let document = Document(size: .init(width: 160, height: 110), pixelFormat: format)
        let defaults = TestDefaults.make(#function)
        return EditorSession(document: document, name: "Exact Vector", app: AppModel(swatchDefaults: defaults), viewDefaults: defaults)
    }
}
