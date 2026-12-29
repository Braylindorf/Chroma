import ChromaCore
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Testing

@MainActor @Suite struct PhaseTwoEngineTests {
    private static let size = IntSize(width: 64, height: 56)
    private static let red = RGBA(r: 1, g: 0, b: 0)
    private static let blue = RGBA(r: 0, g: 0, b: 1)

    @Test(arguments: [PixelFormat.rgba8, .rgba16f, .rgba32f])
    func mixerBrushPicksUpWetColorAndPaintsOnlyTheSelection(_ format: PixelFormat) throws {
        let blueHalf = layer(format, patch: (IntRect(x: 0, y: 0, width: 32, height: 56), Self.blue))
        let session = makeSession(.mixerBrush, document: Document(size: Self.size, pixelFormat: format, layers: [blueHalf]))
        session.foregroundColor = Self.red
        session.options.paint.mixerBrush.brush = BrushSettings(diameter: 10, hardness: 1, spacing: 0.5)
        session.options.paint.mixerBrush.load = 1
        session.options.paint.mixerBrush.wet = 1
        session.options.paint.mixerBrush.mix = 1
        let selected = IntRect(x: 30, y: 0, width: 16, height: 56)
        session.setSelection(Selection(rect: selected, canvas: Self.size), name: "Select destination")
        gesture(session, from: at(30, 22), to: at(39, 22))
        session.endPendingToolEdits()
        let mixed = pixel(session, 33, 22)
        #expect(mixed.x > 0.4 && mixed.z > 0.04)
        #expect(pixel(session, 28, 22) == Self.blue.premultiplied)
        #expect(pixel(session, 48, 22) == .zero)
        #expect(session.history.current.name == "Mixer Brush Tool")
        session.undo()
        #expect(pixel(session, 33, 22) == .zero)
        session.redo()
        #expect(pixel(session, 33, 22) == mixed)
    }

    @Test func mixerBrushLoadsMergedFloat32AndHonorsAutomaticCleaning() throws {
        let precise: Float = 0.345_678_9
        let color = RGBA(r: precise, g: 0.2, b: 0.7)
        let source = layer(.rgba32f, patch: (IntRect(x: 24, y: 5, width: 20, height: 20), color))
        let target = layer(.rgba32f)
        let session = makeSession(.mixerBrush, document: Document(size: Self.size, pixelFormat: .rgba32f, layers: [source, target]))
        session.foregroundColor = Self.red
        session.options.paint.mixerBrush.brush = BrushSettings(diameter: 5, hardness: 1)
        session.options.paint.mixerBrush.load = 1
        session.options.paint.mixerBrush.wet = 0
        session.options.paint.mixerBrush.sampleAllLayers = true
        session.options.paint.mixerBrush.loadAfterStroke = false
        let reservoir = try #require(PaintTools.mixerBrushLoad(in: session))
        gesture(session, from: at(33, 15, modifiers: .option))
        session.endPendingToolEdits()
        #expect(abs(reservoir.color(foreground: Self.red).r - precise) < 0.000_001)
        #expect(session.history.entries.count == 1)
        gesture(session, from: at(10, 24))
        session.endPendingToolEdits()
        #expect(abs(pixel(session, 10, 24).x - precise) < 0.000_001)
        #expect(reservoir.color(foreground: Self.red).a == 0)
        gesture(session, from: at(50, 24))
        session.endPendingToolEdits()
        #expect(pixel(session, 50, 24) == .zero)
        #expect(session.history.entries.count == 2)
    }

