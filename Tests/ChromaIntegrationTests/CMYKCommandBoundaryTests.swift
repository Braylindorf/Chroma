import AppKit
import ChromaCore
import ChromaIO
import ChromaTools
@testable import ChromaUI
import Foundation
import Testing

@MainActor @Suite(.serialized) struct CMYKCommandBoundaryTests {
    private let picked = CMYKSample(ink: [2570, 5140, 10280, 20560], alpha: 65535)
    private let black = CMYKSample.black(.cmyk16)
    private let p = IntPoint(x: 60, y: 90)
    private let q = IntPoint(x: 220, y: 90)

    private func make(_ width: Int = 360, _ height: Int = 180) throws -> EditorSession {
        EditorSession(document: Document(size: .init(width: width, height: height), inkFormat: .cmyk16,
                                         profile: try .generic()), name: "Command ordering", app: AppModel())
    }
    private func event(_ p: IntPoint) -> ToolEvent {
        ToolEvent(location: CGPoint(x: Double(p.x) + 0.5, y: Double(p.y) + 0.5))
    }
    private func stroke(_ s: EditorSession, _ point: IntPoint, tool: (any Tool)? = nil) {
        let tool = tool ?? s.activeTool
        tool.mouseDown(event(point), s)
        tool.mouseUp(event(point), s)
    }
    private func sample(_ s: EditorSession, _ point: IntPoint) -> CMYKSample? {
        s.document.activeLayer?.inkRaster?.sample(at: point)
    }
    private func until(_ condition: () -> Bool) async throws {
        let clock = ContinuousClock(), end = clock.now + .seconds(8)
        while !condition() && clock.now < end { try await Task.sleep(for: .milliseconds(5)) }
        try #require(condition())
    }
    private func setupPick(_ s: EditorSession) throws {
        let layer = try #require(s.document.activeLayerID), ink = picked
        s.perform("Sample patch") { d in
            d.updateLayer(layer) { $0.withInks { $0.fill(.init(x: 0, y: 0, width: 130, height: 180), with: ink) } }
        }
        s.options.paint.eyedropperSampleSize = 101
        s.options.paint.eyedropperSampleAllLayers = true
    }

    @Test(arguments: [false, true])
    func fillUsesTheLatestSample(background: Bool) async throws {
        let s = try make()
        try setupPick(s)
        var e = event(p)
        if background { e.modifiers = [.option] }
        let sampler = s.tool(for: .eyedropper)
        sampler.mouseDown(e, s)
        sampler.mouseUp(e, s)
        FillDialog.applyInkFill(background ? .background : .foreground, to: s, opacity: 1, preserve: false)
        try await until { s.history.current.name == "Fill" }
        #expect(sample(s, q) == picked)
    }

    @Test(arguments: [false, true])
    func depthConversionKeepsNewerSwatch(background: Bool) async throws {
        let s = try make()
        try setupPick(s)
        s.setActiveTool(.eyedropper)
        s.convertMode(to: .cmyk, depth: .eight)
        try #require(s.isConvertingMode)
        var e = event(p)
        if background { e.modifiers = [.option] }
        s.activeTool.mouseDown(e, s)
        s.activeTool.mouseUp(e, s)
        try await until { !s.isConvertingMode && !s.activeTool.hasPendingState }
        #expect(s.document.bitDepth == .sixteen)
        #expect((background ? s.document.backgroundInk : s.document.foregroundInk) == picked)
    }

    @Test func queuedSaveAndLayerEditsKeepTheirOrder() async throws {
        let s = try make(600, 300)
        s.setActiveTool(.brush)
        s.options.paint.brush.diameter = 200
        s.options.paint.brush.hardness = 1
        let base = try #require(s.document.activeLayerID)
        stroke(s, p)
        stroke(s, q)
        s.undo()
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "Ordered.chroma")
        var saved: Bool?
        DocumentActions.write(s, to: url, format: .chroma) { saved = $0 }
        s.newLayer()
        s.modifyWithoutHistory { $0.setActiveLayer(base) }

