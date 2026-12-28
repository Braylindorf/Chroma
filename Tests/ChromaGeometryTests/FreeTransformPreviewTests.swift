import ChromaCore
@testable import ChromaRender
@testable import ChromaTestSupport
@testable import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Metal
import simd
import Testing

@MainActor
@Suite(.serialized) struct FreeTransformPreviewTests {
    private let size = IntSize(width: 200, height: 180)
    private let origin = IntPoint(x: 42, y: 43)

    private func pixels(format: PixelFormat = .rgba8) -> Layer {
        var pattern = PixelBuffer(width: 48, height: 40)
        for y in 0..<pattern.height {
            for x in 0..<pattern.width {
                let color = RGBA(r: Float(x) / 47, g: Float(y) / 39, b: 0.35, a: x < 4 ? 0.4 : 1)
                pattern.setPixel(x, y, color.premultiplied)
            }
        }
        return Layer.pixels("Screenshot", buffer: pattern, at: origin, format: format)
    }

    private func session(_ layer: Layer, selection: Selection? = nil,
                         interpolation: Interpolation = .bilinear, canvasSize: IntSize? = nil,
                         pixelFormat: PixelFormat? = nil, colorMode: ColorMode = .rgb,
                         profile: WorkingColorProfile? = nil) -> EditorSession {
        let defaults = TestDefaults.make("free-transform-preview")
        let app = AppModel(swatchDefaults: defaults)
        app.openWindow = nil
        app.toolOptions.selection.interpolation = interpolation
        let format = pixelFormat ?? layer.raster?.surface.format ?? .rgba8
        var document = Document(size: canvasSize ?? size, pixelFormat: format, layers: [layer])
        document.colorMode = colorMode
        if let profile { document.colorProfile = profile }
        document.setActiveLayer(layer.id)
        document.selection = selection
        let session = EditorSession(document: document, name: "Free Transform", app: app, viewDefaults: defaults)
        session.viewport = Viewport(zoom: 1)
        return session
    }

    private func drag(_ tool: any Tool, _ session: EditorSession, from: CGPoint, to: CGPoint,
                      modifiers: ToolModifiers = []) {
        tool.mouseDown(ToolEvent(location: from, modifiers: modifiers), session)
        tool.mouseDragged(ToolEvent(location: to, modifiers: modifiers, timestamp: 1), session)
        tool.mouseUp(ToolEvent(location: to, modifiers: modifiers, timestamp: 2), session)
    }

