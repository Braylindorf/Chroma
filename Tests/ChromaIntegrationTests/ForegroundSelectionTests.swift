import AppKit
import ChromaCore
import ChromaRender
@testable import ChromaTools
@testable import ChromaUI
import Testing

@MainActor @Suite(.serialized)
struct ForegroundSelectionTests {
    @Test(arguments: [PixelFormat.rgba16f, .rgba16u])
    func subjectAndObjectSelectForegroundAndUndo(_ format: PixelFormat) async throws {
        let (document, subjectID) = try subjectFixture(format: format)
        let session = EditorSession(document: document, name: "Subject", app: AppModel())
        let previousTool = session.activeToolID
        session.beginPreview()
        session.updatePreview { $0.updateLayer(subjectID) { $0.isVisible = false } }
        session.selectSubject()
        #expect(!session.isPreviewing)
        #expect(session.document.layer(subjectID)?.isVisible == true)
        #expect(session.activeToolID == previousTool)
        #expect(session.foregroundAnalysisInProgress)
        try await waitForSelectionTool(session.tool(for: .objectSelection))
        #expect(!session.foregroundAnalysisInProgress)
        let selected = try #require(session.document.selection, Comment(rawValue: session.statusMessage ?? ""))
        #expect(session.history.current.name == "Select Subject")
        #expect(selected.mask[140, 132] > 127)
        #expect(selected.mask[4, 4] == 0)
        session.undo()
        #expect(session.document.selection == nil)
        session.redo()
        #expect(session.document.selection?.mask == selected.mask)
        session.deselect()

        session.setActiveTool(.objectSelection)
        let tool = session.activeTool
        session.options.selection.objectSelectionShape = .lasso
        region(tool, in: session, points: [(35, 32), (241, 32), (241, 154), (153, 218), (35, 218)])
        try await waitForSelectionTool(tool)
        let lasso = try #require(session.document.selection, Comment(rawValue: session.statusMessage ?? ""))
        #expect(session.history.current.name == "Object Selection")
        #expect(lasso.mask[140, 132] > 127)
        #expect(lasso.mask[220, 204] == 0)
        #expect(lasso.mask[4, 4] == 0)
        let original = try #require(document.layer(subjectID)?.raster)
        let edited = try #require(session.document.layer(subjectID)?.raster)
        #expect(edited.surface.storageRevision == original.surface.storageRevision)
        for (coord, tile) in original.surface.tiles {
            #expect(edited.surface.tiles[coord]?.storage === tile.storage)
        }
    }

    @Test func analysisOnEmptyImageKeepsSelectionAndHistory() async throws {
        let session = EditorSession(document: Document(size: IntSize(width: 144, height: 120)), name: "Blank", app: AppModel())
        let prior = Selection(rect: IntRect(x: 1, y: 1, width: 3, height: 4), canvas: session.document.size)
        session.setSelection(prior, name: "Prior selection")
        let entry = session.history.current.id
        session.selectSubject()
        try await waitForSelectionTool(session.tool(for: .objectSelection))
        #expect(session.document.selection?.mask == prior.mask)
        #expect(session.history.current.id == entry)
        #expect(session.statusMessage == "No foreground object was found.")
    }

    @Test(arguments: [PixelFormat.rgba16f, .rgba16u])
    func commandsAndNewGestureCancelAnalysisWithoutPublishingStaleResult(_ format: PixelFormat) async throws {
        let (document, subjectID) = try subjectFixture(format: format)
        let session = EditorSession(document: document, name: "Cancel analysis", app: AppModel())
        session.setActiveTool(.objectSelection)
        let tool = session.activeTool
        let bounds: [(Double, Double)] = [(12, 12), (255, 225)]

        region(tool, in: session, points: bounds)
        #expect(tool.hasPendingState && session.foregroundAnalysisInProgress)
        session.undo()
        #expect(!tool.hasPendingState && !session.foregroundAnalysisInProgress)
        #expect(session.history.entries.count == 1)

        region(tool, in: session, points: bounds)
        tool.mouseDown(event(8, 10), session)
        #expect(tool.hasPendingState && !session.foregroundAnalysisInProgress)
        tool.cancelPending(session)

        if format != .rgba16u {
            region(tool, in: session, points: bounds)
            session.convertMode(to: .grayscale, depth: .thirtyTwo)
            #expect(!tool.hasPendingState)
            #expect(session.document.bitDepth == .thirtyTwo)
        }

        region(tool, in: session, points: bounds)
        session.deleteLayers([subjectID])
        #expect(!tool.hasPendingState)
        #expect(session.document.layer(subjectID) == nil)

        session.selectSubject()
        #expect(session.foregroundAnalysisInProgress)
        session.setActiveTool(.move)
        #expect(!session.foregroundAnalysisInProgress)

        session.selectSubject()
        #expect(session.foregroundAnalysisInProgress)
        session.document.selection = Selection(rect: IntRect(x: 18, y: 17, width: 20, height: 2),
                                               canvas: session.document.size)
        let current = session.document.selection?.mask
        let entry = session.history.current.id
        try await waitForSelectionTool(tool)
        #expect(session.document.selection?.mask == current)
        #expect(session.history.current.id == entry)
    }