        try await until { saved != nil }
        let written = try DocumentIO.read(from: url)
        #expect(saved == true && written.layers.count == 1)
        #expect(written.activeLayer?.inkRaster?.sample(at: p) == black)
        #expect(written.activeLayer?.inkRaster?.sample(at: q) == .clear)
        #expect(s.document.layers.count == 2 && s.document.activeLayerID == base)
        #expect(s.isDirty)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CHROMA_INK_PROBE"] == "1"))
    func maskStrokeLeavesMainActorFreeAtUndo() async throws {
        func measure(native: Bool) throws -> Double {
            let size = IntSize(width: 2048, height: 2048)
            let s = native ? try make(2048, 2048) : EditorSession(document: Document(size: size, pixelFormat: .rgba16f),
                                                                   name: "RGB mask", app: AppModel())
            let id = try #require(s.document.activeLayerID)
            s.addMask(id, .revealAll)
            s.paintTarget = .mask
            s.setActiveTool(.brush)
            s.options.paint.brush.diameter = 1000
            s.options.paint.brush.hardness = 1
            let center = IntPoint(x: 1024, y: 1024)
            stroke(s, center)
            let start = DispatchTime.now().uptimeNanoseconds
            s.undo()
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
            #expect(s.document.layer(id)?.mask?.value(atDocument: center) == 255)
            s.redo()
            #expect(s.document.layer(id)?.mask?.value(atDocument: center) == 0)
            return elapsed
        }
        var inks: [Double] = [], rgb: [Double] = []
        for trial in 0..<5 {
            for native in trial.isMultiple(of: 2) ? [false, true] : [true, false] {
                let duration = try measure(native: native)
                if native { inks.append(duration) } else { rgb.append(duration) }
            }
        }
        print("1000px layer mask Undo, median RGB16 \(rgb.sorted()[2]) ms, CMYK16 \(inks.sorted()[2]) ms")
        #expect(inks.sorted()[2] < 16)
        #expect(rgb.sorted()[2] < 16)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CHROMA_INK_PROBE"] == "1"),
          arguments: [false, true])
    func wideStrokesLeaveMainActorFreeAtCommands(undo: Bool) async throws {
        let s = try make(6000, 4000)
        s.setActiveTool(.brush)
        s.options.paint.brush.diameter = 1000
        s.options.paint.brush.hardness = 1
        let points = [IntPoint(x: 900, y: 1100), IntPoint(x: 2500, y: 1600), IntPoint(x: 4100, y: 2000)]
        for p in points { stroke(s, p) }
        let start = DispatchTime.now().uptimeNanoseconds
        if undo { s.undo() } else { s.endPendingToolEdits() }
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
        print("CMYK16 three 1000px strokes, main-thread command (undo=\(undo)) \(elapsed) ms")
        #expect(elapsed < 16)
        #expect(!s.activeTool.hasPendingState)
        let expected: [CMYKSample?] = [black, black, undo ? .clear : black]
        try await until { points.map { sample(s, $0) } == expected && !s.activeTool.hasPendingState }
        if undo {
            s.redo()
            #expect(points.map { sample(s, $0) } == [black, black, black])
        }
    }
}

#if DEBUG
extension CMYKCommandBoundaryTests {
    @Test(arguments: [ToolID.brush, .pencil, .paintBucket])
    func canvasToolsUseTemporaryOptionPick(_ tool: ToolID) async throws {
        let s = try make()
        s.setActiveTool(tool)
        try setupPick(s)
        s.options.paint.brush.diameter = 90
        s.options.paint.brush.hardness = 1
        let canvas = CanvasNSView(session: s)
        let window = NSWindow(contentRect: NSRect(x: -6000, y: 0, width: 360, height: 180),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = canvas
        canvas.frame = NSRect(origin: .zero, size: CGSize(width: 360, height: 180))
        s.setViewport(Viewport(zoom: 1, center: CGPoint(x: 180, y: 90)), animated: false)
        defer { window.close() }
        let clock = ProcessInfo.processInfo.systemUptime
        func flags(_ flags: NSEvent.ModifierFlags) throws {
            let e = try #require(NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: flags,
                                                timestamp: clock, windowNumber: window.windowNumber, context: nil,
                                                characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 58))
            _ = canvas.handleKey(e)
        }
        func mouse(_ type: NSEvent.EventType, _ point: IntPoint, flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            let documentPoint = event(point).location
            let viewPoint = s.viewport.documentToView(documentPoint, viewSize: canvas.bounds.size)
            return try #require(NSEvent.mouseEvent(with: type, location: canvas.convert(viewPoint, to: nil),
                                                   modifierFlags: flags, timestamp: clock, windowNumber: window.windowNumber,
                                                   context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        do {
            let previous = CanvasNSView.selfTestIgnoresKeyWindow
            CanvasNSView.selfTestIgnoresKeyWindow = true
            defer { CanvasNSView.selfTestIgnoresKeyWindow = previous }
            try flags(.option)
            canvas.mouseDown(with: try mouse(.leftMouseDown, p, flags: .option))
            canvas.mouseUp(with: try mouse(.leftMouseUp, p, flags: .option))
            try flags([])
            canvas.mouseDown(with: try mouse(.leftMouseDown, q))
            canvas.mouseUp(with: try mouse(.leftMouseUp, q))
        }
        s.endPendingToolEdits()
        try await until { !s.activeTool.hasPendingState && s.document.foregroundInk == picked }
        #expect(s.document.foregroundInk == picked)
        #expect(sample(s, q) == picked)
    }
}
#endif
