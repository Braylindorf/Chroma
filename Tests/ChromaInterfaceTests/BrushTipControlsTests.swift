import AppKit
import ChromaCore
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import SwiftUI
import Testing

/// The options bar's brush button and popover, operated as an assistive app does, and the outline the canvas draws.
@MainActor
@Suite(.serialized) struct BrushTipControlsTests {
    nonisolated private static let brushes: [ToolID] = [
        .brush, .pencil, .eraser, .cloneStamp, .spotHealing, .blur, .sharpen, .smudge, .dodge, .burn, .sponge,
        .mixerBrush, .healingBrush, .patternStamp, .colorReplacement, .backgroundEraser
    ]

    @Test func everyToolWithABrushHasTheButton() {
        let token = NSObject()
        AssistiveClient.begin(token)
        defer { AssistiveClient.end(token) }
        for tool in ToolID.allCases {
            let has = EditorSession.brushKeyPath(for: tool) != nil
            #expect(has == Self.brushes.contains(tool), "\(tool.rawValue)")
            let session = Self.session(tool)
            Bar.withShared(session) { bar in
                #expect(bar.labels.contains("Brush Tip") == has, "\(tool.rawValue)")
                if has { #expect(bar.isEnabled("Brush Tip") == true) }
            }
        }
    }

    /// The popover edits the active tool's brush and nothing else.
    @Test(arguments: brushes) func controlsChangeTheToolsOwnBrush(_ tool: ToolID) throws {
        let session = Self.session(tool)
        let brush = try #require(EditorSession.brushKeyPath(for: tool))
        session.options[keyPath: brush].diameter = 40
        var expected = session.options
        try Bar.withShared(session) { bar in
            let popover = try #require(bar.openPopover("Brush Tip"))
            #expect(popover.labels.contains("Hardness") == (tool != .pencil), "\(popover.labels)")

            #expect(popover.type("55", into: "Size"))
            #expect(popover.type("40", into: "Spacing"))
            #expect(popover.type("30", into: "Angle"))
            #expect(popover.type("25", into: "Roundness"))
            #expect(popover.press("Pen tilt sets angle"))
            #expect(popover.press("Pen tilt sets roundness"))
            expected[keyPath: brush].diameter = 55
            expected[keyPath: brush].spacing = 0.4
            expected[keyPath: brush].angle = -30 // Counterclockwise on screen.
            expected[keyPath: brush].roundness = 0.25
            expected[keyPath: brush].tiltControlsAngle = true
            expected[keyPath: brush].tiltControlsRoundness = true
            #expect(session.options[keyPath: brush] == expected[keyPath: brush])
            let onlyThisBrush = session.options == expected
            #expect(onlyThisBrush)
            #expect(popover.value("Tip Shape") == "30 degrees, roundness 25%")

            // Out of range values stop at the limits.
            #expect(popover.type("0", into: "Roundness"))
            #expect(popover.type("5000", into: "Spacing"))
            #expect(session.options[keyPath: brush].roundness == 0.01)
            #expect(session.options[keyPath: brush].spacing == 10)
        }
    }

    private static let shapeControls = ["Tip Shape", "Angle", "Roundness", "Pen tilt sets angle", "Pen tilt sets roundness"]

    /// Settings the tip can't use are disabled and say why. The rest keep working.
    @Test func controlsSayWhyTheyCannotChangeTheTip() throws {
        let cases: [(ToolID, EraserMode, Double, String?)] = [
            (.eraser, .block, 30, "The Block eraser is always an upright square."),
            (.eraser, .pencil, 30, nil), (.eraser, .brush, 30, nil),
            (.eraser, .pencil, 1, "A 1 px hard tip is always a single pixel."),
            (.pencil, .brush, 1, "A 1 px hard tip is always a single pixel."),
            (.pencil, .brush, 2, nil), (.brush, .brush, 1, nil)
        ]
        for (tool, mode, size, reason) in cases {
            let session = Self.session(tool)
            session.options.paint.eraserMode = mode
            session.options[keyPath: try #require(EditorSession.brushKeyPath(for: tool))].diameter = size
            try Bar.withShared(session) { bar in
                let popover = try #require(bar.openPopover("Brush Tip"))
                for label in Self.shapeControls {
                    #expect(popover.isEnabled(label) == (reason == nil), "\(tool.rawValue) \(mode.rawValue) \(size): \(label)")
                    let help = try #require(popover.help(label), "\(label)")
                    if let reason { #expect(help == reason, "\(label)") } else { #expect(!help.isEmpty, "\(label)") }
                }
                for label in ["Size", "Spacing"] { #expect(popover.isEnabled(label) == true, "\(label)") }
                #expect(popover.labels.contains("Hardness") == (tool == .brush || tool == .eraser && mode == .brush))
            }
        }
    }

    /// The Pencil's shape controls come on as soon as its tip has a shape.
    @Test func growingThePencilGivesItAShape() throws {
        let session = Self.session(.pencil)
        try Bar.withShared(session) { bar in
            let popover = try #require(bar.openPopover("Brush Tip"))
            #expect(popover.isEnabled("Roundness") == false)
            #expect(popover.type("9", into: "Size"))
            #expect(popover.isEnabled("Roundness", settlingOn: true) == true)
        }
    }

    @Test func draggingTheTipTurnsItAndFlattensIt() async throws {
        let session = Self.session(.brush)
        func drag(_ from: CGPoint, _ points: [CGPoint], until done: (() -> Bool)? = nil) async throws {
            let window = NSWindow(contentRect: CGRect(x: -4000, y: 0, width: 320, height: 270), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let options = BrushTipOptions(kp: try #require(EditorSession.brushKeyPath(for: session.activeToolID)), showsHardness: true)
            let host = NSHostingView(rootView: options.environment(session))
            window.contentView = host
            window.orderFrontRegardless()
            defer { window.close() }
            func wait() async throws {
                settleHost(host, sleep: 0.002)
                try await Task.sleep(for: .milliseconds(3))
            }
            settleHost(host, sleep: 0)
            for _ in 0..<20 where host.bounds.height <= 0 { try await wait() }
            try await wait()
            let height = host.bounds.height
            func send(_ type: NSEvent.EventType, _ p: CGPoint) async throws {
                // The dial is at the top left, inside the popover's margin.
                let place = CGPoint(x: Theme.space3 + p.x, y: height - Theme.space3 - p.y)
                window.sendEvent(try #require(NSEvent.mouseEvent(with: type, location: place, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)))
                try await wait()
            }
            try await send(.leftMouseDown, from)
            for p in points { try await send(.leftMouseDragged, p) }
            // A busy machine delivers the last drag late, and closing the window would lose it.
            if let done {
                for _ in 0..<600 where !done() { try await wait() }
            } else {
                for _ in 0..<3 { try await wait() }
            }
            try await send(.leftMouseUp, points.last ?? from)
        }
        let center = BrushTipDialGeometry.center
        try await drag(center + CGPoint(x: 30, y: 0), [center + CGPoint(x: 30, y: -30)]) { session.options.paint.brush.angle == -45 }
        #expect(session.options.paint.brush.angle == -45)
        #expect(session.options.paint.brush.roundness == 1)
        // The short axis runs from the top left to the bottom right.
        let handle = try #require(BrushTipDialGeometry(angle: 45, roundness: 1).handles.first)
        try await drag(handle, [center + (handle - center) * 0.8, center + (handle - center) * 0.4]) { session.options.paint.brush.roundness == 0.4 }
        #expect(session.options.paint.brush.roundness == 0.4)
        #expect(session.options.paint.brush.angle == -45)

        // A tip without a shape ignores the same drags.
        session.options.paint.eraserMode = .block
        session.setActiveTool(.eraser)
        let before = session.options
        try await drag(center + CGPoint(x: 30, y: 0), [center + CGPoint(x: 0, y: -50)])
        let unchanged = session.options == before
        #expect(unchanged)
    }

    @Test func popoverFitsItsContent() throws {
        for tool in [ToolID.brush, .pencil] {
            try Bar.withShared(Self.session(tool)) { bar in
                let window = try #require(bar.openPopover("Brush Tip")).window
                let content = try #require(window.contentView).fittingSize
                #expect(content.width > 250 && content.width < 400 && content.height > 200 && content.height < 320)
                #expect(window.frame.size == content)
            }
        }
    }

    @Test func dialGeometry() throws {
        let dial = BrushTipDialGeometry(angle: 30, roundness: 0.5)
        let center = BrushTipDialGeometry.center, radius = BrushTipDialGeometry.radius
        #expect(dial.angle(toward: dial.pointer, snapping: false) == 30)
        #expect(dial.angle(toward: CGPoint(x: center.x, y: 0), snapping: false) == 90)
        #expect(dial.angle(toward: CGPoint(x: center.x + 50, y: center.y - 20), snapping: true) == 15)
        #expect(dial.angle(toward: center, snapping: false) == nil)
        for handle in dial.handles {
            #expect(abs(handle.distance(to: center) - radius / 2) < 0.001)
            #expect(dial.grabsShortAxis(at: handle) && dial.roundness(at: handle) == 0.5)
        }
        #expect(!dial.grabsShortAxis(at: dial.pointer))
        #expect(dial.roundness(at: center) == 0.01 && dial.roundness(at: CGPoint(x: center.x - 500, y: center.y - 900)) == 1)
    }

    /// Native CMYK keeps its own copy of the options, and the popover edits that one.
    @Test func cmykSessionsKeepTheirOwnTip() throws {
        let app = AppModel()
        app.openWindow = nil
        let session = try app.createInkDocument(NewDocumentSpec(size: IntSize(width: 64, height: 48), colorMode: .cmyk), profile: .generic())
        session.setActiveTool(.brush)
        try Bar.withShared(session) { bar in
            let popover = try #require(bar.openPopover("Brush Tip"))
            #expect(popover.type("20", into: "Roundness"))
            #expect(session.options.paint.brush.roundness == 0.2)
            #expect(app.toolOptions.paint.brush.roundness == 1)
        }
    }

    // MARK: Canvas

    /// The outline is the tip's shape on the page, so it turns with the view.
    @Test func canvasOutlineIsTheTip() throws {
        let session = Self.session(.brush)
        let canvas = CanvasNSView(session: session)
        canvas.frame = CGRect(x: 0, y: 0, width: 400, height: 300)
        func outline() throws -> CGRect {
            canvas.pointerHovered(at: CGPoint(x: 200, y: 150))
            session.activeTool.mouseMoved(ToolEvent(location: CGPoint(x: 32, y: 24)), session)
            canvas.refreshOverlay()
            let paths = canvas.overlay.brushOutlinePaths
            #expect(paths.count == 2 && paths.first == paths.last)
            return try #require(paths.first).boundingBoxOfPath
        }
        func close(_ rect: CGRect, _ width: CGFloat, _ height: CGFloat) -> Bool {
            abs(rect.width - width) < 0.5 && abs(rect.height - height) < 0.5
        }
        session.viewport.zoom = 2
        session.options.paint.brush.diameter = 50
        #expect(close(try outline(), 100, 100))
        session.options.paint.brush.roundness = 0.3
        #expect(close(try outline(), 100, 30))
        session.options.paint.brush.angle = 90
        #expect(close(try outline(), 30, 100))
        session.viewport.rotation = .pi / 2
        #expect(close(try outline(), 100, 30))
        session.viewport.rotation = 0

        session.options.paint.eraserMode = .block
        session.options.paint.eraser.diameter = 50
        session.setActiveTool(.eraser)
        #expect(close(try outline(), 100, 100))
        #expect(canvas.overlay.brushOutlinePaths.first?.contains(CGPoint(x: 48, y: 48)) == true, "a square has corners")
    }

    /// A pen leaning one way on screen leans that way on the page however the view is turned or stretched.
    @Test func tiltFollowsTheView() {
        var view = Viewport()
        let lean = CGPoint(x: 0.3, y: 0.4)
        #expect(CanvasNSView.documentTilt(lean, in: view) == lean)
        #expect(CanvasNSView.documentTilt(.zero, in: view) == .zero)
        for (rotation, aspect) in [(0.7, 1.0), (-2, 1), (0, 2), (1.1, 0.5)] {
            view.rotation = rotation
            view.pixelAspect = aspect
            let page = CanvasNSView.documentTilt(lean, in: view)
            #expect(abs(page.length - 0.5) < 1e-9)
            var t = view.transform(viewSize: .zero)
            (t.tx, t.ty) = (0, 0)
            let shown = page.applying(t)
            #expect(abs(atan2(shown.y, shown.x) - atan2(lean.y, lean.x)) < 1e-9)
        }
    }

    private static func session(_ tool: ToolID) -> EditorSession {
        let app = AppModel()
        app.openWindow = nil
        var d = Document(size: IntSize(width: 64, height: 48), background: .white)
        d.layers.append(Layer.pixels("Paint"))
        d.setActiveLayer(d.layers[1].id)
        let session = EditorSession(document: d, name: "Brush tip", app: app)
        session.setActiveTool(tool)
        return session
    }
}