    @Test(arguments: [ColorMode.grayscale, .lab, .bitmap])
    func toolsPublishInOtherDocumentModes(_ mode: ColorMode) {
        for depth in mode.supportedDepths {
            var document = Document(size: Self.size, pixelFormat: depth.pixelFormat, background: nil)
            document.convertColorMode(to: mode, depth: depth)
            let session = makeSession(.mixerBrush, document: document)
            session.foregroundColor = Self.red
            session.options.paint.mixerBrush.brush = BrushSettings(diameter: 8, hardness: 1)
            session.options.paint.mixerBrush.load = 1
            session.options.paint.mixerBrush.wet = 0
            gesture(session, from: at(24, 24))
            session.setActiveTool(.magneticLasso)
            let painted = pixel(session, 24, 24)
            #expect(painted.w > 0.9)
            if mode != .lab { #expect(painted.x == painted.y && painted.y == painted.z) }
            for corner in [at(10, 10), at(38, 10), at(38, 38), at(10, 38, clicks: 2)] {
                gesture(session, from: corner)
            }
            #expect(session.document.selection?.coverage(24, 24) == 1)
            if depth != .thirtyTwo {
                session.setActiveTool(.perspectiveCrop)
                gesture(session, from: at(8, 8), to: at(40, 40))
                #expect(session.activeTool.keyDown(.return, modifiers: [], session))
                #expect(session.document.size == IntSize(width: 32, height: 32))
                #expect(session.document.selection?.coverage(16, 16) == 1)
            }
            #expect(session.document.colorMode == mode && session.document.bitDepth == depth)
        }
    }

    @Test func mixerBrushPaintsTheMaskAndPreservesRasterChannels() throws {
        var layer = layer(.rgba16f, patch: (IntRect(size: Self.size), Self.blue))
        layer.mask = LayerMask(size: Self.size, fill: 255)
        let session = makeSession(.mixerBrush, document: Document(size: Self.size, pixelFormat: .rgba16f, layers: [layer]))
        session.paintTarget = .mask
        session.foregroundColor = .black
        session.options.paint.mixerBrush.brush = BrushSettings(diameter: 7, hardness: 1)
        session.options.paint.mixerBrush.load = 1
        session.options.paint.mixerBrush.wet = 0
        gesture(session, from: at(24, 24))
        session.endPendingToolEdits()
        let target = try #require(session.document.activeLayer)
        #expect(target.mask?.buffer[24, 24] == 0)
        #expect(target.mask?.buffer[40, 40] == 255)
        #expect(target.mask?.revision != layer.mask?.revision)
        #expect(target.raster?.surface.storageRevision == layer.raster?.surface.storageRevision)
    }

    @Test func mixerBrushCommandsDrainReleasedWorkAndHistoryCancelsPendingWork() throws {
        let session = makeSession(.mixerBrush, document: Document(size: Self.size, background: nil))
        let id = try #require(session.document.activeLayerID)
        gesture(session, from: at(12, 12), to: at(28, 12))
        #expect(session.activeTool.hasPendingState)
        session.undo()
        #expect(session.history.entries.count == 1)
        #expect(pixel(session, 12, 12) == .zero)
        gesture(session, from: at(12, 12), to: at(28, 12))
        session.newLayer()
        #expect(session.history.entries.count == 3)
        #expect(session.document.layer(id)?.raster?.pixel(atDocument: IntPoint(x: 12, y: 12)).w ?? 0 > 0)
        #expect(!session.tool(for: .mixerBrush).hasPendingState)
        let tool = session.activeTool
        tool.mouseDown(at(30, 30), session)
        session.deleteSelectedLayers()
        tool.mouseUp(at(40, 40), session)
        #expect(!tool.hasPendingState)
        #expect(session.document.layers.count == 1)
    }

    @Test(arguments: [(ColorMode.rgb, BitDepth.thirtyTwo), (.cmyk, .eight), (.cmyk, .sixteen)])
    func magneticLassoFollowsACompositeEdgeAndClosesInOneStep(_ mode: ColorMode, depth: BitDepth) async throws {
        var document = Document(size: Self.size, pixelFormat: .rgba32f, background: .white)
        document.layers.append(layer(.rgba32f, patch: (IntRect(x: 24, y: 0, width: 40, height: 56), .black)))
        document.setActiveLayer(document.layers.last?.id)
        if mode == .cmyk {
            document = try document.convertedInks(profile: .generic(), format: depth == .eight ? .cmyk8 : .cmyk16)
        }
        let session = makeSession(.magneticLasso, document: document)
        session.options.selection.magneticWidth = 8
        session.options.selection.magneticFrequency = 0
        session.options.selection.antiAlias = false
        let tool = session.activeTool
        #expect(tool.id == .magneticLasso)
        gesture(session, from: at(24, 11))
        let moved = at(29, 38)
        tool.mouseMoved(moved, session)
        var traceEnd: CGPoint?
        for _ in 0..<150 {
            traceEnd = tool.overlay(session).compactMap { item in
                if case .path(let path, .accent) = item { return path.currentPoint }
                return nil
            }.first
            if let traceEnd, abs(traceEnd.x - 24) < 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let snapped = try #require(traceEnd)
        #expect(abs(snapped.x - 24) < 2)
        #expect(abs(snapped.y - moved.location.y) < 3)
        gesture(session, from: moved)
        gesture(session, from: at(51, 38))
        gesture(session, from: at(51, 11))
        gesture(session, from: at(24, 11))
        #expect(session.document.selection?.coverage(27, 32) == 1)
        #expect(session.document.selection?.coverage(21, 32) == 0)
        #expect(session.history.entries.count == 2)
        #expect(session.document.activeLayer?.inkRaster?.revision == document.activeLayer?.inkRaster?.revision)
        session.undo()
        #expect(session.document.selection == nil)
    }

    @Test func magneticLassoHandlesDeleteOptionDrawingAndCommandCancellation() async throws {
        let session = makeSession(.magneticLasso, document: Document(size: Self.size))
        let tool = session.activeTool
        gesture(session, from: at(10, 8))
        gesture(session, from: at(42, 8))
        gesture(session, from: at(55, 48))
        #expect(tool.keyDown(.delete, modifiers: [], session))
        gesture(session, from: at(42, 32, modifiers: .option), to: at(14, 34, modifiers: .option))
        gesture(session, from: at(10, 8, clicks: 2))
        #expect(session.document.selection?.coverage(25, 22) == 1)
        #expect(session.document.selection?.coverage(51, 37) == 0)
        gesture(session, from: at(18, 12))
        tool.mouseMoved(at(35, 20), session)
        session.convertMode(to: .grayscale, depth: .sixteen)
        #expect(!tool.hasPendingState)
        try await waitForDocumentConversion(session)
        #expect(session.document.colorMode == .grayscale)
        #expect(session.document.selection?.coverage(25, 22) == 1)
    }

    @Test(arguments: [PixelFormat.rgba8, .rgba16f, .rgba32f])
    func perspectiveCropRectifiesLayersMasksAndAnnotations(_ format: PixelFormat) throws {
        let redPatch = IntRect(x: 20, y: 8, width: 24, height: 12)
        var child = layer(format, patch: (redPatch, Self.red))
        let fullPrecision = SIMD4<Float>(0.5003, -0.032003, 2.0005, 0.81257)
        if format == .rgba32f {
            child.withPixels { $0.surface.fill(premultiplied: fullPrecision, in: redPatch) }
        }
        let id = child.id
        child.mask = LayerMask(size: Self.size, fill: 255)
        child.mask?.buffer[32, 11] = 0
        let shape = ShapeContent(kind: .rectangle(cornerRadius: 0), rect: CGRect(x: 24, y: 32, width: 16, height: 8),
                                 fill: Self.blue, stroke: nil, strokeWidth: 0)
        let rendered = ShapeRenderer.render(shape, colorSpace: ColorProfile.sRGB.cgColorSpace, format: format)
        let vector = Layer(name: "Shape", content: .shape(shape, rendered: rendered))
        var doc = Document(size: Self.size, pixelFormat: format, layers: [.group("Plane", children: [child, vector])])
        doc.setActiveLayer(id)
        doc.selection = Selection(rect: redPatch, canvas: doc.size)
        doc.colorSamplers = [ColorSampler(at: CGPoint(x: 32.5, y: 11.5)), ColorSampler(at: CGPoint(x: 2.5, y: 2.5))]
        doc.slices = [Slice(rect: redPatch)]
        doc.guides = [Guide(orientation: .vertical, position: 32), Guide(orientation: .vertical, position: 24)]
        doc.workPath = VectorPath(name: "Work Path")
        let session = makeSession(.perspectiveCrop, document: doc)
        session.options.selection.perspectiveWidth = 32
        session.options.selection.perspectiveHeight = 30
        session.options.selection.perspectiveResolution = 150
        session.options.selection.interpolation = .nearestNeighbor
        for corner in [at(18, 8), at(46, 8), at(54, 48), at(10, 48)] { gesture(session, from: corner) }
        gesture(session, from: at(46, 8), to: at(43, 8))
        #expect(session.activeTool.keyDown(.return, modifiers: [], session))
        #expect(session.document.size == IntSize(width: 32, height: 30))
        #expect(session.document.resolution == 150)
        #expect(session.document.layer(vector.id)?.kind == .pixels)
        #expect(session.document.layer(vector.id)?.raster?.contentBounds() != nil)
        let sampler = try #require(session.document.colorSamplers.first)
        #expect(session.document.colorSamplers.count == 1 && sampler.id == doc.colorSamplers.first?.id)
        #expect(session.document.selection?.coverage(sampler.pixel.x, sampler.pixel.y) == 1)
        if format == .rgba32f {
            #expect(session.document.layer(id)?.raster?.pixel(atDocument: sampler.pixel) == fullPrecision)
        } else {
            #expect(session.document.layer(id)?.raster?.pixel(atDocument: sampler.pixel).x ?? 0 > 0.9)
        }
        let warpedMask = try #require(session.document.layer(id)?.mask)
        #expect(warpedMask.buffer.data.contains(0))
        #expect(session.document.slices.first?.rect.contains(sampler.pixel) == true)
        #expect(session.document.workPath == nil)
        #expect(session.statusMessage?.contains("Rasterized text and shape layers.") == true)
        #expect(session.history.entries.count == 2)
        session.undo()
        #expect(session.document.size == doc.size && session.document.layer(vector.id)?.kind == .shape)
        session.redo()
        #expect(session.document.size == IntSize(width: 32, height: 30))
    }

    @Test(arguments: [PixelFormat.rgba8, .rgba32f])
    func perspectiveCropOrdersAndCancelsAReleasedJob(_ format: PixelFormat) throws {
        let size = IntSize(width: 320, height: 240)
        let patch = IntRect(x: 12, y: 12, width: 24, height: 24)
        let layer = layer(format, patch: (patch, Self.red))
        let original = try #require(layer.raster?.pixel(atDocument: patch.origin))
        let session = makeSession(.perspectiveCrop, document: Document(size: size, pixelFormat: format, layers: [layer]))
        session.options.selection.interpolation = .nearestNeighbor
        gesture(session, from: at(8, 8), to: at(64, 48))
        #expect(session.activeTool.keyDown(.return, modifiers: [], session))
        #expect(session.activeTool.hasPendingState)
        session.newLayer()
        #expect(session.document.size == IntSize(width: 56, height: 40))
        #expect(session.history.entries.count == 3)
        #expect(session.document.layer(layer.id)?.raster?.pixel(atDocument: IntPoint(x: 10, y: 10)) == original)
        session.undo()
        session.undo()
        #expect(session.document.size == size)
        gesture(session, from: at(8, 8), to: at(64, 48))
        #expect(session.activeTool.keyDown(.return, modifiers: [], session))
        session.undo()
        #expect(!session.activeTool.hasPendingState && session.document.size == size)
        #expect(session.document.layer(layer.id)?.raster?.pixel(atDocument: patch.origin) == original)
        for id: ToolID in [.mixerBrush, .perspectiveCrop] {
            #expect(id.unavailableReason(mode: .cmyk, depth: .eight) != nil)
        }
    }

    @Test(arguments: [PixelFormat.rgba8, .rgba16u], [false, true])
    func effectMaskUsesSubmittedPerspectiveCropSize(_ format: PixelFormat, solid: Bool) throws {
        let size = IntSize(width: 320, height: 240)
        let cropped = IntSize(width: 56, height: 40)
        let session = makeSession(.perspectiveCrop, document: Document(size: size, pixelFormat: format, background: .white))
        gesture(session, from: at(8, 8), to: at(64, 48))
        try #require(session.activeTool.keyDown(.return, modifiers: [], session))
        try #require(session.activeTool.hasPendingState)
        if solid { session.addSolidColorLayer(.black) } else { session.addAdjustmentLayer(.invert) }
        let mask = try #require(session.document.activeLayer?.mask)
        #expect(session.document.size == cropped)
        #expect(mask.size == cropped)
        if format == .rgba16u {
            #expect(mask.wordBuffer?.data.allSatisfy { $0 == .max } == true)
        } else {
            #expect(mask.wordBuffer == nil)
            #expect(mask.buffer.data.allSatisfy { $0 == .max })
        }
        #expect(session.history.entries.count == 3)
        session.undo()
        #expect(session.document.layers.count == 1 && session.document.size == cropped)
        session.undo()
        #expect(session.document.size == size)
    }

    @Test func groupDisclosureKeepsPerspectiveCropFrameAndSubmittedJob() throws {
        let group = Layer.group("Folder")
        let size = IntSize(width: 320, height: 240)
        let session = makeSession(.perspectiveCrop, document: Document(size: size, layers: [layer(.rgba8), group]))
        gesture(session, from: at(8, 8), to: at(64, 48))
        session.setGroupDisclosure(group.id, expanded: false)
        try #require(session.document.size == size && session.activeTool.hasPendingState)
        try #require(session.activeTool.keyDown(.return, modifiers: [], session))
        try #require(session.activeTool.hasPendingState)
        session.setGroupDisclosure(group.id, expanded: true)
        session.endPendingToolEdits()
        #expect(session.document.size == IntSize(width: 56, height: 40))
        #expect(session.history.entries.count == 2)
        session.undo()
        #expect(session.document.size == size)
    }

    private func makeSession(_ id: ToolID, document: Document) -> EditorSession {
        let session = EditorSession(document: document, name: id.displayName, app: AppModel())
        session.viewport.zoom = 2
        session.setActiveTool(id)
        return session
    }

    private func layer(_ format: PixelFormat, patch: (IntRect, RGBA)? = nil) -> Layer {
        var layer = Layer.pixels("Pixels", format: format)
        if let (rect, color) = patch { layer.withPixels { $0.surface.fill(premultiplied: color.premultiplied, in: rect) } }
        return layer
    }

    private func at(_ x: CGFloat, _ y: CGFloat, modifiers: ToolModifiers = [], clicks: Int = 1) -> ToolEvent {
        ToolEvent(location: CGPoint(x: x + 0.5, y: y + 0.5), modifiers: modifiers, clickCount: clicks)
    }

    private func gesture(_ session: EditorSession, from start: ToolEvent, to end: ToolEvent? = nil) {
        let tool = session.activeTool
        tool.mouseDown(start, session)
        if let end { tool.mouseDragged(end, session) }
        tool.mouseUp(end ?? start, session)
    }

    private func pixel(_ session: EditorSession, _ x: Int, _ y: Int) -> SIMD4<Float> {
        session.document.activeLayer?.raster?.pixel(atDocument: IntPoint(x: x, y: y)) ?? .zero
    }
}
