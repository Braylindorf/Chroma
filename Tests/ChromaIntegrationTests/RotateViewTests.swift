import AppKit
import ChromaCore
import ChromaTools
@testable import ChromaUI
import Testing

@MainActor @Suite(.serialized) struct RotateViewTests {
    private func session(_ app: AppModel = AppModel(), mode: ColorMode = .rgb, depth: BitDepth = .eight) -> EditorSession {
        app.profileLibrary = ProfileLibrary(settings: ColorSettings(defaults: TestDefaults.make("rotate-view")), files: [])
        let spec = NewDocumentSpec(size: IntSize(width: 128, height: 96), background: .transparent, colorMode: mode, bitDepth: depth)
        let s = app.createDocument(spec)
        s.viewSize = CGSize(width: 320, height: 240)
        s.viewport = Viewport(zoom: 2.5, center: CGPoint(x: 53, y: 47), rotation: 20 * .pi / 180)
        return s
    }

    private func activate(_ s: EditorSession) throws -> any Tool {
        s.setActiveTool(try #require(ToolID(rawValue: "rotateView")))
        return s.activeTool
    }

    private func sample(_ degrees: Double, in s: EditorSession, radius: Double = 64,
                        modifiers: ToolModifiers = []) -> ToolEvent {
        let angle = degrees * .pi / 180
        let p = CGPoint(x: s.viewSize.width / 2 + radius * cos(angle), y: s.viewSize.height / 2 + radius * sin(angle))
        return ToolEvent(location: s.viewport.viewToDocument(p, viewSize: s.viewSize), viewLocation: p, modifiers: modifiers)
    }

    @Test func sweepAndWrapKeepThePannedAndZoomedCenter() throws {
        let s = session(), tool = try activate(s)
        let original = s.viewport
        let entries = s.history.entries.count
        let revision = s.documentRevision
        tool.mouseDown(sample(-45, in: s), s)
        for (pointer, rotation) in [(45.0, 110.0), (135, 200), (-135, 290), (-45, 380), (-55, 370)] {
            tool.mouseDragged(sample(pointer, in: s), s)
            #expect(abs(s.viewport.rotation * 180 / .pi - rotation) < 1e-9)
            #expect(s.viewport.zoom == original.zoom)
            #expect(s.viewport.center == original.center)
        }
        let last = sample(-55, in: s)
        #expect(tool.overlay(s).contains {
            if case .label(let text, let anchor) = $0 {
                let point = s.viewport.documentToView(anchor, viewSize: s.viewSize)
                return text == "10.0°" && hypot(point.x - last.viewLocation.x, point.y - last.viewLocation.y) < 1e-9
            }
            return false
        })
        tool.mouseUp(last, s)
        #expect(tool.overlay(s).isEmpty && !tool.hasPendingState)
        #expect(s.history.entries.count == entries)
        #expect(s.documentRevision == revision)
        #expect(!s.isDirty)
    }

    @Test func centerDeadZoneShiftAndEscape() throws {
        let s = session(), tool = try activate(s)
        let initial = s.viewport
        tool.mouseDown(sample(0, in: s, radius: 1), s)
        tool.mouseDragged(sample(90, in: s, radius: 2), s)
        tool.mouseDragged(sample(180, in: s), s)
        #expect(s.viewport == initial)
        tool.mouseDragged(sample(-160, in: s, modifiers: .shift), s)
        #expect(abs(s.viewport.rotation - .pi / 4) < 1e-9)
        tool.modifiersChanged([], s)
        #expect(abs(s.viewport.rotation * 180 / .pi - 40) < 1e-9)
        tool.mouseDragged(sample(0, in: s, radius: 2), s)
        tool.mouseDragged(sample(40, in: s), s)
        #expect(abs(s.viewport.rotation * 180 / .pi - 40) < 1e-9)
        tool.cancelPending(s)
        tool.mouseUp(sample(63, in: s), s)
        #expect(s.viewport == initial)
        #expect(tool.overlay(s).isEmpty && !tool.hasPendingState)

        tool.mouseDown(sample(0, in: s, modifiers: .shift), s)
        tool.mouseUp(sample(0, in: s, modifiers: .shift), s)
        #expect(s.viewport == initial)
    }

    @Test(arguments: ColorMode.allCases)
    func rotatingAHiddenLockedLayerWorksAtEveryDepth(mode: ColorMode) throws {
        for depth in mode.supportedDepths {
            let s = session(mode: mode, depth: depth)
            try #require(s.document.colorMode == mode && s.document.bitDepth == depth)
            let layer = try #require(s.document.activeLayerID)
            s.perform("Prepare Layer") { doc in
                doc.updateLayer(layer) {
                    $0.isVisible = false
                    $0.locks = .all
                }
            }
            s.markSavedAtCurrentState()
            let tool = try activate(s)
            let revision = s.documentRevision, historyIndex = s.history.currentIndex
            tool.mouseDown(sample(0, in: s), s)
            tool.mouseDragged(sample(-90, in: s), s)
            tool.mouseUp(sample(-90, in: s), s)
            #expect(abs(s.viewport.rotationDegrees + 70) < 1e-9)
            #expect(s.documentRevision == revision)
            #expect(s.history.currentIndex == historyIndex)
            #expect(!s.isDirty)
        }
    }

    @Test func switchingToolOrDocumentEndsTheDrag() throws {
        let app = AppModel()
        let first = session(app), second = session(app)
        app.activeSession = first
        let tool = try activate(first)
        func start() {
            tool.mouseDown(sample(0, in: first), first)
            tool.mouseDragged(sample(45, in: first), first)
            #expect(tool.hasPendingState)
        }
        start()
        first.setActiveTool(.hand)
        #expect(!tool.hasPendingState)
        _ = try activate(first)
        start()
        let turned = first.viewport
        app.activeSession = second
        #expect(!tool.hasPendingState)
        tool.mouseUp(sample(90, in: first), first)
        #expect(first.viewport == turned)
    }

    #if DEBUG
    @Test func canvasEscapeSpaceAndEditingInARotatedView() async throws {
        _ = NSApplication.shared
        let s = session()
        let w = NSWindow(contentRect: CGRect(x: -6500, y: 0, width: 320, height: 240),
                         styleMask: [.titled], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        defer { w.close() }
        let canvas = CanvasNSView(session: s)
        w.contentView = canvas
        canvas.layout()
        w.makeFirstResponder(canvas)
        func mouse(_ type: NSEvent.EventType, _ point: CGPoint, flags: NSEvent.ModifierFlags = []) throws {
            let e = try #require(NSEvent.mouseEvent(with: type, location: canvas.convert(point, to: nil),
                modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            switch type {
            case .leftMouseDown: canvas.mouseDown(with: e)
            case .leftMouseDragged: canvas.mouseDragged(with: e)
            default: canvas.mouseUp(with: e)
            }
        }
        func key(_ code: UInt16, _ type: NSEvent.EventType = .keyDown, flags: NSEvent.ModifierFlags = []) throws {
            let e = try #require(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags,
                timestamp: 0, windowNumber: w.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "",
                isARepeat: false, keyCode: code))
            let wasIgnored = CanvasNSView.selfTestIgnoresKeyWindow
            CanvasNSView.selfTestIgnoresKeyWindow = true
            defer { CanvasNSView.selfTestIgnoresKeyWindow = wasIgnored }
            #expect(canvas.handleKey(e))
        }

        _ = try activate(s)
        let original = s.viewport
        let right = sample(0, in: s).viewLocation, bottom = sample(90, in: s).viewLocation
        try mouse(.leftMouseDown, right)
        try mouse(.leftMouseDragged, bottom)
        #expect(abs(s.viewport.rotation - original.rotation - .pi / 2) < 1e-9)
        try key(53) // Escape
        try mouse(.leftMouseUp, bottom)
        #expect(s.viewport == original)

        try key(49) // Space
        try mouse(.leftMouseDown, right)
        try mouse(.leftMouseDragged, bottom)
        try mouse(.leftMouseUp, bottom)
        try key(49, .keyUp)
        #expect(s.viewport.rotation == original.rotation)
        #expect(s.viewport.center != original.center)

        try key(49, flags: .command)
        try mouse(.leftMouseDown, right, flags: .command)
        try mouse(.leftMouseUp, right, flags: .command)
        try key(49, .keyUp, flags: .command)
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(2)
        while s.viewport.zoom <= original.zoom && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(s.viewport.zoom > original.zoom)
        #expect(s.viewport.rotation == original.rotation)

        s.setViewport(original, animated: false)
        try mouse(.leftMouseDown, right)
        try mouse(.leftMouseDragged, bottom)
        try mouse(.leftMouseUp, bottom)
        #expect(!s.isDirty)
        s.setActiveTool(.brush)
        s.options.paint.brush.diameter = 5
        let target = CGPoint(x: 80.5, y: 30.5)
        func viewPoint(_ p: CGPoint) -> CGPoint { s.viewport.documentToView(p, viewSize: canvas.bounds.size) }
        try mouse(.leftMouseDown, viewPoint(target))
        try mouse(.leftMouseUp, viewPoint(target))
        s.endPendingToolEdits()
        let raster = try #require(s.document.activeLayer?.raster)
        #expect(raster.pixel(atDocument: IntPoint(x: 80, y: 30)).w > 0.5)
        #expect(raster.pixel(atDocument: IntPoint(x: 64, y: 48)).w == 0)
        let rotated = s.viewport
        s.undo()
        #expect(!s.isDirty && s.viewport == rotated)
        s.redo()
        #expect(s.isDirty && s.viewport == rotated)
        #expect((s.document.activeLayer?.raster?.pixel(atDocument: IntPoint(x: 80, y: 30)).w ?? 0) > 0.5)

        s.setActiveTool(.rectangularMarquee)
        let corner = viewPoint(CGPoint(x: 75.5, y: 25.5))
        let opposite = viewPoint(CGPoint(x: 85.5, y: 35.5))
        try mouse(.leftMouseDown, corner, flags: .control)
        try mouse(.leftMouseDragged, opposite, flags: .control)
        try mouse(.leftMouseUp, opposite, flags: .control)
        let selection = try #require(s.document.selection)
        #expect(selection.coverage(80, 30) == 1)
        #expect(selection.coverage(64, 48) == 0)

        s.setActiveTool(.move)
        let destination = viewPoint(CGPoint(x: 93.5, y: 30.5))
        try mouse(.leftMouseDown, viewPoint(target), flags: .control)
        try mouse(.leftMouseDragged, destination, flags: .control)
        try mouse(.leftMouseUp, destination, flags: .control)
        let moved = try #require(s.document.activeLayer?.raster)
        #expect(moved.pixel(atDocument: IntPoint(x: 93, y: 30)).w > 0.5)
        #expect(moved.pixel(atDocument: IntPoint(x: 80, y: 30)).w == 0)
    }
    #endif
}