    private func frame(_ session: EditorSession, using worker: CanvasPreparation,
                       grid: DisplayGrid = .full) throws -> CanvasFrame {
        try #require(try worker.prepare(session.document, dirty: .zero, selection: session.document.selection,
                                        pixelFormat: .rgba16Float, target: CanvasTarget(rect: session.document.bounds, grid: grid),
                                        transform: session.transformPreview))
    }

    private func read(_ frame: CanvasFrame) throws -> PixelBuffer { try read(frame.image) }

    private func read(_ source: any MTLTexture) throws -> PixelBuffer {
        let context = MetalContext.shared
        let texture = try context.makeTexture(width: source.width, height: source.height)
        let command = try context.makeFrameCommand(label: "Read Free Transform test frame")
        let blit = try #require(command.makeBlitCommandEncoder())
        blit.copy(from: source, origin: .init(), size: .init(width: texture.width, height: texture.height, depth: 1),
                  to: texture, origin: .init())
        blit.endEncoding()
        try command.complete()
        return context.readback(texture)
    }

    private func compare(_ preview: PixelBuffer, _ committed: PixelBuffer, tolerance: Float = 0.025,
                         _ comment: Comment? = nil, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(preview.size == committed.size, comment, sourceLocation: sourceLocation)
        var largestError: Float = 0
        for y in 0..<min(preview.height, committed.height) {
            for x in 0..<min(preview.width, committed.width) {
                let d = simd_abs(preview.pixel(x, y) - committed.pixel(x, y))
                largestError = max(largestError, d.x, d.y, d.z, d.w)
            }
        }
        #expect(largestError <= tolerance, comment, sourceLocation: sourceLocation)
    }

    enum Mode: CaseIterable {
        case move, scale, rotate, distort, perspective

        var drag: (CGPoint, CGPoint, ToolModifiers) {
            switch self {
            case .move: (CGPoint(x: 66, y: 63), CGPoint(x: 103.25, y: 82.75), [.control])
            case .scale: (CGPoint(x: 90, y: 83), CGPoint(x: 108.4, y: 97.5), [.control])
            case .rotate: (CGPoint(x: 66, y: 19), CGPoint(x: 89.4, y: 30.2), [])
            case .distort: (CGPoint(x: 90, y: 83), CGPoint(x: 99.7, y: 97.3), [.command, .control])
            case .perspective: (CGPoint(x: 90, y: 83), CGPoint(x: 99.7, y: 85.3), [.command, .control, .option, .shift])
            }
        }
    }

    @Test(arguments: [false, true], [Interpolation.bicubic, .nearestNeighbor])
    func enlargingSmallVectorsMatchesTheCommitDuringTheDrag(isText: Bool, interpolation: Interpolation) throws {
        try checkEnlargedVector(isText: isText, interpolation: interpolation, format: .rgba8, mode: .rgb)
    }

    @Test(arguments: [false, true], [ColorMode.rgb, .grayscale])
    func enlargingVectorsInExact16BitDocumentsStaysCrispDuringTheDrag(isText: Bool, mode: ColorMode) throws {
        try checkEnlargedVector(isText: isText, interpolation: .bicubic, format: .rgba16u, mode: mode)
    }

    @Test func shrinkingAHardOutlineKeepsItsOnePixelMinimumDuringTheDrag() throws {
        var shape = ShapeContent(kind: .rectangle(cornerRadius: 0), rect: CGRect(x: 20.1, y: 20.1, width: 40, height: 40),
                                 fill: nil, stroke: .black, strokeWidth: 1)
        shape.antialiased = false
        let raster = ShapeRenderer.render(shape, colorSpace: ColorProfile.sRGB.cgColorSpace, format: .rgba16u)
        let session = session(Layer(name: "Outline", content: .shape(shape, rendered: raster)))
        let worker = CanvasPreparation(compositor: Compositor())
        SelectionTools.beginFreeTransform(session)
        let tool = session.tool(for: .move)
        let bounds = try #require(raster.planeBounds()).cgRect
        let corner = CGPoint(x: bounds.maxX, y: bounds.maxY)
        tool.mouseDown(ToolEvent(location: corner, modifiers: [.control]), session)
        tool.mouseDragged(ToolEvent(location: CGPoint(x: bounds.midX, y: bounds.midY), modifiers: [.control], timestamp: 1), session)
        let preview = try read(frame(session, using: worker))
        tool.commitPending(session)
        let committed = try read(frame(session, using: worker))
        #expect(try #require(committed.opaqueBounds()).width < 30)
        compare(preview, committed, tolerance: 0.008)
    }

    /// Redrawing a half-pixel edge after reflection rounds it onto the other side of a pixel center.
    @Test(arguments: [TransformField.width, .height])
    func flippingAHardShapePreviewsTheStoredPixels(_ field: TransformField) throws {
        var shape = ShapeContent(kind: .rectangle(cornerRadius: 0),
                                 rect: CGRect(x: 20.5, y: 20.5, width: 40, height: 40), fill: .black)
        shape.antialiased = false
        let raster = ShapeRenderer.render(shape, colorSpace: ColorProfile.sRGB.cgColorSpace, format: .rgba16u)
        let session = session(Layer(name: "Rectangle", content: .shape(shape, rendered: raster)))
        let worker = CanvasPreparation(compositor: Compositor())
        SelectionTools.beginFreeTransform(session)
        let box = try #require(SelectionTools.transformReadout(session)?.box)
        SelectionTools.enterTransformNumber(-100, for: field, box: box, in: session)
        _ = try #require(session.transformPreview)
        let preview = try read(frame(session, using: worker))
        session.tool(for: .move).commitPending(session)
        let committed = try read(frame(session, using: worker))
        #expect(committed.opaqueBounds() == raster.planeBounds())
        compare(preview, committed, tolerance: 0)
        session.undo()
        #expect(session.document.activeLayer?.shapeContent == shape)
    }

    @Test(arguments: [TransformField.width, .height], [false, true])
    func affineTransformRequiresACompleteVectorCache(field: TransformField, isText: Bool) throws {
        let colorSpace = ColorProfile.sRGB.cgColorSpace
        for side in [16_380.0, 16_400.0] {
            let layer: Layer
            if isText {
                var text = TextContent(string: String(repeating: "H", count: 512), fontName: "HelveticaNeue",
                                       fontSize: 24, origin: .zero)
                let source = LayerContent.text(text, rendered: RasterContent(format: .rgba16u))
                let ink = try #require(VectorDrawing.prepare(source, colorSpace: colorSpace)).bounds
                let scale = side / ink.width
                text.transform = field == .width ? CGAffineTransform(scaleX: scale, y: 1)
                    : CGAffineTransform(a: 0, b: scale, c: -1, d: 0, tx: 40, ty: 0)
                let cache = TextRenderer.render(text, colorSpace: colorSpace, format: .rgba16u)
                layer = Layer(name: "Text", content: .text(text, rendered: cache))
            } else {
                let rect = CGRect(x: 20, y: 20, width: field == .width ? side : 4, height: field == .height ? side : 4)
                var shape = ShapeContent(kind: .rectangle(cornerRadius: 0), rect: rect, fill: nil, stroke: .black, strokeWidth: 1)
                shape.antialiased = false
                let cache = ShapeRenderer.render(shape, colorSpace: colorSpace, format: .rgba16u)
                layer = Layer(name: "Shape", content: .shape(shape, rendered: cache))
            }
            let original = try #require(layer.raster)
            try #require(!original.surface.isEmpty)
            let session = session(layer)
            session.newLayer()
            session.undo()
            try #require(session.history.canRedo && !session.isDirty)
            SelectionTools.beginFreeTransform(session)
            let box = try #require(SelectionTools.transformReadout(session)?.box)
            SelectionTools.enterTransformNumber(200, for: field, box: box, in: session)
            _ = try #require(session.transformPreview)
            session.tool(for: .move).commitPending(session)
            if side == 16_380 {
                #expect(session.history.current.name == "Free Transform")
                let bounds = try #require(session.document.activeLayer?.raster?.contentBounds())
                #expect(max(bounds.width, bounds.height) > 32_000)
                session.undo()
            } else {
                #expect(session.statusMessage?.contains("raster") == true)
                #expect(session.history.canRedo)
            }
            #expect(!session.isDirty)
            let restored = try #require(session.document.activeLayer)
            let cache = try #require(restored.raster)
            #expect(cache.offset == original.offset)
            #expect(cache.surface.tiles.mapValues(\.version) == original.surface.tiles.mapValues(\.version))
            switch (restored.content, layer.content) {
            case (.text(let current, _), .text(let before, _)): #expect(current == before)
            case (.shape(let current, _), .shape(let before, _)): #expect(current == before)
            default: Issue.record("Expected editable content")
            }
        }
    }

    /// Only a small part of the outline is visible. Reducing the entire layer blurs its one-pixel stroke.
    @Test(arguments: [TransformField.width, .height], [false, true])
    func flippingAWideOutlineKeepsTheVisiblePixelsSharp(field: TransformField, imported: Bool) throws {
        for width in [4000.0, 9000.0] {
            try checkOutline(width: width, field: field, imported: imported)
        }
    }

    private func checkOutline(width: Double, field: TransformField, imported: Bool) throws {
        var shape = ShapeContent(kind: .rectangle(cornerRadius: 0),
                                 rect: CGRect(x: 20.1, y: 20.1, width: width, height: 40),
                                 fill: nil, stroke: .black, strokeWidth: 1)
        shape.antialiased = false
        var raster = ShapeRenderer.render(shape, colorSpace: ColorProfile.sRGB.cgColorSpace, format: .rgba16u)
        if imported { raster.declaredExtent = raster.planeBounds()?.offset(by: .zero - raster.offset) }
        let session = session(Layer(name: "Outline", content: .shape(shape, rendered: raster)))
        let worker = CanvasPreparation(compositor: Compositor())
        SelectionTools.beginFreeTransform(session)
        let box = try #require(SelectionTools.transformReadout(session)?.box)
        SelectionTools.enterTransformNumber(-100, for: field, box: box, in: session)
        let preview = try read(frame(session, using: worker))
        session.tool(for: .move).commitPending(session)
        let committed = try read(frame(session, using: worker))
        #expect(committed.opaqueBounds() != nil)
        compare(preview, committed, tolerance: 0)
    }

    /// An imported 16-bit plane is resampled by the commit, so the preview may not redraw it.
    @Test func importedExactPlanesPreviewTheirStoredPixels() throws {
        let shape = ShapeContent(kind: .ellipse, rect: CGRect(x: 35, y: 34, width: 21, height: 11), fill: .black)
        var raster = ShapeRenderer.render(shape, colorSpace: ColorProfile.sRGB.cgColorSpace, format: .rgba16u)
        raster.declaredExtent = raster.planeBounds()?.offset(by: .zero - raster.offset)
        let session = session(Layer(name: "Imported", content: .shape(shape, rendered: raster)))
        SelectionTools.beginFreeTransform(session)
        let bounds = try #require(raster.planeBounds())
        let corner = CGPoint(x: bounds.maxX, y: bounds.maxY)
        let tool = session.tool(for: .move)
        tool.mouseDown(ToolEvent(location: corner, modifiers: [.control]), session)
        tool.mouseDragged(ToolEvent(location: corner + CGPoint(x: 40, y: 20), modifiers: [.control], timestamp: 1), session)
        #expect(try #require(session.transformPreview).source.vectorContent == nil)
        tool.cancelPending(session)
    }

    private func checkEnlargedVector(isText: Bool, interpolation: Interpolation, format: PixelFormat, mode: ColorMode) throws {
        let layer: Layer
        let colorSpace = (mode == .grayscale ? WorkingColorProfile.genericGray() : .system(.sRGB)).rgbRepresentation.cgColorSpace
        if isText {
            let text = TextContent(string: "Test", fontName: "HelveticaNeue", fontSize: 10,
                                   origin: CGPoint(x: 35, y: 34))
            layer = Layer(name: text.string, content: .text(text, rendered: TextRenderer.render(text, colorSpace: colorSpace,
                                                                                                format: format)))
        } else {
            let shape = ShapeContent(kind: .ellipse, rect: CGRect(x: 35, y: 34, width: 21, height: 11), fill: .black)
            layer = Layer(name: "Ellipse", content: .shape(shape, rendered: ShapeRenderer.render(shape, colorSpace: colorSpace,
                                                                                                 format: format)))
        }
        let session = session(layer, interpolation: interpolation, colorMode: mode,
                              profile: mode == .grayscale ? .genericGray() : nil)
        let worker = CanvasPreparation(compositor: Compositor())
        SelectionTools.beginFreeTransform(session)
        let tool = session.tool(for: .move)
        let bounds = try #require(layer.raster?.planeBounds())
        let corner = CGPoint(x: bounds.maxX, y: bounds.maxY)
        tool.mouseDown(ToolEvent(location: corner, modifiers: [.control]), session)
        tool.mouseDragged(ToolEvent(location: corner + CGPoint(x: 88, y: 42), modifiers: [.control], timestamp: 1), session)
        let sample = try #require(session.transformPreview)
        #expect(sample.bounds.width > 3 * sample.source.bounds.width)
        #expect(session.document.activeLayer?.raster?.planeBounds() == bounds)
        let preview = try read(frame(session, using: worker))
        tool.commitPending(session)
        #expect(session.document.activeLayer?.kind == (isText ? .text : .shape))
        let committed = try read(frame(session, using: worker))
        compare(preview, committed, tolerance: 0.008)
    }

    @Test func previewDrawsVectorInkBeyondTheStoredCacheAcrossChunks() throws {
        var text = TextContent(string: "TE", fontName: "HelveticaNeue", fontSize: 14,
                               origin: CGPoint(x: 35, y: 34))
        let raster = TextRenderer.render(text, colorSpace: ColorProfile.sRGB.cgColorSpace)
        text.string = "TEST TEST TEST TEST TEST"
        let layer = Layer(name: text.string, content: .text(text, rendered: raster))
        let session = session(layer, canvasSize: IntSize(width: 1100, height: 360))
        let worker = CanvasPreparation(compositor: Compositor())
        SelectionTools.beginFreeTransform(session)
        let tool = session.tool(for: .move)
        let bounds = try #require(raster.planeBounds())
        let corner = CGPoint(x: bounds.maxX, y: bounds.maxY)
        let destination = corner + CGPoint(x: bounds.width * 4, y: bounds.height * 4)
        tool.mouseDown(ToolEvent(location: corner, modifiers: [.control]), session)
        tool.mouseDragged(ToolEvent(location: destination, modifiers: [.control], timestamp: 1), session)
        let sample = try #require(session.transformPreview)
        let preview = try read(frame(session, using: worker))
        #expect((preview.opaqueBounds()?.maxX ?? 0) > max(sample.bounds.maxX, 512))
        tool.commitPending(session)
        compare(preview, try read(frame(session, using: worker)), tolerance: 0.008)
    }

    @Test(arguments: Mode.allCases, [PixelFormat.rgba8, .rgba16f])
    func rasterPreviewMatchesBilinearCommit(_ mode: Mode, format: PixelFormat) throws {
        let layer = pixels(format: format)
        let session = session(layer)
        let worker = CanvasPreparation(compositor: Compositor())
        let base = try read(frame(session, using: worker))
        SelectionTools.beginFreeTransform(session)
        let tool = session.tool(for: .move)
        let (from, to, mods) = mode.drag
        drag(tool, session, from: from, to: to, modifiers: mods)
        let sample = try #require(session.transformPreview)
        #expect(!sample.isIdentity)
        #expect(session.document.activeLayer?.raster?.offset == origin)
        let staged = try frame(session, using: worker)
        #expect(staged.isFinal && staged.transform?.revision == sample.revision)
        let preview = try read(staged)
        #expect(preview != base)
        tool.commitPending(session)
        #expect(session.transformPreview == nil)
        #expect(session.history.current.name == "Free Transform")
        let committed = try read(frame(session, using: worker))
        compare(preview, committed)
        session.undo()
        #expect(try read(frame(session, using: worker)) == base)
    }

    private func patternFill(_ layer: Layer?) -> PatternFill? {
        if case .patternFill(let fill)? = layer?.content { fill } else { nil }
    }

    /// A linked pattern has the canvas for its box. It turns and scales live, in the drag and after it.
    @Test(arguments: ["move", "scale", "rotate"], [false, true])
    func aLinkedPatternPreviewsItsCommit(_ gesture: String, masked: Bool) throws {
        let cells = Pattern(name: "Cells", width: 3, height: 2, rgba8: Data([
            255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 0, 0, 0, 255, 255, 255, 0, 128, 0, 255, 255, 0
        ]))
        let fill = PatternFill(pattern: cells, scale: 4)
        var layer = Layer(name: "Pattern", content: .patternFill(fill))
        if masked {
            var mask = LayerMask(size: IntSize(width: 48, height: 40), fill: 255)
            mask.origin = origin
            mask.defaultValue = 0
            layer.mask = mask
        }
        let session = session(layer)
        let box = masked ? IntRect(origin: origin, size: IntSize(width: 48, height: 40)).cgRect : IntRect(size: size).cgRect
        let worker = CanvasPreparation(compositor: Compositor())
        let base = try read(frame(session, using: worker))
        SelectionTools.beginFreeTransform(session)
        let tool = session.tool(for: .move)
        let (from, to) = switch gesture {
        case "move": (CGPoint(x: box.midX, y: box.midY), CGPoint(x: box.midX + 17, y: box.midY + 8))
        case "scale": (CGPoint(x: box.maxX, y: box.maxY), CGPoint(x: box.maxX - 21, y: box.maxY - 11))
        default: (TransformPreview.rotationHandle(for: box.corners, zoom: 1), CGPoint(x: box.maxX, y: box.minY))
        }
        drag(tool, session, from: from, to: to, modifiers: gesture == "rotate" ? [] : .control)
        #expect(session.transformPreview?.isIdentity == false)
        #expect(patternFill(session.document.activeLayer) == fill)
        let preview = try read(frame(session, using: worker))
        #expect(preview != base)
        tool.commitPending(session)
        #expect(session.history.current.name == "Free Transform")
        let moved = try #require(patternFill(session.document.activeLayer))
        #expect(moved != fill && moved.storage === fill.storage)
        compare(preview, try read(frame(session, using: worker)), tolerance: masked ? 0.025 : 0.008)
        session.undo()
        #expect(try read(frame(session, using: worker)) == base)
    }

    /// A pattern over a layer's pixels turns and scales with them when it is linked. Perspective takes the pixels alone.
    @Test(arguments: [Mode.move, .scale, .rotate, .distort], [(true, false), (false, false), (true, true), (false, true)])
    func aPatternOverlayPreviewsItsCommit(_ mode: Mode, options: (linked: Bool, shape: Bool)) throws {
        let linked = options.linked
        let cells = Pattern(name: "Cells", width: 2, height: 2, rgba8: Data([
            255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 255, 255, 0, 255
        ]))
        var layer = pixels()
        if options.shape {
            let shape = ShapeContent(kind: .rectangle(cornerRadius: 0), rect: CGRect(x: 42, y: 43, width: 48, height: 40), fill: .black)
            layer = Layer(name: "Box", content: .shape(shape, rendered: ShapeRenderer.render(shape, colorSpace: ColorProfile.sRGB.cgColorSpace)))
        }
        let overlay = PatternOverlayEffect(pattern: cells, scale: 5, linkWithLayer: linked)
        layer.style = LayerStyle()
        layer.style?.patternOverlay = overlay
        let session = session(layer)
        let worker = CanvasPreparation(compositor: Compositor())
        let base = try read(frame(session, using: worker))
        SelectionTools.beginFreeTransform(session)
        let tool = session.tool(for: .move), (from, to, mods) = mode.drag
        drag(tool, session, from: from, to: to, modifiers: mods)
        #expect(session.document.activeLayer?.style?.patternOverlay == overlay)
        let preview = try read(frame(session, using: worker))
        #expect(preview != base)
        tool.commitPending(session)
        #expect(session.history.current.name == "Free Transform")
        let moved = try #require(session.document.activeLayer?.style?.patternOverlay)
        #expect((moved != overlay) == (linked && mode != .distort))
        // A distorted shape is previewed from its pixels and redrawn from its outline, so its edges differ a little.
        compare(preview, try read(frame(session, using: worker)), tolerance: options.shape && mode == .distort ? 0.08 : 0.025)
        session.undo()
        #expect(try read(frame(session, using: worker)) == base)
    }

    /// An unlinked pattern stays where it is while its mask moves, and has nothing to transform without one.
    @Test func anUnlinkedPatternStaysUnderItsMask() throws {
        let cells = Pattern(name: "Cells", width: 2, height: 1, rgba8: Data([255, 0, 0, 255, 0, 0, 255, 255]))
        let fill = PatternFill(pattern: cells, scale: 5, linkWithLayer: false)
        var layer = Layer(name: "Pattern", content: .patternFill(fill))
        let bare = session(layer)
        SelectionTools.beginFreeTransform(bare)
        #expect(!bare.isFreeTransforming)
        #expect(bare.statusMessage == "Link the pattern to the layer or add a linked mask to transform it.")
        var mask = LayerMask(size: IntSize(width: 48, height: 40), fill: 255)
        mask.origin = origin
        mask.defaultValue = 0
        layer.mask = mask
        let session = session(layer)
        SelectionTools.beginFreeTransform(session)
        let tool = session.tool(for: .move)
        let center = CGPoint(x: origin.x + 24, y: origin.y + 20)
        drag(tool, session, from: center, to: center + CGPoint(x: 13, y: 6), modifiers: .control)
        let worker = CanvasPreparation(compositor: Compositor())
        let preview = try read(frame(session, using: worker))
        tool.commitPending(session)
        #expect(session.document.activeLayer?.mask?.origin == origin + IntPoint(x: 13, y: 6))
        #expect(patternFill(session.document.activeLayer) == fill)
        compare(preview, try read(frame(session, using: worker)), tolerance: 0.008)
    }

    @Test func aLinkedPatternNamesWhyPerspectiveIsUnavailable() {
        let fill = PatternFill(pattern: Pattern.builtInPresets[0])
        let session = session(Layer(name: "Weave", content: .patternFill(fill)))
        #expect(session.layerTransformReason(.perspective) == "Rasterize “Weave” to use perspective on its pattern.")
        #expect(session.layerTransformReason(.scale) == nil)
    }

    @Test(arguments: [true, false]) func masksUseTheCorrectCoordinates(linked: Bool) throws {
        var layer = pixels()
        var mask = LayerMask(size: IntSize(width: 48, height: 40))
        mask.origin = origin
        mask.isLinked = linked
        for y in 0..<40 {
            for x in 0..<20 { mask.buffer[x, y] = 64 }
        }
        mask.touch()
        layer.mask = mask
        let session = session(layer, interpolation: .nearestNeighbor)
        let worker = CanvasPreparation(compositor: Compositor())
        SelectionTools.beginFreeTransform(session)
        let tool = session.tool(for: .move)
        drag(tool, session, from: CGPoint(x: 66, y: 63), to: CGPoint(x: 86, y: 73), modifiers: .control)
        let preview = try read(frame(session, using: worker))
        tool.commitPending(session)
        compare(preview, try read(frame(session, using: worker)), tolerance: 0.005)
        #expect(session.document.activeLayer?.mask?.origin == (linked ? IntPoint(x: 62, y: 53) : origin))
        #expect((preview.pixel(70, 70).w < 0.3) == linked)
    }

    @Test(arguments: [false, true], [false, true])
    func nestedGroupAndClippingStayInStackDuringPreview(inArtboard: Bool, adjusted: Bool) throws {
        var base = pixels()
        var style = LayerStyle()
        style.dropShadow = DropShadowEffect()
        base.style = style
        var clip = Layer.pixels("Clipped", buffer: PixelBuffer(width: 44, height: 35, fill: RGBA(white: 0.7)),
                               at: IntPoint(x: 54, y: 52), format: .rgba8)
        clip.isClippingMask = true
        clip.blendMode = .multiply
        clip.opacity = 0.6
        var adjustment = Layer(name: "Invert", content: .adjustment(.invert))
        var mask = LayerMask(size: IntSize(width: 36, height: 33), origin: IntPoint(x: 50, y: 49))
        mask.defaultValue = 0
        mask.buffer[0, 0] = 0
        mask.touch()
        if adjusted { mask.adjustments = MaskAdjustments(density: 0.8, feather: 12) }
        adjustment.mask = mask
        var group = Layer.group("Nested", children: [base, clip, adjustment])
        group.mask = mask
        group.blendMode = .normal
        group.opacity = 0.75
        var parent = Layer.group(inArtboard ? "Artboard" : "Outer group", children: [group])
        if inArtboard {
            parent.artboard = Artboard(rect: IntRect(x: 30, y: 30, width: 85, height: 65), background: .transparent)
        }
        let backdrop = Layer(name: "Backdrop", content: .solidColor(RGBA(white: 0.25)))
        let stationary = Layer.pixels("Stationary", buffer: PixelBuffer(width: 18, height: 12, fill: RGBA(white: 0.6)),
                                      at: IntPoint(x: 75, y: 65), format: .rgba8)
        var top = Layer.pixels("Top", buffer: PixelBuffer(width: 10, height: 11, fill: RGBA(white: 0.8)),
                               at: IntPoint(x: 80, y: 77), format: .rgba8)
        top.blendMode = .multiply
        top.opacity = 0.7
        let s = multiSession([backdrop, parent, stationary, top], selected: [group.id, base.id, top.id], active: group.id)
        let worker = CanvasPreparation(compositor: Compositor())
        let before = try read(frame(s, using: worker))
        s.beginLayerTransform()
        let tool = s.activeTool
        drag(tool, s, from: CGPoint(x: 67, y: 63), to: CGPoint(x: 84, y: 71), modifiers: .control)
        let preview = try read(frame(s, using: worker))
        #expect(preview != before)
        #expect(s.document.layer(clip.id)?.raster?.offset == clip.raster?.offset)
        #expect(tool.keyDown(.return, modifiers: [], s))
        let delta = IntPoint(x: 17, y: 8)
        #expect(s.document.layer(base.id)?.raster?.offset == origin + delta)
        #expect(s.document.layer(clip.id)?.raster?.offset == clip.raster.map { $0.offset + delta })
        #expect(s.document.layer(top.id)?.raster?.offset == top.raster.map { $0.offset + delta })
        #expect(s.document.layer(stationary.id)?.raster?.offset == stationary.raster?.offset)
        #expect(s.document.layer(group.id)?.mask?.origin == mask.origin + delta)
        #expect(s.document.layer(adjustment.id)?.mask?.origin == mask.origin + delta)
        #expect(s.document.layer(parent.id)?.artboard == parent.artboard)
        let committed = try read(frame(s, using: worker))
        compare(preview, committed, tolerance: 0.008)
        s.undo()
        #expect(try read(frame(s, using: worker)) == before)
        s.redo()
        #expect(try read(frame(s, using: worker)) == committed)
    }

    @Test func mixedContentNamesItsTypeLayerAndKeepsEditableGeometryDuringAffineTransforms() throws {
        let base = pixels()
        let space = ColorProfile.sRGB.cgColorSpace
        let shape = ShapeContent(kind: .ellipse, rect: CGRect(x: 35, y: 34, width: 21, height: 12), fill: .black)
        let vector = Layer(name: "Editable ellipse", content: .shape(shape, rendered: ShapeRenderer.render(shape, colorSpace: space)))
        let text = TextContent(string: "Title", fontSize: 17, origin: CGPoint(x: 20, y: 40))
        let title = Layer(name: "Editable title", content: .text(text, rendered: TextRenderer.render(text, colorSpace: space)))
        var backdrop = Layer(name: "Canvas fill", content: .solidColor(RGBA(white: 0.5)))
        backdrop.locks = [.position]
        var fill = Layer(name: "Masked fill", content: .solidColor(RGBA(white: 0.9)))
        var mask = LayerMask(size: IntSize(width: 16, height: 14), fill: 0, origin: IntPoint(x: 90, y: 20))
        mask.defaultValue = 0
        for i in 0..<100 { mask.buffer[i % 16, i / 16] = 255 }
        mask.touch()
        fill.mask = mask
        let s = multiSession([backdrop, fill, base, vector, title], selected: [backdrop.id, fill.id, base.id, vector.id, title.id], active: base.id)
        #expect(s.layerTransformReason(.perspective) == "Convert “Editable title” to a shape or rasterize it to use perspective.")
        SelectionTools.beginFreeTransform(s, mode: .perspective)
        #expect(!s.isFreeTransforming)
        s.beginLayerTransform()
        let tool = s.activeTool
        drag(tool, s, from: CGPoint(x: 67, y: 63), to: CGPoint(x: 78, y: 74), modifiers: .control)
        let worker = CanvasPreparation(compositor: Compositor())
        let preview = try read(frame(s, using: worker))
        tool.commitPending(s)
        let delta = IntPoint(x: 11, y: 11)
        #expect(s.document.layer(base.id)?.raster?.offset == origin + delta)
        #expect(s.document.layer(vector.id)?.kind == .shape)
        #expect(s.document.layer(title.id)?.kind == .text)
        // A fill stays a fill of the whole canvas. Only its linked mask goes along.
        #expect(s.document.layer(backdrop.id)?.kind == .solidColor && s.document.layer(fill.id)?.kind == .solidColor)
        #expect(s.document.layer(fill.id)?.mask?.origin == mask.origin + delta)
        compare(preview, try read(frame(s, using: worker)), tolerance: 0.008)
    }

    @Test func projectiveShapePreviewMatchesTheSameRasterAsPixels() throws {
        let shape = ShapeContent(kind: .ellipse, rect: CGRect(x: 42, y: 43, width: 48, height: 40), fill: .black)
        let raster = ShapeRenderer.render(shape, colorSpace: ColorProfile.sRGB.cgColorSpace, format: .rgba8)
        let vector = session(Layer(name: "Ellipse", content: .shape(shape, rendered: raster)))
        let pixels = session(Layer(name: "Cache", content: .pixels(raster)))
        let vectorWorker = CanvasPreparation(compositor: Compositor())
        let pixelWorker = CanvasPreparation(compositor: Compositor())
        let baseline = try read(frame(vector, using: vectorWorker))
        let bounds = try #require(raster.contentBounds())
        let start = CGPoint(x: bounds.maxX, y: bounds.maxY)
        let end = CGPoint(x: start.x + 10, y: start.y + 5)
        for editor in [vector, pixels] {
            SelectionTools.beginFreeTransform(editor, mode: .distort)
            drag(editor.activeTool, editor, from: start, to: end, modifiers: .control)
        }
        let vectorPreview = try #require(vector.transformPreview)
        #expect(vectorPreview.quad == pixels.transformPreview?.quad)
        #expect(vectorPreview.vectorAffine == nil)
        let preview = try read(frame(vector, using: vectorWorker))
        #expect(preview != baseline)
        compare(preview, try read(frame(pixels, using: pixelWorker)), tolerance: 0)
    }

    private func multiSession(_ layers: [Layer], selected: Set<LayerID>, active: LayerID) -> EditorSession {
        var document = Document(size: size, pixelFormat: .rgba8, layers: layers)
        document.setActiveLayer(active)
        document.selectedLayerIDs = selected
        let app = AppModel()
        app.openWindow = nil
        app.profileLibrary = ProfileLibrary(settings: ColorSettings(defaults: TestDefaults.make("multi-transform")), files: [])
        app.toolOptions.selection.interpolation = .nearestNeighbor
        let session = EditorSession(document: document, name: "Free Transform Layers", app: app)
        session.viewport = Viewport(zoom: 1)
        return session
    }

    @Test func liftedPreviewMovesCoverageAndRestoresIdentity() throws {
        let selection = Selection(rect: IntRect(x: 48, y: 47, width: 34, height: 32), canvas: size)
        let session = session(pixels(), selection: selection, interpolation: .nearestNeighbor)
        let worker = CanvasPreparation(compositor: Compositor())
        let base = try read(frame(session, using: worker))
        SelectionTools.beginFreeTransform(session)
        let tool = session.tool(for: .move)
        let start = CGPoint(x: 65, y: 63)
        tool.mouseDown(ToolEvent(location: start, modifiers: .control), session)
        let other = ToolEvent(location: CGPoint(x: 125, y: 93), modifiers: .control, timestamp: 1)
        tool.mouseDragged(other, session)
        let moved = try frame(session, using: worker)
        let preview = try read(moved)
        #expect(preview.pixel(65, 63).w == 0 && preview.pixel(125, 93).w == 1)
        #expect(moved.edges?.rect.contains(IntPoint(x: 125, y: 93)) == true)
        #expect(session.document.selection?.revision == selection.revision)

        tool.mouseDragged(ToolEvent(location: start, modifiers: .control, timestamp: 2), session)
        #expect(session.transformPreview?.isIdentity == true)
        #expect(try read(frame(session, using: worker)) == base)
        tool.mouseUp(other, session)
        tool.commitPending(session)
        #expect(session.document.selection?.bounds == selection.bounds?.offset(by: IntPoint(x: 60, y: 30)))
        compare(preview, try read(frame(session, using: worker)), tolerance: 0.005)
    }

    @Test(arguments: [false, true]) func vectorPreviewMovesAndCommitKeepsEditableContent(isText: Bool) throws {
        let layer: Layer
        if isText {
            let text = TextContent(string: "Chroma", fontName: "HelveticaNeue-Bold", fontSize: 38,
                                   color: .black, origin: CGPoint(x: 15, y: 30))
            layer = Layer(name: "Title", content: .text(text, rendered: TextRenderer.render(text, colorSpace: ColorProfile.sRGB.cgColorSpace)))
        } else {
            let shape = ShapeContent(kind: .rectangle(cornerRadius: 2),
                                     rect: CGRect(x: 38, y: 48, width: 46, height: 36), fill: .black)
            layer = Layer(name: "Badge", content: .shape(shape, rendered: ShapeRenderer.render(shape, colorSpace: ColorProfile.sRGB.cgColorSpace)))
        }
        let session = session(layer)
        let worker = CanvasPreparation(compositor: Compositor())
        let base = try read(frame(session, using: worker))
        let bounds = try #require(layer.raster?.contentBounds()).cgRect
        let start = CGPoint(x: bounds.midX, y: bounds.midY)
        SelectionTools.beginFreeTransform(session)
        let tool = session.tool(for: .move)
        drag(tool, session, from: start, to: CGPoint(x: start.x + 33, y: start.y + 27), modifiers: .control)
        let preview = try read(frame(session, using: worker))
        #expect(preview != base)
        tool.commitPending(session)
        #expect(session.document.activeLayer?.kind == layer.kind)
        let committed = try read(frame(session, using: worker))
        #expect(preview.opaqueBounds() == committed.opaqueBounds())
    }

    @Test func transformHandlesAndPixelsDrawInTheSameFrame() throws {
        let session = session(pixels())
        let compositor = Compositor()
        let view = size.cgSize
        let viewport = Viewport(zoom: 1, center: CGPoint(x: view.width / 2, y: view.height / 2))
        try compositor.renderViewportFrame(session.document, viewport: viewport, viewSize: view, backingScale: 1, dirty: nil)
        let base = try read(try #require(compositor.benchmarkDrawable))
        SelectionTools.beginFreeTransform(session)
        let tool = session.tool(for: .move)
        drag(tool, session, from: CGPoint(x: 66, y: 63), to: CGPoint(x: 118, y: 113), modifiers: .control)
        let sample = try #require(session.transformPreview)
        // The tool still uses the original handles until presentation promotes the displayed quad.
        #expect(tool.overlay(session).contains { if case .handles(let points) = $0 { points.first == CGPoint(x: 42, y: 43) } else { false } })
        try compositor.renderViewportFrame(session.document, viewport: viewport, viewSize: view, backingScale: 1,
                                           dirty: .zero, transform: sample)
        #expect(compositor.benchmarkFrameIsFinal)
        let preview = try read(try #require(compositor.benchmarkDrawable))
        #expect(preview.pixel(94, 93) == SIMD4<Float>(1, 1, 1, 1))
        #expect(preview.pixel(118, 113) != base.pixel(118, 113))
        #expect(SelectionTools.didPresentTransform(sample, in: session))
        #expect(tool.overlay(session).contains { if case .handles(let points) = $0 { points.first == sample.quad.first } else { false } })
        tool.cancelPending(session)
        #expect(!SelectionTools.didPresentTransform(sample, in: session))
    }

    @Test(arguments: [Mode.move, .scale, .rotate], [false, true])
    func groupDisclosureKeepsTheOpenTransform(mode: Mode, cancel: Bool) throws {
        let photo = pixels()
        let expand = mode == .scale
        let group = Layer(name: "Group", content: .group(GroupContent(children: [photo], isExpanded: !expand)))
        let editor = multiSession([group], selected: [photo.id], active: photo.id)
        let reference = multiSession([group], selected: [photo.id], active: photo.id)
        let (from, to, modifiers) = mode.drag
        for session in [editor, reference] {
            session.beginLayerTransform()
            drag(session.activeTool, session, from: from, to: to, modifiers: modifiers)
        }
        let preview = try #require(editor.transformPreview)
        #expect(!preview.isIdentity)
        #expect(SelectionTools.didPresentTransform(preview, in: editor))
        let handles = BoxHandles.points(preview.quad) + [TransformPreview.rotationHandle(for: preview.quad, zoom: 1)]
        editor.setGroupExpanded(group.id, expand)
        #expect(editor.activeTool.overlay(editor).contains {
            if case .handles(let points) = $0 { points == handles } else { false }
        })
        #expect(editor.transformPreview?.quad == preview.quad)
        #expect(editor.isFreeTransforming && editor.history.entries.count == 1)

        for session in [editor, reference] {
            if cancel {
                #expect(session.activeTool.keyDown(.escape, modifiers: [], session))
                #expect(session.history.entries.count == 1)
            } else {
                applyWithReturn(session)
            }
            #expect(!session.isFreeTransforming && session.transformPreview == nil)
        }
        guard case .group(let content)? = editor.document.layer(group.id)?.content else {
            Issue.record("Missing group")
            return
        }
        #expect(content.isExpanded == expand)
        let actual = try read(frame(editor, using: CanvasPreparation(compositor: Compositor())))
        let expected = try read(frame(reference, using: CanvasPreparation(compositor: Compositor())))
        compare(actual, expected, tolerance: 0)
    }

    @Test func groupDisclosureCannotReviveAStaleTransform() {
        let photo = pixels(), group = Layer.group("Group")
        let editor = multiSession([group, photo], selected: [photo.id], active: photo.id)
        editor.beginLayerTransform()
        let (from, to, modifiers) = Mode.move.drag
        drag(editor.activeTool, editor, from: from, to: to, modifiers: modifiers)
        editor.document.updateLayer(photo.id) { $0.opacity = 0.5 }
        editor.commit("Elsewhere")
        editor.setGroupExpanded(group.id, false)
        editor.activeTool.commitPending(editor)
        #expect(editor.history.current.name == "Elsewhere")
        #expect(editor.document.layer(photo.id)?.opacity == 0.5)
        #expect(editor.transformPreview == nil)
    }

    enum MaskMotion: CaseIterable {
        case move, turn, scale, skew, perspective, warp
    }

    private func transformMask(_ editor: EditorSession, by motion: MaskMotion) throws {
        let mode: TransformMode
        switch motion {
        case .move, .scale: mode = .scale
        case .turn: mode = .rotate
        case .skew: mode = .skew
        case .perspective: mode = .perspective
        case .warp: mode = .warp
        }
        SelectionTools.beginFreeTransform(editor, mode: mode)
        let tool = editor.activeTool
        let readout = try #require(SelectionTools.transformReadout(editor))
        let boxID = try #require(readout.box)
        switch motion {
        case .move: SelectionTools.enterTransformNumber(readout.numbers.x + 31, for: .x, box: boxID, in: editor)
        case .turn: SelectionTools.enterTransformNumber(23, for: .angle, box: boxID, in: editor)
        case .scale:
            SelectionTools.enterTransformNumber(145, for: .width, box: boxID, in: editor)
            SelectionTools.enterTransformNumber(74, for: .height, box: boxID, in: editor)
        case .skew: SelectionTools.enterTransformNumber(18, for: .horizontalSkew, box: boxID, in: editor)
        case .perspective:
            let box = try #require(tool.overlay(editor).compactMap { item -> [CGPoint]? in
                if case .handles(let points) = item { return points }
                return nil
            }.first)
            drag(tool, editor, from: box[1], to: box[1] + CGPoint(x: 15, y: 5))
        case .warp: SelectionTools.setWarpStyle(.arc, box: boxID, in: editor)
        }
        #expect(editor.transformPreview?.isIdentity == false)
    }

    /// Presses Return and waits for the layers, so that what is drawn next is the commit and not the preview that stays
    /// while a worker makes it.
    private func applyWithReturn(_ editor: EditorSession, sourceLocation: SourceLocation = #_sourceLocation) {
        let steps = editor.history.entries.count
        #expect(editor.activeTool.keyDown(.return, modifiers: [], editor), sourceLocation: sourceLocation)
        editor.endPendingToolEdits()
        #expect(editor.transformPreview == nil && editor.history.entries.count == steps + 1, sourceLocation: sourceLocation)
    }

    private func adjustableMask(word: Bool, outside: UInt8, feather: Double, density: Double = 0.73) -> LayerMask {
        let size = IntSize(width: 103, height: 81)
        var mask = LayerMask(size: size, fill: outside, origin: IntPoint(x: 98, y: 97))
        mask.defaultValue = outside
        func code(_ x: Int, _ y: Int) -> UInt16 {
            let stripe = (x / 7 + y / 11).isMultiple(of: 2)
            return stripe ? 56000 : 18000
        }
        if word {
            var words = GrayMask16(size: size, value: UInt16(outside) * 257)
            for y in 5..<76 { for x in 4..<99 { words.data[y * size.width + x] = code(x, y) } }
            mask.setWordBuffer(words)
        } else {
            for y in 5..<76 { for x in 4..<99 { mask.buffer[x, y] = UInt8(code(x, y) / 257) } }
        }
        mask.adjustments = MaskAdjustments(density: density, feather: feather)
        return mask
    }

    @Test(arguments: MaskMotion.allCases, [3.0, 40.0, 300.0])
    func adjustedPixelMaskPreviewsTheCommit(_ motion: MaskMotion, feather: Double) throws {
        for word in [false, true] {
            var fill = Layer(name: "Masked fill", content: .solidColor(.black))
            fill.mask = adjustableMask(word: word, outside: word ? 255 : 0, feather: feather)
            let editor = session(fill, canvasSize: IntSize(width: 312, height: 284), pixelFormat: word ? .rgba16u : .rgba8)
            let full = CanvasPreparation(compositor: Compositor()), fit = CanvasPreparation(compositor: Compositor())
            try transformMask(editor, by: motion)
            let before = try read(frame(editor, using: full))
            let reduced = try read(frame(editor, using: fit, grid: DisplayGrid(factor: 4)))
            applyWithReturn(editor)
            compare(before, try read(frame(editor, using: full)), "word mask: \(word), 100%")
            compare(reduced, try read(frame(editor, using: fit, grid: DisplayGrid(factor: 4))), "word mask: \(word), fit")
        }
    }

    @Test func largeMinifiedMasksKeepTheirWideFeather() throws {
        let size = IntSize(width: 1600, height: 1500)
        // Stripes finer than a display pixel: sampled without their smaller copies they turn into one of their two grays.
        var mask = LayerMask(size: size, fill: 0)
        mask.adjustments = MaskAdjustments(density: 0.73, feather: 50)
        mask.buffer.data.withUnsafeMutableBufferPointer { samples in
            for y in 100..<1400 {
                for x in 100..<1500 {
                    samples[y * size.width + x] = x % 4 >= 2 ? 230 : 45
                }
            }
        }
        var fill = Layer(name: "Masked fill", content: .solidColor(.black))
        fill.mask = mask
        let editor = session(fill, canvasSize: size)
        let worker = CanvasPreparation(compositor: Compositor())
        let grid = DisplayGrid(factor: 4)
        try transformMask(editor, by: .move)
        let preview = try read(frame(editor, using: worker, grid: grid))
        #expect(editor.activeTool.keyDown(.return, modifiers: [], editor))
        compare(preview, try read(frame(editor, using: worker, grid: grid)))
    }

    @Test(arguments: [MaskMotion.perspective, .warp], [false, true])
    func featheredVectorMaskPreviewsTheCommit(_ motion: MaskMotion, combined: Bool) throws {
        var fill = Layer(name: "Masked fill", content: .solidColor(.black))
        let path = VectorPath(name: "Clip", subpaths: [Subpath(anchors: [
            CGPoint(x: 106, y: 103), CGPoint(x: 195, y: 105), CGPoint(x: 171, y: 171), CGPoint(x: 110, y: 164)
        ].map { PathAnchor($0) }, isClosed: true)])
        var vector = try #require(VectorMask(path: path))
        vector.adjustments = MaskAdjustments(density: 0.86, feather: 17)
        fill.vectorMask = vector
        if combined { fill.mask = adjustableMask(word: true, outside: 0, feather: 40) }
        let editor = session(fill, canvasSize: IntSize(width: 312, height: 284), pixelFormat: combined ? .rgba16u : .rgba8)
        let worker = CanvasPreparation(compositor: Compositor()), fit = CanvasPreparation(compositor: Compositor())
        let grid = DisplayGrid(factor: 4)
        try transformMask(editor, by: motion)
        let before = try read(frame(editor, using: worker))
        let reduced = try read(frame(editor, using: fit, grid: grid))
        applyWithReturn(editor)
        compare(before, try read(frame(editor, using: worker)))
        compare(reduced, try read(frame(editor, using: fit, grid: grid)))
    }

    @Test func movingMaskClearsItsOldFeather() throws {
        var fill = Layer(name: "Masked fill", content: .solidColor(.black))
        fill.mask = adjustableMask(word: false, outside: 0, feather: 40)
        let editor = session(fill, canvasSize: IntSize(width: 660, height: 360))
        let worker = CanvasPreparation(compositor: Compositor())
        let settled = try read(frame(editor, using: worker))
        try transformMask(editor, by: .move)
        let first = try read(frame(editor, using: worker))
        let point = IntPoint(x: 113, y: 132)
        #expect(first.pixel(point.x, point.y).w > 0.29)
        let readout = try #require(SelectionTools.transformReadout(editor))
        let boxID = try #require(readout.box)
        SelectionTools.enterTransformNumber(readout.numbers.x + 360, for: .x, box: boxID, in: editor)
        let moved = try read(frame(editor, using: worker))
        #expect(abs(moved.pixel(point.x, point.y).w - moved.pixel(30, point.y).w) < 0.001)
        #expect(editor.activeTool.keyDown(.return, modifiers: [], editor))
        compare(moved, try read(frame(editor, using: worker)))
        editor.undo()
        #expect(try read(frame(editor, using: worker)) == settled)
        editor.redo()
        compare(moved, try read(frame(editor, using: worker)))
    }

    /// The soft edge reaches past the mask, where it was and where it goes.
    @Test(arguments: [false, true])
    func oneLongMoveRedrawsBothSoftEdges(vector: Bool) throws {
        var fill = Layer(name: "Masked fill", content: .solidColor(.black))
        if vector {
            let corners = [CGPoint(x: 100, y: 100), CGPoint(x: 200, y: 100), CGPoint(x: 200, y: 180), CGPoint(x: 100, y: 180)]
            let path = VectorPath(name: "Clip", subpaths: [Subpath(anchors: corners.map { PathAnchor($0) }, isClosed: true)])
            fill.vectorMask = try #require(VectorMask(path: path))
            fill.vectorMask?.adjustments = MaskAdjustments(feather: 40)
        } else {
            fill.mask = adjustableMask(word: false, outside: 0, feather: 40, density: 1)
        }
        let editor = session(fill, canvasSize: IntSize(width: 660, height: 360))
        let worker = CanvasPreparation(compositor: Compositor())
        let settled = try read(frame(editor, using: worker))
        #expect(settled.pixel(88, 140).w > 0.1)
        SelectionTools.beginFreeTransform(editor, mode: .scale)
        let readout = try #require(SelectionTools.transformReadout(editor))
        SelectionTools.enterTransformNumber(readout.numbers.x + 360, for: .x, box: try #require(readout.box), in: editor)
        let moved = try read(frame(editor, using: worker))
        #expect(moved.pixel(88, 140).w < 0.01 && moved.pixel(448, 140).w > 0.1)
        #expect(editor.activeTool.keyDown(.return, modifiers: [], editor))
        compare(moved, try read(frame(editor, using: CanvasPreparation(compositor: Compositor()))))
    }

    /// Coverage past the canvas edge casts its shadow into the picture.
    @Test(arguments: [false, true])
    func softEdgesPastTheCanvasCastTheirShadow(vector: Bool) throws {
        func picture(shift: Int, transformed: Bool) throws -> PixelBuffer {
            var fill = Layer(name: "Styled fill", content: .solidColor(.white))
            let x = CGFloat(shift - 131)
            if vector {
                let corners = [CGPoint(x: x, y: 100), CGPoint(x: x + 100, y: 100), CGPoint(x: x + 100, y: 180), CGPoint(x: x, y: 180)]
                let path = VectorPath(name: "Clip", subpaths: [Subpath(anchors: corners.map { PathAnchor($0) }, isClosed: true)])
                fill.vectorMask = try #require(VectorMask(path: path))
                fill.vectorMask?.adjustments = MaskAdjustments(feather: 20)
            } else {
                var mask = adjustableMask(word: false, outside: 0, feather: 20, density: 1)
                mask.origin = IntPoint(x: shift - 131, y: 105)
                fill.mask = mask
            }
            var style = LayerStyle()
            var shadow = DropShadowEffect()
            shadow.distance = 30
            shadow.size = 10
            style.dropShadow = shadow
            fill.style = style
            let editor = session(fill, canvasSize: IntSize(width: 260 + shift, height: 284))
            let worker = CanvasPreparation(compositor: Compositor())
            _ = try frame(editor, using: worker)
            try transformMask(editor, by: .move)
            if !transformed { #expect(editor.activeTool.keyDown(.return, modifiers: [], editor)) }
            return try read(frame(editor, using: worker)).cropped(to: IntRect(x: shift, y: 0, width: 260, height: 284))
        }
        let whole = try picture(shift: 256, transformed: false)
        #expect(whole.pixel(5, 150).w > 0.1)
        compare(try picture(shift: 0, transformed: false), whole, "settled")
        compare(try picture(shift: 0, transformed: true), whole, "preview")
    }

    @Test func styledMaskPreviewIncludesTheHaloAcrossChunks() throws {
        var fill = Layer(name: "Styled fill", content: .solidColor(.white))
        var mask = adjustableMask(word: false, outside: 0, feather: 40, density: 1)
        mask.origin = IntPoint(x: 430, y: 105)
        fill.mask = mask
        var style = LayerStyle()
        var shadow = DropShadowEffect()
        shadow.distance = 25
        shadow.size = 21
        style.dropShadow = shadow
        fill.style = style
        let editor = session(fill, canvasSize: IntSize(width: 660, height: 360))
        let worker = CanvasPreparation(compositor: Compositor())
        _ = try frame(editor, using: worker)
        try transformMask(editor, by: .move)
        let preview = try read(frame(editor, using: worker))
        #expect(preview.pixel(512, 135).w > 0.2)
        #expect(editor.activeTool.keyDown(.return, modifiers: [], editor))
        let fresh = CanvasPreparation(compositor: Compositor())
        compare(preview, try read(frame(editor, using: fresh)))
        compare(preview, try read(frame(editor, using: worker)))
    }

    @Test(arguments: [ColorMode.rgb, .grayscale, .lab])
    func liftedSelectionKeepsItsAdjustedMaskStationary(_ mode: ColorMode) throws {
        let format: PixelFormat = mode == .lab ? .rgba16u : .rgba32f
        var layer = Layer.pixels("Picture", buffer: PixelBuffer(width: 216, height: 170, fill: .white),
                                 at: IntPoint(x: 30, y: 44), format: format)
        let mask = adjustableMask(word: mode == .lab, outside: mode == .lab ? 0 : 255, feather: 40)
        layer.mask = mask
        let canvas = IntSize(width: 312, height: 284)
        let selection = Selection(rect: IntRect(x: 65, y: 95, width: 64, height: 64), canvas: canvas)
        let editor = session(layer, selection: selection, canvasSize: canvas, colorMode: mode)
        let worker = CanvasPreparation(compositor: Compositor())
        try transformMask(editor, by: .move)
        let preview = try read(frame(editor, using: worker))
        #expect(editor.activeTool.keyDown(.return, modifiers: [], editor))
        #expect(editor.document.activeLayer?.mask?.origin == mask.origin)
        compare(preview, try read(frame(editor, using: worker)))
    }

    @Test(arguments: [0.0, 0.37])
    func densityRemapsStoredAndOutsideValues(_ density: Double) throws {
        var fill = Layer(name: "Masked fill", content: .solidColor(.black))
        fill.mask = adjustableMask(word: false, outside: 0, feather: density == 0 ? 300 : 0, density: density)
        let editor = session(fill, canvasSize: IntSize(width: 312, height: 284))
        let worker = CanvasPreparation(compositor: Compositor())
        try transformMask(editor, by: .move)
        let preview = try read(frame(editor, using: worker))
        #expect(abs(preview.pixel(15, 15).w - Float(1 - density)) < 0.001)
        #expect(editor.activeTool.keyDown(.return, modifiers: [], editor))
        compare(preview, try read(frame(editor, using: worker)))
    }

    @Test func standardMaskTranslationMatchesByteForByte() throws {
        var fill = Layer(name: "Masked fill", content: .solidColor(.black))
        fill.mask = adjustableMask(word: false, outside: 0, feather: 0, density: 1)
        let editor = session(fill, canvasSize: IntSize(width: 312, height: 284))
        let worker = CanvasPreparation(compositor: Compositor())
        try transformMask(editor, by: .move)
        let before = try read(frame(editor, using: worker))
        #expect(editor.activeTool.keyDown(.return, modifiers: [], editor))
        #expect(before == (try read(frame(editor, using: worker))))
    }

    @Test func bicubicCommitUsesSelectedInterpolationAndEscapeCancels() throws {
        let layer = pixels()
        let session = session(layer, interpolation: .bicubic)
        let worker = CanvasPreparation(compositor: Compositor())
        let base = try read(frame(session, using: worker))
        let tool = session.tool(for: .move)
        let (from, to, mods) = Mode.scale.drag
        SelectionTools.beginFreeTransform(session)
        drag(tool, session, from: from, to: to, modifiers: mods)
        _ = try frame(session, using: worker)
        tool.cancelPending(session)
        #expect(session.transformPreview == nil)
        #expect(try read(frame(session, using: worker)) == base)
        SelectionTools.beginFreeTransform(session)
        drag(tool, session, from: from, to: to, modifiers: mods)
        let sample = try #require(session.transformPreview)
        let raster = try #require(layer.raster)
        let expected = ImageOps.transform(raster, sourceRect: sample.source.bounds, to: sample.quad, interpolation: .bicubic)
        tool.commitPending(session)
        let actual = try #require(session.document.activeLayer?.raster)
        let actualPixels = actual.read(documentRect: session.document.bounds)
        let expectedPixels = expected.read(documentRect: session.document.bounds)
        compare(actualPixels, expectedPixels, tolerance: 0)
        let bilinear = ImageOps.transform(raster, sourceRect: sample.source.bounds, to: sample.quad, interpolation: .bilinear)
        let differsFromBilinear = actualPixels != bilinear.read(documentRect: session.document.bounds)
        #expect(differsFromBilinear)
    }
}
