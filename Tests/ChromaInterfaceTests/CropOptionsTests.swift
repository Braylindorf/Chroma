import AppKit
import ChromaCore
import ChromaIO
@testable import ChromaTestSupport
@testable import ChromaTools
@testable import ChromaUI
import Testing

@MainActor @Suite(.serialized) struct CropOptionsTests {
    private func submittedCrop() throws -> EditorSession {
        let size = IntSize(width: 800, height: 600)
        var document = Document(size: size)
        document.layers[0].mask = LayerMask(size: size)
        document.layers[0].mask?.buffer[50, 63] = 31
        document.slices = [Slice(rect: IntRect(x: 45, y: 60, width: 15, height: 6))]
        document.layers.append(.group("Folder"))
        let session = makeSession(document)
        let tool = session.activeTool
        tool.mouseDown(event(.zero, in: session), session)
        tool.mouseUp(event(CGPoint(x: 40, y: 50), in: session), session)
        try #require(tool.keyDown(.return, modifiers: [], session))
        // Publication is main-actor isolated. Return doesn't wait for the worker to clip the stack.
        try #require(tool.hasPendingState)
        try #require(session.document.size == size && session.history.entries.count == 1)
        return session
    }

    @Test func submittedCropSettlesBeforeLayerInsertionAndPublishesOnce() throws {
        let s = try submittedCrop()
        let size = IntSize(width: 760, height: 550)
        let maskID = s.document.layers[0].mask?.identity
        #expect(s.activeTool.keyDown(.return, modifiers: [], s))
        s.addSolidColorLayer(.black)
        #expect(!s.activeTool.hasPendingState)
        #expect(s.document.size == size && s.document.activeLayer?.mask?.size == size)
        let mask = try #require(s.document.layers[0].mask)
        #expect(mask.size == size && mask.isLinked && mask.identity == maskID)
        #expect(mask.value(atDocument: IntPoint(x: 10, y: 13)) == 31)
        #expect(s.document.layers[0].raster?.contentBounds() == s.document.bounds)
        #expect(s.document.slices.first?.rect == IntRect(x: 5, y: 10, width: 15, height: 6))
        #expect(s.viewport.center == CGPoint(x: 20, y: 0))
        #expect(s.history.entries.count == 3)
        s.undo()
        #expect(s.document.size == size && s.history.current.name == "Crop")
        s.undo()
        #expect(s.document.size == IntSize(width: 800, height: 600))
        s.redo()
        #expect(s.document.size == size)
    }

    @Test func submittedCropPublishesWithoutAnotherCommand() async throws {
        let s = try submittedCrop()
        s.viewport.center = CGPoint(x: 240, y: 150)
        let published = await eventually(within: 5) { !s.activeTool.hasPendingState }
        #expect(published)
        #expect(s.viewport.center == CGPoint(x: 200, y: 100))
        #expect(s.committedDocument.size == IntSize(width: 760, height: 550))
        #expect(s.history.entries.count == 2)
    }

    @Test func submittedCropFinishesBeforeDisclosureSaveBoundaryAndSwitch() throws {
        for command in ["disclosure", "save", "switch"] {
            let s = try submittedCrop()
            let tool = s.activeTool
            switch command {
            case "disclosure": s.setGroupDisclosure(s.document.layers[1].id, expanded: false)
            case "save": s.endPendingToolEdits()
            default: s.setActiveTool(.hand)
            }
            #expect(!tool.hasPendingState)
            #expect(s.committedDocument.size == IntSize(width: 760, height: 550))
            #expect(s.history.entries.count == 2)
        }
    }

