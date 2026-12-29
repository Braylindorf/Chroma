import AppKit
import ChromaCore
import ChromaIO
@testable import ChromaTestSupport
import ChromaTools
import Foundation
import Synchronization
@testable import ChromaUI
import Testing

@MainActor @Suite(.serialized) struct MagneticPenWorkflowTests {
    enum Storage: CaseIterable {
        case rgb8, rgb16, rgb32, gray16, lab8, lab16, cmyk8, cmyk16

        var format: PixelFormat {
            switch self {
            case .rgb8, .lab8: .rgba8
            case .rgb32: .rgba32f
            default: .rgba16u
            }
        }
    }

    private let size = IntSize(width: 120, height: 100)

    private func session(_ document: Document, output: PenOutput = .path) -> EditorSession {
        let defaults = TestDefaults.make("magnetic-pen")
        let app = AppModel(swatchDefaults: defaults)
        app.preferences = GeneralPreferences(defaults: defaults)
        app.profileLibrary = ProfileLibrary(settings: ColorSettings(defaults: defaults), files: [])
        let session = EditorSession(document: document, name: "Magnetic Pen", app: app)
        session.setActiveTool(.freeformPen)
        session.options.path.magnetic = true
        session.options.vector.penOutput = output
        return session
    }

    private func click(_ x: CGFloat, _ y: CGFloat, _ session: EditorSession,
                       modifiers: ToolModifiers = [], count: Int = 1) {
        let event = ToolEvent(location: CGPoint(x: x, y: y), modifiers: modifiers, clickCount: count)
        session.activeTool.mouseDown(event, session)
        session.activeTool.mouseUp(event, session)
    }

    private func edge(at x: CGFloat) -> CGFloat { 35 + 0.003 * (x - 60) * (x - 60) }