    @Test(arguments: CMYKFormat.allCases)
    func cmykAnalysisKeepsRegionalMaskAligned(_ format: CMYKFormat) async throws {
        let (rgb, _) = try subjectFixture()
        let inks = try rgb.convertedInks(profile: .generic(), format: format)
        let session = EditorSession(document: inks, name: "Ink subject", app: AppModel())
        session.setActiveTool(.objectSelection)
        let tool = session.activeTool
        #expect(tool.id == .objectSelection)
        session.options.selection.objectSelectionSampleAllLayers = true
        let start = event(17, 21), end = event(253, 218)
        tool.mouseDown(start, session)
        tool.mouseUp(end, session)
        try await waitForSelectionTool(tool)
        let mask = try #require(session.document.selection?.mask, Comment(rawValue: session.statusMessage ?? ""))
        #expect(mask[140, 132] > 127)
        #expect(mask[10, 10] == 0)
        #expect(mask[35, 208] == 0)
        #expect(mask[257, 150] == 0)
        #expect(session.document.activeLayer?.inkRaster?.revision == inks.activeLayer?.inkRaster?.revision)
    }

    @Test(arguments: [ColorMode.rgb, .cmyk])
    func scaledSnapshotAndLassoRespectTopLeftOffsets(_ mode: ColorMode) throws {
        let size = IntSize(width: 640, height: 360)
        let content = IntRect(x: 84, y: 35, width: 96, height: 41)
        let snapshotRegion = IntRect(x: 5, y: 7, width: 601, height: 315)
        var document = Document(size: size, pixelFormat: .rgba32f, background: nil)
        let id = try #require(document.activeLayerID)
        document.updateLayer(id) { $0.withRaster { $0.surface.fill(premultiplied: RGBA.black.premultiplied, in: content) } }
        if mode == .cmyk { document = try document.convertedInks(profile: .generic(), format: .cmyk16) }
        let snapshot = try Compositor().foregroundAnalysisImage(document, in: snapshotRegion, maxDimension: 160)
        #expect(max(snapshot.image.width, snapshot.image.height) <= 160)
        let pixels = try #require(PixelBuffer(cgImage: snapshot.image, colorSpace: ColorProfile.sRGB.cgColorSpace))
        var alpha = GrayBuffer(size: pixels.size)
        for y in 0..<alpha.height {
            for x in 0..<alpha.width { alpha[x, y] = pixels.pixel(x, y).w > 0.75 ? 255 : 0 }
        }
        let region = ForegroundSelectionRegion.lasso([CGPoint(x: 40, y: 15), CGPoint(x: 150, y: 15),
                                                      CGPoint(x: 150, y: 95), CGPoint(x: 40, y: 95)])
        let clip = try #require(region.bounds(in: document.bounds))
        let selected = try region.selection(from: alpha, represented: snapshot.region, clipped: clip, canvas: size)
        #expect(selected.mask[100, 50] == 255)
        #expect(selected.mask[160, 50] == 0)
        #expect(selected.mask[100, 260] == 0)
        #expect(selected.mask[50, 50] == 0)
    }

    private func subjectFixture(format: PixelFormat = .rgba16f) throws -> (document: Document, subjectID: LayerID) {
        let colorSpace = ColorProfile.sRGB.cgColorSpace
        var pixels = PixelBuffer(width: 226, height: 208)
        let drew = pixels.withCGContext(colorSpace: colorSpace, flipped: false) { cg in
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: false)
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSAttributedString(string: "🐕", attributes: [.font: NSFont.systemFont(ofSize: 178)])
                .draw(at: CGPoint(x: 19, y: 7))
            return true
        }
        try #require(drew == true)
        var document = Document(size: IntSize(width: 274, height: 242))
        let subject = Layer.pixels("Dog", buffer: pixels, at: IntPoint(x: 22, y: 16), format: format)
        document.layers.append(subject)
        document.setActiveLayer(subject.id)
        return (document, subject.id)
    }

    private func region(_ tool: any Tool, in session: EditorSession, points: [(Double, Double)]) {
        guard let first = points.first, let last = points.last else { return }
        tool.mouseDown(event(first.0, first.1), session)
        for point in points.dropFirst().dropLast() { tool.mouseDragged(event(point.0, point.1), session) }
        tool.mouseUp(event(last.0, last.1), session)
    }

    private func event(_ x: Double, _ y: Double) -> ToolEvent {
        ToolEvent(location: CGPoint(x: x, y: y))
    }
}
