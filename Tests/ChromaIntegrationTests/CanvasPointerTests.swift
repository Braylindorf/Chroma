import ChromaCore
import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Testing

@MainActor
@Suite struct CanvasPointerTests {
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