    @Test(arguments: Storage.allCases)
    func fitsCurvedCompositeEdgeWithRotatedAndZoomedView(_ storage: Storage) async throws {
        var image = PixelBuffer(width: size.width, height: size.height, fill: .white)
        for x in 0..<size.width {
            for y in Int(edge(at: CGFloat(x) + 0.5).rounded())..<size.height {
                image.setPixel(x, y, SIMD4<Float>(0, 0, 0, 1))
            }
        }
        let lower = Layer.pixels("Curved edge", buffer: image, format: storage.format)
        var document = Document(size: size, pixelFormat: storage.format, layers: [lower, .pixels("Empty", format: storage.format)])
        if storage == .gray16 { document.colorMode = .grayscale }
        if storage == .lab8 || storage == .lab16 { document.colorMode = .lab }
        if storage == .cmyk8 || storage == .cmyk16 {
            document = try document.convertedInks(profile: .generic(), format: storage == .cmyk8 ? .cmyk8 : .cmyk16)
        }
        document.setActiveLayer(document.layers.last?.id)
        let session = session(document)
        session.options.path.curveFit = 0.8
        session.options.path.magneticWidth = 8
        session.options.path.magneticFrequency = 0
        let tool = session.activeTool
        let stage = CGSize(width: 420, height: 320)

        for viewport in [Viewport(zoom: 1, center: CGPoint(x: 60, y: 50)),
                         Viewport(zoom: 2.4, center: CGPoint(x: 60, y: 50), rotation: .pi / 3)] {
            var window: NSWindow?
            var canvas: CanvasNSView?
            let originalCoalescing = NSEvent.isMouseCoalescingEnabled
            if storage == .rgb8 && viewport.rotation != 0 {
                _ = NSApplication.shared
                let host = NSWindow(contentRect: CGRect(x: -6000, y: 0, width: stage.width, height: stage.height),
                                    styleMask: [.titled], backing: .buffered, defer: false)
                host.isReleasedWhenClosed = false
                let view = CanvasNSView(session: session)
                host.contentView = view
                view.layout()
                window = host
                canvas = view
            }
            defer {
                if let window {
                    NSEvent.isMouseCoalescingEnabled = originalCoalescing
                    window.close()
                }
            }
            session.viewport = viewport
            func event(_ x: CGFloat, _ y: CGFloat) -> ToolEvent {
                let viewSize = canvas?.bounds.size ?? stage
                let viewPoint = viewport.documentToView(CGPoint(x: x, y: y), viewSize: viewSize)
                return ToolEvent(location: viewport.viewToDocument(viewPoint, viewSize: viewSize), viewLocation: viewPoint)
            }
            func mouse(_ type: NSEvent.EventType, _ event: ToolEvent, on canvas: CanvasNSView) throws -> NSEvent {
                try #require(NSEvent.mouseEvent(with: type, location: canvas.convert(event.viewLocation, to: nil),
                                               modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                               windowNumber: canvas.window?.windowNumber ?? 0, context: nil,
                                               eventNumber: 1, clickCount: 1, pressure: 1))
            }
            let first = event(20, edge(at: 20))
            if let canvas { canvas.mouseDown(with: try mouse(.leftMouseDown, first, on: canvas)) }
            else {
                tool.mouseDown(first, session)
                tool.mouseUp(first, session)
            }
            let history = session.history.currentIndex
            for x in stride(from: CGFloat(30), through: 100, by: 10) {
                let offEdge = event(x, edge(at: x) + 5)
                // Both hover and pressed movement use the same edge search.
                if let canvas { canvas.mouseDragged(with: try mouse(.leftMouseDragged, offEdge, on: canvas)) }
                else if Int(x).isMultiple(of: 20) { tool.mouseDragged(offEdge, session) }
                else { tool.mouseMoved(offEdge, session) }
                try #require(await eventually {
                    tool.overlay(session).contains { item in
                        guard case .path(let path, .accent) = item else { return false }
                        let end = path.currentPoint
                        return abs(end.x - x) < 5 && abs(end.y - edge(at: end.x)) < 2.2
                    }
                }, "Preview did not snap near x=\(x)")
                if x == 100 { continue }
                if let canvas {
                    canvas.mouseUp(with: try mouse(.leftMouseUp, offEdge, on: canvas))
                    canvas.mouseDown(with: try mouse(.leftMouseDown, offEdge, on: canvas))
                } else {
                    tool.mouseDown(offEdge, session)
                    tool.mouseUp(offEdge, session)
                }
            }
            if let canvas {
                canvas.mouseUp(with: try mouse(.leftMouseUp, event(100, edge(at: 100) + 5), on: canvas))
            }
            #expect(session.history.currentIndex == history)
            #expect(tool.keyDown(.return, modifiers: [], session))
            let fitted = try #require(session.document.workPath?.subpaths.last)
            #expect(!fitted.isClosed && fitted.anchors.count > 1)
            #expect((fitted.anchors.last?.point.x ?? 0) > 95)
            for (a, b) in zip(fitted.anchors, fitted.anchors.dropFirst()) {
                for sample in 0...20 {
                    let t = CGFloat(sample) / 20, u = 1 - t
                    let weights = [u * u * u, 3 * u * u * t, 3 * u * t * t, t * t * t]
                    let controls = [a.point, a.outHandle, b.inHandle, b.point]
                    let x = zip(controls, weights).reduce(CGFloat.zero) { $0 + $1.0.x * $1.1 }
                    let y = zip(controls, weights).reduce(CGFloat.zero) { $0 + $1.0.y * $1.1 }
                    #expect(abs(y - edge(at: x)) <= 3, "Fitted path strayed more than 3 px vertically")
                }
            }
            #expect(session.history.currentIndex == history + 1)
            #expect(session.history.current.name == "Freeform Pen")
            session.undo()
            #expect(session.document.workPath == nil)
            session.redo()
            #expect(session.document.workPath?.subpaths.last == fitted)
            session.undo()
        }
    }

    @Test func anchorsDeleteEscapeAndOptionDragOnTheSelectedPath() throws {
        let existing = Subpath(anchors: [PathAnchor(CGPoint(x: 1, y: 1)), PathAnchor(CGPoint(x: 4, y: 4))])
        let saved = VectorPath(name: "Saved", subpaths: [existing])
        var document = Document(size: size)
        document.paths = [saved]
        document.activePathID = saved.id
        let session = session(document)
        let tool = session.activeTool

        click(10, 20, session)
        click(38, 20, session, modifiers: .option)
        click(53, 75, session)
        #expect(tool.hasPendingState && session.history.currentIndex == 0)
        #expect(tool.keyDown(.delete, modifiers: [], session))
        #expect(tool.overlay(session).contains { item in
            guard case .handles(let anchors) = item else { return false }
            return anchors == [CGPoint(x: 10, y: 20), CGPoint(x: 38, y: 20)]
        })
        let start = ToolEvent(location: CGPoint(x: 38, y: 20), modifiers: .option)
        let end = ToolEvent(location: CGPoint(x: 72, y: 38), modifiers: .option)
        tool.mouseDown(start, session)
        for p in [CGPoint(x: 51, y: 32), CGPoint(x: 60, y: 40), end.location] {
            tool.mouseDragged(ToolEvent(location: p, modifiers: .option), session)
        }
        tool.mouseUp(end, session)
        #expect(tool.keyDown(.return, modifiers: [], session))
        let path = try #require(session.document.activePath)
        #expect(path.id == saved.id && path.subpaths.first == existing)
        #expect(path.subpaths.last?.anchors.last?.point == end.location)
        #expect(path.subpaths.count == 2 && path.subpaths.last?.isClosed == false)
        #expect(session.document.workPath == nil)
        #expect(session.history.currentIndex == 1)

        click(12, 13, session)
        #expect(tool.keyDown(.delete, modifiers: [], session))
        #expect(!tool.hasPendingState)
        click(12, 13, session)
        click(48, 13, session)
        #expect(tool.keyDown(.escape, modifiers: [], session))
        #expect(!tool.hasPendingState && session.document.activePath == path)
        click(12, 13, session)
        #expect(tool.keyDown(.return, modifiers: [], session))
        #expect(!tool.hasPendingState && session.history.currentIndex == 1)

        click(12, 13, session)
        session.undo()
        #expect(!tool.hasPendingState && session.document.activePath == path)
        session.undo()
        #expect(session.document.activePath == saved)
        click(12, 13, session)
        session.redo()
        #expect(!tool.hasPendingState && session.document.activePath == path)
    }

    @Test func frequencyFastensTheTraceAndDeleteStepsBack() async throws {
        let session = session(Document(size: size))
        session.viewport = Viewport(zoom: 1, center: .zero)
        session.options.path.magneticFrequency = 100
        let tool = session.activeTool
        let start = CGPoint(x: 18, y: 20), end = CGPoint(x: 42, y: 20)
        func handles() -> [CGPoint] {
            for case .handles(let points) in tool.overlay(session) { return points }
            return []
        }
        click(start.x, start.y, session)
        tool.mouseMoved(ToolEvent(location: end), session)
        try #require(await eventually { handles() == [start, end] })
        #expect(tool.keyDown(.delete, modifiers: [], session))
        #expect(handles() == [start])
        #expect(tool.keyDown(.escape, modifiers: [], session))
        #expect(session.history.currentIndex == 0)
    }

    @Test(arguments: [false, true])
    func closingFitsOneNewShapeEvenOnLockedMask(_ doubleClick: Bool) throws {
        var layer = Layer.pixels("Masked")
        layer.locks = .all
        layer.mask = LayerMask(size: size, fill: 0)
        var document = Document(size: size, layers: [layer])
        document.setActiveLayer(layer.id)
        let session = session(document, output: .shape)
        session.paintTarget = .mask
        let tool = session.activeTool
        click(15, 18, session)
        click(75, 18, session)
        click(64, 68, session)
        if doubleClick { click(18, 68, session, count: 2) }
        else { click(15, 18, session) }
        let shapeLayer = try #require(session.document.activeLayer)
        guard case .shape(let shape, _) = shapeLayer.content, case .cubicPath(let outline) = shape.kind else {
            Issue.record("Expected editable cubic shape")
            return
        }
        #expect(outline.subpaths.count == 1 && outline.subpaths[0].isClosed)
        #expect(shapeLayer.raster?.contentBounds() != nil)
        #expect(session.document.layer(layer.id)?.mask?.buffer[40, 40] == 0)
        #expect(!tool.hasPendingState && session.history.currentIndex == 1)
        session.newLayer()
        #expect(session.history.currentIndex == 2 && session.document.layer(shapeLayer.id) != nil)
        session.undo()
        session.undo()
        #expect(session.document.layer(shapeLayer.id) == nil)
        session.redo()
        guard case .shape(let redone, _)? = session.document.layer(shapeLayer.id)?.content else {
            Issue.record("Redo did not restore the shape")
            return
        }
        #expect(redone == shape)
    }

    @Test func shapeRefusalsUseThePenRules() throws {
        let native = Document(size: size, inkFormat: .cmyk16, profile: try .generic())
        let nativeSession = session(native)
        nativeSession.setPenOutput(.shape)
        #expect(nativeSession.options.vector.penOutput == .path)
        nativeSession.options.vector.penOutput = .shape
        click(15, 18, nativeSession)
        #expect(nativeSession.statusMessage == nativeSession.penShapeReason)
        #expect(!nativeSession.activeTool.hasPendingState && nativeSession.history.currentIndex == 0)

        let noPaint = session(Document(size: size), output: .shape)
        noPaint.options.vector.fillEnabled = false
        noPaint.options.vector.strokeEnabled = false
        click(15, 18, noPaint)
        #expect(noPaint.statusMessage?.contains("fill") == true)
        #expect(!noPaint.activeTool.hasPendingState && noPaint.history.currentIndex == 0)

        let layer = Layer.pixels("Child")
        var group = Layer.group("Hidden", children: [layer])
        group.isVisible = false
        var document = Document(size: size, layers: [group])
        document.setActiveLayer(layer.id)
        let hidden = session(document, output: .shape)
        click(15, 18, hidden)
        #expect(hidden.statusMessage == "The layer is hidden.")
        #expect(!hidden.activeTool.hasPendingState && hidden.history.currentIndex == 0)
    }

    @Test func pendingTraceCancelsAtEditingBoundaries() async throws {
        let session = session(Document(size: size))
        let tool = session.activeTool
        let moved = ToolEvent(location: CGPoint(x: 46, y: 31))
        var saveResult: Bool?
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".chroma")
        defer { try? FileManager.default.removeItem(at: url) }
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .zero, styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        var mayClose = false
        for interrupt in [
            { session.undo() },
            { session.redo() },
            { session.newLayer() },
            { _ = session.deleteSelectedLayers() },
            { session.setActiveTool(.brush) },
            { session.setPenOutput(.shape) },
            { session.convertMode(to: .grayscale, depth: .sixteen) },
            { DocumentActions.write(session, to: url, format: .chroma, completion: { saveResult = $0 }) },
            { DocumentActions.confirmClose(session, in: window) { mayClose = $0 } }
        ] {
            session.setActiveTool(.freeformPen)
            session.setPenOutput(.path)
            click(12, 13, session)
            tool.mouseDown(ToolEvent(location: CGPoint(x: 29, y: 20)), session)
            tool.mouseDragged(moved, session)
            #expect(tool.hasPendingState)
            interrupt()
            tool.mouseUp(moved, session)
            #expect(!tool.hasPendingState)
            try await waitForDocumentConversion(session)
            await DocumentActions.waitForWrites()
            #expect(session.document.workPath == nil && session.committedDocument.workPath == nil)
        }
        #expect(saveResult == true)
        #expect(try DocumentIO.read(from: url).workPath == nil)
        #expect(await eventually { mayClose })
        #expect(tool.overlay(session).isEmpty)
    }

    @Test func largeCanvasTracingReadsOnlyBoundedOffMainThreadWindows() async throws {
        let context = TraceWindowContext()
        let tool = ToolFactory.make(.freeformPen)
        tool.mouseDown(ToolEvent(location: CGPoint(x: 3000, y: 3000)), context)
        for x in 3001...3400 {
            let e = ToolEvent(location: CGPoint(x: x, y: 3000))
            if x.isMultiple(of: 2) { tool.mouseMoved(e, context) }
            else { tool.mouseDragged(e, context) }
            _ = tool.overlay(context)
        }
        try #require(await eventually { context.reads.withLock { !$0.isEmpty } })
        #expect(context.reads.withLock { $0.allSatisfy { $0 } })
        #expect(context.pixelInvalidations == 0)
        #expect(context.document.workPath == nil && tool.hasPendingState)
        #expect(tool.keyDown(.escape, modifiers: [], context))
        #expect(tool.overlay(context).isEmpty)
    }
}