    @Test func cancelledOrStaleCropCannotPublishOverTheDocument() throws {
        for command in ["escape", "undo", "stale"] {
            let s = try submittedCrop()
            let view = s.viewport
            switch command {
            case "escape": #expect(s.activeTool.keyDown(.escape, modifiers: [], s))
            case "undo": s.undo()
            default: s.document.layers[0].name = "Newer"
            }
            s.endPendingToolEdits()
            #expect(!s.activeTool.hasPendingState && s.viewport == view)
            #expect(s.history.entries.count == 1)
            #expect(s.document.size == IntSize(width: 800, height: 600))
            if command == "stale" { #expect(s.document.layers[0].name == "Newer") }
        }
    }

    @Test(arguments: [false, true])
    func cropIncludesThePrecedingColorMatch(similar: Bool) throws {
        let size = IntSize(width: 800, height: 600)
        var document = Document(size: size, background: .white)
        document.selection = Selection(rect: IntRect(x: 50, y: 60, width: 5, height: 5), canvas: size)
        let s = makeSession(document)
        let tool = s.activeTool
        tool.mouseDown(event(.zero, in: s), s)
        tool.mouseUp(event(CGPoint(x: 40, y: 50), in: s), s)
        s.growSelection(similar: similar)
        try #require(s.tool(for: .magicWand).hasPendingState)
        try #require(tool.keyDown(.return, modifiers: [], s))
        s.endPendingToolEdits()
        #expect(s.document.size == IntSize(width: 760, height: 550))
        #expect(s.document.selection?.bounds == s.document.bounds)
        #expect(s.history.entries.dropFirst().map(\.name) == [similar ? "Similar" : "Grow", "Crop"])
        s.undo()
        #expect(s.document.selection?.bounds == document.bounds)
        s.undo()
        #expect(s.document.selection == document.selection)
    }

    @Test(arguments: [29_999, 30_001])
    func savePanelUsesSubmittedCropDimensions(width: Int) throws {
        let size = IntSize(width: 60_000 - width, height: 10)
        let s = makeSession(Document(size: size, background: nil))
        s.options.selection.cropOutput.width = Double(width)
        s.options.selection.cropOutput.height = 10
        try #require(s.activeTool.keyDown(.return, modifiers: [], s))
        try #require(s.activeTool.hasPendingState)
        let panel = NSSavePanel()
        let picker = DocumentActions.prepareSavePanel(panel, for: s, format: .psd)
        let expected: SaveFormat = width > 30_000 ? .psb : .psd
        #expect(picker.selected == expected)
        #expect(panel.nameFieldStringValue == "Crop." + expected.rawValue)
        #expect(s.committedDocument.size.width == width)
    }

    @Test func oversizedCropIsRefusedBeforeSubmission() {
        let size = IntSize(width: 800, height: 600)
        let s = makeSession(Document(size: size))
        s.options.selection.cropOutput.width = 300_001
        #expect(s.activeTool.keyDown(.return, modifiers: [], s))
        #expect(!s.activeTool.hasPendingState)
        #expect(s.document.size == size && s.history.entries.count == 1)
        #expect(s.statusMessage?.contains("output dimensions") == true)
    }

    @Test func rotationBudgetsTheDenseSelectionAndPreservesHistoryOnRefusal() throws {
        let size = IntSize(width: 300, height: 1)
        var document = Document(size: size, background: nil)
        document.selection = Selection(rect: document.bounds, canvas: size)
        let session = makeSession(document)
        session.newLayer()
        session.undo()
        try #require(session.history.canRedo && !session.isDirty)
        let view = session.viewport
        GrayBuffer.$maximumMaskBytes.withValue(1024) {
            session.rotateCanvas(.arbitrary(degrees: 45))
            #expect(session.statusMessage?.contains("mask dimensions") == true)
            #expect(session.viewport == view)
            #expect(session.document.size == size)
            #expect(session.document.selection == document.selection)
            #expect(session.history.canRedo && !session.isDirty)
            session.resizeCanvas(to: IntSize(width: 300, height: 4), anchor: .center, fill: nil)
            #expect(session.document.size == size)
            #expect(session.history.canRedo && !session.isDirty)
            session.rotateCanvas(.clockwise90)
            #expect(session.document.size == IntSize(width: 1, height: 300))
            #expect(session.document.selection?.bounds == session.document.bounds)
            session.undo()
            #expect(session.document.selection == document.selection)
        }
    }

    @Test func rotationWithoutSelectionStillBudgetsLaterSelectionsAndLayerMasks() throws {
        let session = makeSession(Document(size: IntSize(width: 300, height: 1), background: nil))
        try GrayBuffer.$maximumMaskBytes.withValue(1024) {
            session.rotateCanvas(.arbitrary(degrees: 45))
            try #require(session.document.size == IntSize(width: 213, height: 213))
            let id = try #require(session.document.activeLayerID)
            session.newLayer()
            session.undo()
            try #require(session.history.canUndo && session.history.canRedo)
            #expect(session.availability.makeSelection != nil)
            #expect(session.availability.canAddMask != nil)
            #expect(session.availability.newEffectLayer != nil)
            let revision = session.historyRevision
            let dirty = session.isDirty
            let attempts: [() -> Void] = [
                { session.selectAll() }, { session.invertSelection() },
                { session.addMask(id, .revealAll) }, { session.addMask(id, .hideAll) },
                { session.addMask(id, .revealSelectionOrAll) },
                { session.addSolidColorLayer(.white) },
            ]
            for attempt in attempts {
                session.statusMessage = nil
                attempt()
                #expect(session.statusMessage?.contains("too large for a selection or layer mask") == true)
                #expect(session.document.selection == nil)
                #expect(session.document.layer(id)?.mask == nil)
                #expect(session.document.layers.count == 1)
                #expect(session.historyRevision == revision && session.isDirty == dirty)
                #expect(session.history.canUndo && session.history.canRedo)
            }
            session.redo()
            #expect(session.document.layers.count == 2)
            session.undo()
            session.undo()
            #expect(session.document.size == IntSize(width: 300, height: 1))
            session.selectAll()
            #expect(session.document.selection?.mask.data.count == 300)
        }
    }

    @Test func freshLayerMaskBudgetCountsBytesAtTheTargetDepth() throws {
        let session = makeSession(Document(size: IntSize(width: 32, height: 32), pixelFormat: .rgba16u, background: nil))
        let id = try #require(session.document.activeLayerID)
        GrayBuffer.$maximumMaskBytes.withValue(1024) {
            session.selectAll()
            #expect(session.document.selection?.mask.data.count == 1024)
            #expect(session.availability.canAddMask != nil)
            #expect(session.availability.newEffectLayer != nil)
            #expect(session.selectAndMaskReason(.layerMask, in: session.document) != nil)
            #expect(session.selectAndMaskReason(.newLayerWithMask, in: session.document) != nil)
            session.addMask(id, .revealSelection)
            #expect(session.document.layer(id)?.mask == nil)
            #expect(session.statusMessage?.contains("too large for a 16-bit layer mask") == true)
        }
        GrayBuffer.$maximumMaskBytes.withValue(2048) {
            #expect(session.availability.canAddMask == nil)
            session.addMask(id, .revealSelection)
            #expect(session.document.layer(id)?.mask != nil)
        }
    }

    @Test(arguments: [PixelFormat.rgba8, .rgba16u])
    func coverageCreationKeepsTheDocumentSaveable(format: PixelFormat) throws {
        let size = IntSize(width: 32, height: 16)
        let word = format == .rgba16u
        let bytes = size.area * (word ? 2 : 1)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".chroma")
        defer { try? FileManager.default.removeItem(at: url) }
        let session = makeSession(Document(size: size, pixelFormat: format, background: nil))
        let revision = session.historyRevision
        try GrayBuffer.$maximumMaskBytes.withValue(bytes - 1) {
            if word { session.addGradientFillLayer() } else { session.selectAll() }
            #expect(session.historyRevision == revision)
            #expect(session.statusMessage?.contains("Reduce the canvas size") == true)
            try DocumentIO.writeNative(session.committedDocument, to: url)
            let opened = try DocumentIO.read(from: url)
            #expect(opened.layers.count == 1 && opened.selection == nil)
        }
        try GrayBuffer.$maximumMaskBytes.withValue(bytes) {
            if word { session.addGradientFillLayer() } else { session.selectAll() }
            try DocumentIO.writeNative(session.committedDocument, to: url)
            let opened = try DocumentIO.read(from: url)
            if word {
                #expect(opened.activeLayer?.kind == .gradientFill)
                #expect(opened.activeLayer?.mask?.wordBuffer?.data == [UInt16](repeating: .max, count: size.area))
            } else {
                #expect(opened.selection?.bounds == opened.bounds)
            }
        }
    }

