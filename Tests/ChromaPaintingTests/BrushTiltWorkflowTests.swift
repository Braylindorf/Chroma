import ChromaCore
import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Testing

/// A leaning pen in a real editing session: what shows while painting, what is kept, and what Undo does with it.
@MainActor
@Suite struct BrushTiltWorkflowTests {
    enum Mode: String, CaseIterable, Sendable { case rgb8, rgb16, rgb32, gray8, gray16, lab16, cmyk8, cmyk16 }

    private static let size = IntSize(width: 1200, height: 900)
    private static let end = CGPoint(x: 900, y: 600)

    /// A clear layer, so its alpha is the stroke's coverage.
    private func makeSession(_ mode: Mode) throws -> EditorSession {
        var document: Document
        switch mode {
        case .cmyk8, .cmyk16:
            document = Document(size: Self.size, inkFormat: mode == .cmyk8 ? .cmyk8 : .cmyk16, profile: try .generic(), background: nil)
        case .rgb8, .gray8: document = Document(size: Self.size, pixelFormat: .rgba8, background: nil)
        case .rgb32: document = Document(size: Self.size, pixelFormat: .rgba32f, background: nil)
        default: document = Document(size: Self.size, pixelFormat: .rgba16u, background: nil)
        }
        if mode == .gray8 || mode == .gray16 { document.colorMode = .grayscale }
        if mode == .lab16 { document.colorMode = .lab }
        let app = AppModel()
        app.openWindow = nil
        let session = EditorSession(document: document, name: "Tilt", app: app)
        session.selectTool(.brush)
        session.options.paint.brush = BrushSettings(diameter: 90, hardness: 0.9, spacing: 0.1)
        session.options.paint.brush.smoothing = 0
        session.options.paint.brush.tiltControlsAngle = true
        session.options.paint.brush.tiltControlsRoundness = true
        return session
    }

    /// The pen leans along the stroke, further as it goes.
    private func event(_ t: Double, tilted: Bool) -> ToolEvent {
        ToolEvent(location: CGPoint(x: 200 + (Self.end.x - 200) * t, y: 200 + (Self.end.y - 200) * t), pressure: 0.8,
                  tilt: tilted ? CGPoint(x: 0.3 + 0.4 * t, y: 0.3 + 0.2 * t) : .zero, timestamp: t, isTablet: true)
    }

    /// Coverage on a grid over the document.
    private func coverage(_ session: EditorSession) -> [Float] {
        guard let layer = session.document.activeLayer else { return [] }
        return stride(from: 1, to: Self.size.height, by: 3).flatMap { y in
            stride(from: 1, to: Self.size.width, by: 3).map { x in
                let p = IntPoint(x: x, y: y)
                if let inks = layer.inkRaster { return Float(inks.sample(at: p).alpha) / Float(inks.format.maximum) }
                return layer.raster?.pixel(atDocument: p).w ?? 0
            }
        }
    }

    @Test(arguments: Mode.allCases) func previewCommitUndoAndRedoAgree(_ mode: Mode) async throws {
        func paint(tilted: Bool) async throws -> (EditorSession, live: [Float]) {
            let session = try makeSession(mode)
            let tool = session.activeTool
            tool.mouseDown(event(0, tilted: tilted), session)
            for step in 1...12 { tool.mouseDragged(event(Double(step) / 12, tilted: tilted), session) }
            // The curve waits for one sample more than it draws, so a last step too short for a dab completes the preview.
            let end = event(1.00001, tilted: tilted)
            tool.mouseDragged(end, session)
            // The stroke is complete once the preview holds still.
            var live = coverage(session)
            for _ in 0..<100 {
                try await Task.sleep(for: .milliseconds(60))
                let next = coverage(session)
                if next == live, next.contains(where: { $0 > 0 }) { break }
                live = next
            }
            tool.mouseUp(end, session)
            await session.waitForPendingToolEdits()
            return (session, live)
        }
        let (session, live) = try await paint(tilted: true)
        let kept = coverage(session)
        #expect(kept.count { $0 > 0.5 } > 500)
        let worst = zip(live, kept).map { abs($0 - $1) }.max() ?? 1
        #expect(worst < 0.01, "the preview and the result differ by \(worst)")
        #expect(session.history.entries.count == 2)

        session.undo()
        #expect(coverage(session).allSatisfy { $0 == 0 })
        session.redo()
        let redone = coverage(session) == kept
        #expect(redone)

        let upright = coverage(try await paint(tilted: false).0)
        #expect(upright.reduce(0, +) > kept.reduce(0, +) * 1.5, "the leaning pen paints a flatter tip")
    }

    @Test(arguments: [Mode.rgb8, .cmyk16]) func lockedAndHiddenLayersStayAsTheyAre(_ mode: Mode) async throws {
        for hidden in [true, false] {
            let session = try makeSession(mode)
            session.document.updateLayer(try #require(session.document.activeLayerID)) {
                if hidden { $0.isVisible = false } else { $0.locks.insert(.pixels) }
            }
            let entries = session.history.entries.count
            let tool = session.activeTool
            tool.mouseDown(event(0, tilted: true), session)
            tool.mouseDragged(event(1, tilted: true), session)
            tool.mouseUp(event(1, tilted: true), session)
            await session.waitForPendingToolEdits()
            #expect(coverage(session).allSatisfy { $0 == 0 })
            #expect(session.history.entries.count == entries)
        }
    }
}
