import AppKit
import ChromaCore
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Observation
import Testing

@MainActor
@Suite struct CanvasPointerTests {
    // The test app never takes focus from the foreground application.
    private final class CanvasWindow: NSWindow {
        var key = true
        override var isKeyWindow: Bool { key }
    }

    private func withBrush(_ draw: (CanvasNSView, CanvasWindow, EditorSession) throws -> Void) throws {
        _ = NSApplication.shared
        let size = IntSize(width: 64, height: 64)
        let session = EditorSession(document: Document(size: size, background: nil), name: "Brush", app: AppModel())
        session.selectTool(.brush)
        session.options.paint.brush.diameter = 4
        let canvas = CanvasNSView(session: session)
        let window = CanvasWindow(contentRect: NSRect(origin: .zero, size: size.cgSize), styleMask: .borderless,
                                  backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = canvas
        defer { window.close() }
        canvas.layout()
        window.makeFirstResponder(canvas)
        session.setViewport(Viewport(center: CGPoint(x: 32, y: 32)), animated: false)
        try draw(canvas, window, session)
    }

    private func mouse(_ type: NSEvent.EventType, in window: NSWindow) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(with: type, location: CGPoint(x: 12, y: 32), modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            eventNumber: 1, clickCount: 1, pressure: 1))
    }

    @Test func spacePanEndsWhenFocusIsLostOrControlIsPressed() throws {
        try withBrush { canvas, window, session in
            let number = window.windowNumber
            func space(_ type: NSEvent.EventType, flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
                try #require(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: 0,
                    windowNumber: number, context: nil, characters: " ", charactersIgnoringModifiers: " ",
                    isARepeat: false, keyCode: 49))
            }
            let viewport = session.viewport
            for lostFocus in [true, false] {
                try #require(canvas.handleKey(try space(.keyDown)))
                if lostFocus {
                    window.key = false
                    NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
                    window.key = true
                } else {
                    _ = canvas.handleKey(try space(.keyUp, flags: .control))
                }
                canvas.mouseDown(with: try mouse(.leftMouseDown, in: window))
                canvas.mouseUp(with: try mouse(.leftMouseUp, in: window))
                session.endPendingToolEdits()
                #expect(session.viewport == viewport)
                #expect(session.history.currentIndex == 1 && session.history.current.name == "Brush Tool")
                session.undo()
            }
        }
    }

    // Make any attempt to read the mouse-only click count observable without an AppKit exception.
    private final class PenSample: NSEvent {
        override var type: NSEvent.EventType { .tabletPoint }
        override var subtype: NSEvent.EventSubtype { .tabletPoint }
        override var clickCount: Int { Issue.record("A tablet point has no click count"); return 0 }
        override var pressure: Float { 1 }
        override var tilt: NSPoint { .zero }
        override var locationInWindow: NSPoint { CGPoint(x: 52, y: 32) }
        override var modifierFlags: NSEvent.ModifierFlags { [] }
        override var timestamp: TimeInterval { ProcessInfo.processInfo.systemUptime }
    }

    @Test func tabletPointAddsASampleBetweenButtonEvents() throws {
        try withBrush { canvas, window, session in
            canvas.mouseDown(with: try mouse(.leftMouseDown, in: window))
            canvas.tabletPoint(with: PenSample())
            canvas.mouseUp(with: try mouse(.leftMouseUp, in: window))
            session.endPendingToolEdits()
            let raster = try #require(session.document.activeLayer?.raster)
            #expect(raster.pixel(atDocument: IntPoint(x: 32, y: 32)).w > 0)
        }
    }

    @Test func brushSamplesUpdateOnlyThePointerAndPressureMarks() throws {
        try withBrush { canvas, _, session in
            session.addGuide(.horizontal, at: 48)
            session.options.paint.brush.diameter = 32
            session.options.paint.brush.tiltControlsRoundness = true
            canvas.refreshOverlay()
            let revision = session.overlayRevision
            let point = CGPoint(x: 18, y: 23)
            canvas.pointerHovered(at: point)
            let brush = session.activeTool
            brush.mouseMoved(ToolEvent(location: point), session)
            #expect(canvas.overlay.brushOutlinePaths.count == 2)
            // A stationary pen still changes both the pose and the inner outline.
            let pen = ToolEvent(location: point, pressure: 0.5, tilt: CGPoint(x: 0.5, y: 0), isTablet: true)
            brush.mouseMoved(pen, session)
            let paths = canvas.overlay.brushOutlinePaths.map(\.boundingBoxOfPath)
            #expect(paths.map(\.width) == [32, 16])
            #expect(paths.allSatisfy { $0.height < $0.width })
            #expect(canvas.overlay.content.guides == session.document.guides)
            #expect(session.overlayRevision == revision)

            session.showGuides = false
            #expect(canvas.overlay.content.guides.isEmpty)
            #expect(canvas.overlay.brushOutlinePaths.map(\.boundingBoxOfPath) == paths)
        }
    }

    @Test func identicalViewportSkipsOverlayWorkAndExternalChangesStillApply() async {
        let session = EditorSession(document: Document(size: IntSize(width: 64, height: 64)),
                                    name: "Viewport", app: AppModel())
        let canvas = CanvasNSView(session: session)
        let first = Viewport(zoom: 2, center: CGPoint(x: 32, y: 32))
        canvas.setViewport(first, animated: false)
        #expect(canvas.overlay.content.transform == first.transform(viewSize: canvas.bounds.size))
        // The queued observer must pick up a newer change even after synchronous navigation.
        var next = first
        next.rotation = .pi / 4
        session.viewport = next
        #expect(await eventually { canvas.renderer.viewport == next })
        #expect(canvas.overlay.content.transform == next.transform(viewSize: canvas.bounds.size))
        withObservationTracking {
            canvas.setViewport(next, animated: false)
        } onChange: {
            Issue.record("An unchanged viewport read overlay preferences again")
        }
        session.showExtras.toggle()
    }

    @Test func toolStateCannotRedrawAnOutlineWhenPointerIsOutside() {
        let session = EditorSession(document: Document(size: IntSize(width: 64, height: 64)),
                                    name: "Pointer", app: AppModel())
        session.selectTool(.brush)
        let canvas = CanvasNSView(session: session)
        let brush = session.activeTool
        // The tool keeps its last pressure sample when the canvas loses the pointer.
        brush.mouseMoved(ToolEvent(location: CGPoint(x: 18, y: 23)), session)
        #expect(brush.overlay(session).contains {
            if case .brushOutline = $0 { true } else { false }
        })
        canvas.refreshOverlay()
        #expect(canvas.overlay.content.brush == nil)
        #expect(canvas.overlay.content.items.allSatisfy {
            if case .brushOutline = $0 { false } else { true }
        })
    }
}