    @Test func reopenedCanvasBudgetsSelectionSourcesBeforeSampling() throws {
        let corners = [CGPoint(x: 1, y: 1), CGPoint(x: 8, y: 1), CGPoint(x: 8, y: 8)]
        let path = VectorPath(name: "Clip", subpaths: [Subpath(anchors: corners.map { PathAnchor($0) }, isClosed: true)])
        var original = Document(size: IntSize(width: 33, height: 32))
        original.layers[0].mask = LayerMask(size: IntSize(width: 4, height: 4))
        original.layers[0].vectorMask = VectorMask(path: path)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".chroma")
        defer { try? FileManager.default.removeItem(at: url) }
        try DocumentIO.writeNative(original, to: url)
        try GrayBuffer.$maximumMaskBytes.withValue(1024) {
            let session = try makeSession(DocumentIO.read(from: url))
            let id = try #require(session.document.activeLayerID)
            #expect(session.availability.loadSelection != nil)
            let attempts: [() -> Void] = [
                { session.selectLayerPixels(id) }, { session.selectMaskPixels(id) },
                { session.selectVectorMask(id) }, { session.makeSelection(fromPath: path) },
                { _ = session.selectColorRange(.white, fuzziness: 0) }, { session.selectSubject() },
            ]
            for attempt in attempts {
                session.statusMessage = nil
                attempt()
                #expect(session.statusMessage?.contains("too large for a selection or layer mask") == true)
                #expect(session.document.selection == nil)
                #expect(!session.history.canUndo && !session.isDirty)
            }
        }
    }

    @Test func sizedCropBudgetsTheIntermediateSelection() {
        var doc = Document(size: IntSize(width: 20, height: 1), background: nil)
        doc.selection = Selection(rect: doc.bounds, canvas: doc.size)
        var output = CropOutput()
        output.width = 8
        GrayBuffer.$maximumMaskBytes.withValue(100) {
            #expect(throws: (any Error).self) {
                try ImageOps.commitCrop(doc, rotation: (.identity, doc.size, true),
                                        rect: IntRect(x: 0, y: 0, width: 30, height: 30), aspect: 1,
                                        output: output, deletePixels: true, interpolation: .bilinear)
            }
        }
    }

    @Test(arguments: [300_002, 300_004])
    func trimMayReduceAnAlreadyOversizedSide(width: Int) {
        let size = IntSize(width: width, height: 2)
        var raster = RasterContent(format: .rgba8)
        let edge = PixelBuffer(width: 1, height: 2, fill: RGBA.white)
        raster.write(edge, atDocument: IntPoint(x: 1, y: 0))
        raster.write(edge, atDocument: IntPoint(x: width - 2, y: 0))
        let layer = Layer(name: "Edges", content: .pixels(raster))
        let session = makeSession(Document(size: size, pixelFormat: .rgba8, layers: [layer]))
        let trimmed = IntSize(width: width - 2, height: 2)
        session.trimTransparent()
        #expect(session.document.size == trimmed)
        #expect(session.document.layer(layer.id)?.raster?.contentBounds() == IntRect(size: trimmed))
        #expect(session.history.current.name == "Trim")
        session.undo()
        #expect(session.document.size == size)
        #expect(!session.isDirty)
        session.redo()
        #expect(session.document.size == trimmed)
    }

    @Test(arguments: [300_000, 300_002])
    func cropToSelectionChecksTheLimitBeforeChangingHistory(width: Int) throws {
        let size = IntSize(width: 300_004, height: 2)
        let rect = IntRect(x: 1, y: 0, width: width, height: 1)
        var document = Document(size: size, background: nil)
        document.selection = Selection(rect: rect, canvas: size)
        let session = makeSession(document)
        session.newLayer()
        session.undo()
        try #require(session.history.canRedo && !session.isDirty)
        let view = session.viewport
        session.cropToSelection()
        if width == 300_000 {
            #expect(session.document.size == rect.size)
            #expect(session.history.entries.last?.name == "Crop")
            #expect(!session.history.canRedo)
            session.undo()
        } else {
            #expect(session.statusMessage?.contains(300_000.formatted()) == true)
            #expect(session.viewport == view)
            let canRedo = session.history.canRedo
            #expect(canRedo)
        }
        #expect(session.document.size == size)
        #expect(session.document.selection?.bounds == rect)
        #expect(!session.isDirty)
    }

    @Test func oversizedRotationExplainsTheLimitWithoutCommitting() {
        let size = IntSize(width: 220_000, height: 220_000)
        let session = makeSession(Document(size: size, background: nil))
        session.rotateCanvas(.arbitrary(degrees: 45))
        #expect(session.document.size == size)
        #expect(session.history.entries.count == 1)
        #expect(session.statusMessage?.contains(300_000.formatted()) == true)
    }

    @Test(arguments: [false, true])
    func straightensEitherAxisInARotatedView(vertical: Bool) throws {
        let size = IntSize(width: 120, height: 100)
        var raster = RasterContent(format: .rgba8)
        var pixels = PixelBuffer(size: size)
        for y in 0..<size.height {
            for x in 0..<size.width {
                let light = vertical ? Double(x - 60) > -Double(y - 50) / 4
                                     : Double(y - 50) > Double(x - 60) / 4
                let gray: Float = light ? 1 : 0
                pixels.setPixel(x, y, SIMD4(gray, gray, gray, 1))
            }
        }
        raster.write(pixels, atDocument: .zero)
        let session = makeSession(Document(size: size, layers: [Layer(name: "Edge", content: .pixels(raster))]))
        let bar = Bar(session, scheme: .light)
        defer { bar.close() }
        let armed = bar.press("Straighten")
        try #require(armed, "The Crop bar offers Straighten")
        let tool = session.activeTool
        let a = event(vertical ? CGPoint(x: 68, y: 18) : CGPoint(x: 24, y: 41), in: session)
        let b = event(vertical ? CGPoint(x: 52, y: 82) : CGPoint(x: 96, y: 59), in: session)
        tool.mouseDown(a, session)
        tool.mouseDragged(b, session)
        tool.mouseUp(b, session)
        try #require(tool.keyDown(.return, modifiers: [], session))
        let result = try #require(session.document.activeLayer?.raster)
        let output = session.document.size
        #expect(output.width < size.width && output.height < size.height)
        for y in [0, output.height - 1] {
            for x in [0, output.width - 1] {
                #expect(result.pixel(atDocument: IntPoint(x: x, y: y)).w == 1)
            }
        }
        let length = vertical ? output.height : output.width
        let across = vertical ? output.width : output.height
        func edge(_ at: Int) -> Int? {
            (0..<across).first { i in
                result.pixel(atDocument: IntPoint(x: vertical ? i : at, y: vertical ? at : i)).x > 0.5
            }
        }
        let first = try #require(edge(length / 4))
        let last = try #require(edge(3 * length / 4))
        #expect(abs(first - last) <= 1)
    }

    @Test func sizedCropUsesExactDimensionsAndHasOneUndoStep() throws {
        let beforeSize = IntSize(width: 96, height: 72)
        let session = makeSession(Document(size: beforeSize, background: .white))
        let bar = Bar(session)
        defer { bar.close() }
        let typedW = bar.type("48", into: "W")
        try #require(typedW, "The Crop bar offers W")
        let typedH = bar.type("36", into: "H")
        try #require(typedH, "The Crop bar offers H")
        let typedResolution = bar.type("240", into: "Resolution")
        try #require(typedResolution, "The Crop bar offers Resolution")
        #expect(bar.isEnabled("Ratio", settlingOn: false) == false)
        let count = session.history.entries.count
        let tool = session.activeTool
        try #require(tool.keyDown(.return, modifiers: [], session))
        let expected = IntSize(width: 48, height: 36)
        #expect(session.document.size == expected)
        #expect(session.document.resolution == 240)
        #expect(session.history.entries.count == count + 1)
        session.undo()
        #expect(session.document.size == beforeSize)
        #expect(session.document.resolution == 72)
        session.redo()
        #expect(session.document.size == expected)
        #expect(session.document.resolution == 240)
        try #require(tool.keyDown(.return, modifiers: [], session))
        #expect(session.history.entries.count == count + 1)
    }

    @Test(arguments: [ColorMode.rgb, .grayscale, .lab])
    func sizedRotationSamplesNativePixelsDirectly(mode: ColorMode) throws {
        for depth in mode.supportedDepths {
            let size = IntSize(width: 96, height: 72)
            let format = mode.pixelFormat(for: depth)
            let raster = referenceRaster(size, format: format)
            var paint = Layer(name: "Pattern", content: .pixels(raster))
            paint.locks = .all
            paint.isVisible = false
            var document = Document(size: size, pixelFormat: format, layers: [paint])
            document.colorMode = mode
            let session = makeSession(document)
            let crop = try #require(session.activeTool as? CropTool)
            session.options.selection.cropOutput.width = 48
            session.options.selection.cropOutput.height = 36
            session.options.selection.cropOutput.resolution = 300
            session.options.selection.interpolation = .nearestNeighbor
            crop.setAngle(15, session)
            crop.commitPending(session)
            #expect(session.document.size == IntSize(width: 48, height: 36))
            #expect(session.document.resolution == 300)
            let output = try #require(session.document.activeLayer?.raster)
            #expect(output.surface.format == format)
            #expect(session.document.activeLayer?.isVisible == false)
            #expect(session.document.activeLayer?.locks == .all)
            // Aligning -15° expands 96 × 72 to 112 × 95. The integral crop starts at (8, 12).
            let points = (8..<28).flatMap { y in (8..<40).map { x in IntPoint(x: x, y: y) } }
            for point in points {
                let centered = CGPoint(x: Double(2 * point.x + 1 + 8) - 56,
                                       y: Double(2 * point.y + 1 + 12) - 47.5)
                let p = centered.applying(CGAffineTransform(rotationAngle: .pi / 12))
                let source = IntPoint(x: Int(floor(p.x + 48)), y: Int(floor(p.y + 36)))
                if format == .rgba16u {
                    #expect(output.exact16Pixel(at: point) == raster.exact16Pixel(at: source))
                } else {
                    #expect(output.pixel(atDocument: point) == raster.pixel(atDocument: source))
                }
            }
            session.undo()
            #expect(session.document.size == size && session.document.resolution == 72)
            #expect(session.document.activeLayer?.raster?.surface.tiles[.init(x: 0, y: 0)]?.storage
                    === raster.surface.tiles[.init(x: 0, y: 0)]?.storage)
            session.redo()
            #expect(session.document.resolution == 300)
            #expect(session.document.activeLayer?.raster?.surface.tiles[.init(x: 0, y: 0)]?.storage
                    === output.surface.tiles[.init(x: 0, y: 0)]?.storage)
        }
    }

    @Test(arguments: [false, true])
    func masksAndEditableGeometryFollowCropThenImageSize(deletePixels: Bool) throws {
        let size = IntSize(width: 96, height: 72)
        let rect = IntRect(x: 8, y: 12, width: 96, height: 72)
        let target = IntSize(width: 48, height: 36)
        let raster = referenceRaster(size, format: .rgba16u)
        var mask = LayerMask(size: .zero, fill: 37, origin: IntPoint(x: 10, y: 10))
        let maskSize = IntSize(width: 60, height: 50)
        mask.setWordBuffer(GrayMask16(size: maskSize, data: (0..<maskSize.area).map { UInt16(177 + 17 * $0) }))
        var paint = Layer(name: "Pattern", content: .pixels(raster))
        paint.mask = mask
        let shape = ShapeContent(kind: .rectangle(cornerRadius: 1), rect: CGRect(x: 20, y: 20, width: 22, height: 17))
        let text = TextContent(string: "Crop", fontSize: 10, origin: CGPoint(x: 23, y: 21))
        let shapeLayer = Layer(name: "Shape", content: .shape(shape, rendered: ShapeRenderer.render(shape, colorSpace: ColorProfile.sRGB.cgColorSpace, format: .rgba16u)))
        let textLayer = Layer(name: "Type", content: .text(text, rendered: TextRenderer.render(text, colorSpace: ColorProfile.sRGB.cgColorSpace, format: .rgba16u)))
        let board = Layer.artboard("Board", Artboard(rect: IntRect(x: 19, y: 17, width: 70, height: 45)),
                                   children: [paint, textLayer, shapeLayer])
        var doc = Document(size: size, pixelFormat: .rgba16u, layers: [board])
        doc.selection = Selection(rect: IntRect(x: 28, y: 18, width: 28, height: 31), canvas: size)
        doc.slices = [Slice(rect: IntRect(x: 12, y: 22, width: 30, height: 17))]
        doc.guides = [Guide(orientation: .vertical, position: 24)]
        doc.colorSamplers = [ColorSampler(at: CGPoint(x: 35.5, y: 25.5))]
        doc.workPath = VectorPath(name: "Path", subpaths: [Subpath(anchors: [PathAnchor(CGPoint(x: 15, y: 17))])])
        let reference = ImageOps.resizeImage(
            ImageOps.crop(ImageOps.rotateCanvas(doc, .arbitrary(degrees: -15), interpolation: .nearestNeighbor),
                          to: rect, deletePixels: deletePixels),
            to: target, interpolation: .nearestNeighbor)
        let session = makeSession(doc)
        let crop = try #require(session.activeTool as? CropTool)
        session.options.selection.cropOutput.width = 48
        session.options.selection.cropOutput.height = 36
        session.options.selection.interpolation = .nearestNeighbor
        session.options.selection.deleteCroppedPixels = deletePixels
        crop.setAngle(15, session)
        crop.commitPending(session)
        let result = session.document
        #expect(result.size == target)
        #expect(result.guides == reference.guides)
        #expect(result.slices == reference.slices)
        #expect(result.colorSamplers == reference.colorSamplers)
        #expect(result.workPath == reference.workPath)
        #expect(result.layer(board.id)?.artboard == reference.layer(board.id)?.artboard)
        #expect(result.selection?.coverage(20, 16) == 1)
        guard case .text(let newText, _)? = result.layer(textLayer.id)?.content,
              case .text(let oldText, _)? = reference.layer(textLayer.id)?.content,
              case .shape(let newShape, _)? = result.layer(shapeLayer.id)?.content,
              case .shape(let oldShape, _)? = reference.layer(shapeLayer.id)?.content else {
            Issue.record("Crop must preserve editable type and shape layers")
            return
        }
        #expect(newText == oldText)
        #expect(newShape == oldShape)
        let newMask = try #require(result.layer(paint.id)?.mask)
        #expect(newMask.identity == mask.identity)
        #expect(newMask.origin == reference.layer(paint.id)?.mask?.origin)
        #expect(newMask.size == reference.layer(paint.id)?.mask?.size)
        #expect(newMask.wordBuffer != nil)
        let outside = IntPoint(x: -1, y: 13)
        let after = try #require(result.layer(paint.id)?.raster?.exact16Pixel(at: outside))
        #expect((after.w != 0) == !deletePixels)
        session.undo()
        #expect(session.document.layer(paint.id)?.mask?.wordBuffer == mask.wordBuffer)
        session.redo()
        #expect(session.document.layer(paint.id)?.mask?.wordBuffer == newMask.wordBuffer)
    }

    @Test func straightenInterleavingAndEscapeKeepTheReleasedFrame() throws {
        let session = makeSession(Document(size: .init(width: 120, height: 100)))
        let tool = try #require(session.activeTool as? CropTool)
        tool.setAngle(10, session)
        func start() -> ToolEvent {
            tool.toggleStraightening(session)
            tool.mouseDown(event(CGPoint(x: 20, y: 30), in: session), session)
            let end = event(CGPoint(x: 95, y: 55), in: session)
            tool.mouseDragged(end, session)
            return end
        }
        let end = start()
        #expect(tool.overlay(session).contains { if case .line = $0 { true } else { false } })
        #expect(tool.keyDown(.escape, modifiers: [], session))
        tool.mouseUp(end, session)
        #expect(tool.hasPendingState && abs(tool.controls.angle - 10) < 1e-9)
        #expect(tool.keyDown(.escape, modifiers: [], session))
        #expect(!tool.hasPendingState)
        let commandEnd = start()
        session.perform("Rename") { doc in doc.layers[0].name = "Renamed" }
        tool.mouseUp(commandEnd, session)
        #expect(!tool.hasPendingState)
        #expect(session.history.entries.count == 2)
        #expect(session.document.layers[0].name == "Renamed")
        let undoEnd = start()
        session.undo()
        tool.mouseUp(undoEnd, session)
        #expect(!tool.hasPendingState && session.document.layers[0].name == "Renamed")
        let switchEnd = start()
        session.setActiveTool(.hand)
        tool.mouseUp(switchEnd, session)
        #expect(!tool.hasPendingState)
        session.setActiveTool(.crop)
        session.app.activeSession = session
        let documentEnd = start()
        let next = EditorSession(document: session.document, name: "Other", app: session.app)
        session.app.activeSession = next
        tool.mouseUp(documentEnd, session)
        #expect(!tool.hasPendingState)
        #expect(session.history.entries.count == 2)
    }

    @Test func switchingToolsWhileStraightenIsOnCommitsTheFrameAndDropsARefusedOne() {
        let size = IntSize(width: 120, height: 100)
        let session = makeSession(Document(size: size))
        let tool = session.activeTool as? CropTool
        tool?.setAngle(10, session)
        tool?.toggleStraightening(session)
        session.setActiveTool(.hand)
        #expect(session.history.entries.count == 2 && session.history.entries.last?.name == ToolID.crop.displayName)
        #expect(tool?.hasPendingState == false && tool?.controls.straightening == false)

        session.undo()
        session.perform("Select") { $0.selection = Selection(rect: IntRect(x: 10, y: 10, width: 20, height: 20), canvas: size) }
        session.setActiveTool(.crop)
        tool?.setAngle(10, session)
        session.options.selection.cropOutput.width = 20_000
        session.options.selection.cropOutput.height = 15_000
        session.setActiveTool(.hand)
        #expect(session.document.size == size && session.history.entries.count == 2)
        #expect(tool?.hasPendingState == false)
        #expect(session.statusMessage?.contains("supported raster or mask dimensions") == true)
    }

    @Test func optionsWithoutCropSettingsKeepTheirDefaults() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        var settings = SelectionOptions()
        settings.cropOutput.width = 10
        settings.cropOverlay = .diagonal
        let bytes = try encoder.encode(settings)
        #expect(try decoder.decode(SelectionOptions.self, from: bytes) == settings)
        var legacy = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        legacy.removeValue(forKey: "storedCropOutput")
        legacy.removeValue(forKey: "storedCropOverlay")
        let decoded = try decoder.decode(SelectionOptions.self, from: JSONSerialization.data(withJSONObject: legacy))
        #expect(decoded.cropOutput == CropOutput())
        #expect(decoded.cropOverlay == .ruleOfThirds)
    }

    @Test(arguments: CMYKFormat.allCases)
    func nativeCMYKEnablesCropAndRefusesResampling(format: CMYKFormat) throws {
        _ = NSApplication.shared
        let app = AppModel(swatchDefaults: TestDefaults.make("crop-ink-swatches"))
        app.profileLibrary = ProfileLibrary(settings: ColorSettings(defaults: TestDefaults.make("crop-ink-profiles")), files: [])
        let size = IntSize(width: 96, height: 72)
        let doc = Document(size: size, inkFormat: format, profile: try .generic())
        let session = EditorSession(document: doc, name: "Ink Crop", app: app)
        app.toolOptions.selection.cropOutput.width = 48
        #expect(session.options.selection.cropOutput == CropOutput())
        session.setActiveTool(.crop)
        #expect(session.activeToolID == .crop)
        let bar = Bar(session, scheme: format == .cmyk8 ? .light : .dark)
        defer { bar.close() }
        #expect(bar.isEnabled("Delete Cropped Pixels", settlingOn: true) == true)
        for label in ["Straighten", "Angle", "W", "H", "Resolution", "Clear"] {
            #expect(bar.isEnabled(label, settlingOn: false) == false, "\(bar.labels)")
        }
        let reason = InkOperation.rotate.reason(mode: .cmyk, depth: doc.bitDepth)
        let crop = try #require(session.activeTool as? CropTool)
        crop.toggleStraightening(session)
        #expect(!crop.controls.straightening)
        #expect(session.statusMessage == reason)
        crop.setAngle(11, session)
        #expect(crop.controls.angle == 0)
        #expect(session.statusMessage == reason)
        var output = CropOutput()
        output.width = 48
        session.options.selection.cropOutput = output
        crop.commitPending(session)
        #expect(session.statusMessage == reason)
        let flat = try #require(ImageOps.rotationGeometry(doc.size, .arbitrary(degrees: 0)))
        let tilted = try #require(ImageOps.rotationGeometry(doc.size, .arbitrary(degrees: 15)))
        #expect(throws: (any Error).self) {
            try ImageOps.commitCrop(doc, rotation: flat, rect: doc.bounds, aspect: 4.0 / 3,
                                    output: output, deletePixels: true, interpolation: .bilinear)
        }
        #expect(throws: (any Error).self) {
            try ImageOps.commitCrop(doc, rotation: tilted, rect: doc.bounds, aspect: 4.0 / 3,
                                    output: CropOutput(), deletePixels: true, interpolation: .bilinear)
        }
        #expect(session.history.entries.count == 1)
    }

    /// A layer that can't be resampled at the new size refuses the crop. It never keeps its old pixels in the new canvas.
    @Test func aTiltedCropThatCannotResampleALayerIsRefused() throws {
        let sheet = PixelBuffer(width: 200, height: 200, fill: RGBA.white)
        let doc = Document(size: IntSize(width: 40, height: 40),
                           layers: [.pixels("Sheet", buffer: sheet), Layer.pixels("Empty")])
        var output = CropOutput()
        output.width = 100_000
        let tilted = try #require(ImageOps.rotationGeometry(doc.size, .arbitrary(degrees: 15)))
        let rect = IntRect(x: 20, y: 20, width: 10, height: 10)
        #expect(throws: (any Error).self) {
            try ImageOps.commitCrop(doc, rotation: tilted, rect: rect, aspect: 1, output: output,
                                    deletePixels: false, interpolation: .bilinear)
        }
    }

    @Test func overlayFollowsTheFrameAndATinyLineDoesNotChangeIt() throws {
        let session = makeSession(Document(size: IntSize(width: 96, height: 72)))
        let tool = try #require(session.activeTool as? CropTool)
        func grid() -> CGPath? {
            for case .path(let path, .accent) in tool.overlay(session) { return path }
            return nil
        }
        #expect(grid() == nil)
        tool.setAngle(15, session)
        let thirds = try #require(grid())
        #expect(polygonVertices(thirds).count == 8)
        let first = polygonVertices(thirds)[0]
        let second = polygonVertices(thirds)[1]
        #expect(first.x != second.x && first.y != second.y)
        for (choice, count) in [(CropOverlay.grid, 28), (.diagonal, 8), (.goldenRatio, 8), (.none, 0)] {
            session.options.selection.cropOverlay = choice
            #expect(grid().map(polygonVertices)?.count ?? 0 == count)
        }
        tool.toggleStraightening(session)
        tool.mouseDown(event(CGPoint(x: 10, y: 10), in: session), session)
        tool.mouseUp(event(CGPoint(x: 10.5, y: 10.25), in: session), session)
        #expect(!tool.controls.straightening && abs(tool.controls.angle - 15) < 1e-9)
    }

    @Test func singleDimensionUsesTheFrameRatioAndClearKeepsTheFrame() throws {
        let session = makeSession(Document(size: IntSize(width: 96, height: 72)))
        let tool = try #require(session.activeTool as? CropTool)
        session.options.selection.cropRatio = .ratio(3, 2)
        session.options.selection.cropOutput.height = 32
        tool.commitPending(session)
        #expect(session.document.size == IntSize(width: 48, height: 32))
        session.options.selection.cropRatio = .free
        tool.setAngle(10, session)
        let bar = Bar(session)
        defer { bar.close() }
        let cleared = bar.press("Clear")
        #expect(cleared)
        #expect(session.options.selection.cropOutput == CropOutput())
        #expect(tool.hasPendingState && abs(tool.controls.angle - 10) < 1e-9)
    }

    @Test func oversizedSelectionOutputIsRejectedAsOneOperation() {
        let size = IntSize(width: 96, height: 72)
        var doc = Document(size: size)
        doc.selection = Selection(rect: IntRect(x: 10, y: 10, width: 20, height: 20), canvas: size)
        let session = makeSession(doc)
        session.options.selection.cropOutput.width = 20_000
        session.options.selection.cropOutput.height = 15_000
        session.options.selection.cropOutput.resolution = 240
        session.activeTool.commitPending(session)
        #expect(session.document.size == size)
        #expect(session.document.selection?.mask == doc.selection?.mask)
        #expect(session.document.resolution == 72)
        #expect(session.history.entries.count == 1)
        #expect(session.statusMessage?.contains("supported raster or mask dimensions") == true)
    }

    private func referenceRaster(_ size: IntSize, format: PixelFormat) -> RasterContent {
        var raster = RasterContent(format: format)
        func code(_ x: Int, _ y: Int) -> UInt16 { UInt16((x * 2377 + y * 1823) % 65521) }
        let bounds = IntRect(size: size)
        switch format {
        case .rgba16u:
            raster.editExact16(in: bounds) { p, _ in
                let value = code(p.x, p.y)
                return SIMD4(value, value, value, UInt16.max)
            }
        case .rgba32f:
            let pixels = (0..<bounds.area).map { index in
                let value = Float(code(index % size.width, index / size.width)) / 65535
                return SIMD4(value, value, value, 1)
            }
            raster.writeFloatPixels(pixels, in: bounds, selection: nil)
        default:
            var pixels = PixelBuffer(size: size)
            for y in 0..<size.height {
                for x in 0..<size.width {
                    let value = Float(code(x, y) % 256) / 255
                    pixels.setPixel(x, y, SIMD4(value, value, value, 1))
                }
            }
            raster.write(pixels, atDocument: .zero)
        }
        return raster
    }

    private func makeSession(_ document: Document) -> EditorSession {
        _ = NSApplication.shared
        let app = AppModel(swatchDefaults: TestDefaults.make("crop-swatches"))
        app.profileLibrary = ProfileLibrary(settings: ColorSettings(defaults: TestDefaults.make("crop-options")), files: [])
        let session = EditorSession(document: document, name: "Crop", app: app)
        session.viewSize = CGSize(width: 320, height: 240)
        session.viewport = Viewport(zoom: 2.5, center: CGPoint(x: 60, y: 50), rotation: 0.4)
        session.setActiveTool(.crop)
        return session
    }

    private func event(_ point: CGPoint, in session: EditorSession) -> ToolEvent {
        let view = session.viewport.documentToView(point, viewSize: session.viewSize)
        return ToolEvent(location: session.viewport.viewToDocument(view, viewSize: session.viewSize), viewLocation: view)
    }
}