/// Checks the real tool's source requests without measuring contention on the shared machine.
@MainActor private final class TraceWindowContext: ToolContext {
    nonisolated let reads = Mutex<[Bool]>([])
    var document = Document(size: IntSize(width: 6000, height: 6000), pixelFormat: .rgba16u, background: nil)
    var committedDocument: Document { document }
    var foregroundColor = RGBA.black
    var backgroundColor = RGBA.white
    var options = ToolOptions()
    var viewport = Viewport()
    let viewSize = CGSize(width: 600, height: 600)
    let paintTarget = PaintTarget.pixels
    var pixelInvalidations = 0

    init() {
        options.path.magnetic = true
        options.path.magneticWidth = 256
    }

    func exactCompositeSource() -> (@Sendable (IntRect) throws -> RasterContent)? {
        { [self] region in
            reads.withLock { $0.append(!Thread.isMainThread && region.width <= 1024 && region.height <= 1024) }
            throw NoSamples()
        }
    }

    private struct NoSamples: Error {}
    func compositeImage() -> PixelBuffer {
        Issue.record("Tracing requested a canvas-sized image")
        return PixelBuffer(size: .zero)
    }

    func commit(_ name: String) { Issue.record("Unexpected commit: \(name)") }
    func invalidate(_ documentRect: IntRect?) { pixelInvalidations += 1 }
    func invalidateOverlay() {}
    func revert() {}
    func beginTextEditing(layerID: LayerID) {}
    func showMessage(_ text: String) {}
    func selectTool(_ id: ToolID) {}
}
