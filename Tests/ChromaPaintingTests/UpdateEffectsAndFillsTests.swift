import AppKit
import ChromaCore
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import Testing

@MainActor
@Suite struct UpdateEffectsAndFillsTests {
    private let size = IntSize(width: 64, height: 48)

    private func session(_ doc: Document) -> EditorSession {
        _ = NSApplication.shared
        let defaults = TestDefaults.make("update-effects")
        return EditorSession(document: doc, name: "Drawing", app: AppModel(swatchDefaults: defaults), viewDefaults: defaults)
    }

    @Test func oneStepForTheDocument() throws {
        var child = Layer(name: "Hidden", content: .solidColor(.white))
        child.locks = .all
        child.isVisible = false
        child.style = LayerStyle()
        child.style?.colorOverlay = ColorOverlayEffect()
        child.style?.usesCoverageDrawing = nil
        var pattern = PatternFill(pattern: Pattern.builtInPresets[0])
        pattern.placement.usesPixelGrid = nil
        let tile = Layer(name: "Tile", content: .patternFill(pattern))
        let s = session(Document(size: size, layers: [.group("Group", children: [child]), tile]))
        s.app.copiedLayerStyle = child.style
        #expect(s.updateEffectsAndFillsReason == nil)
        var invalidated = false
        s.onInvalidate = { _ in invalidated = true }
        s.updateEffectsAndFills()
        #expect(invalidated)
        #expect(s.history.entries.map(\.name) == ["Open", "Update Effects and Fills"])
        #expect(s.statusMessage == "Effects and fills updated.")
        #expect(s.app.copiedLayerStyle == child.style)
        #expect(s.document.layer(child.id)?.style?.usesCoverageDrawing == true)
        #expect(s.updateEffectsAndFillsReason == "No effects or fills need updating.")
        s.statusMessage = nil
        invalidated = false
        s.updateEffectsAndFills()
        #expect(s.history.entries.count == 2 && !invalidated && s.statusMessage == nil)
        s.undo()
        #expect(s.document.layer(child.id)?.style == child.style)
        #expect(s.updateEffectsAndFillsReason == nil)
        guard case .patternFill(let restored) = s.document.layer(tile.id)?.content else {
            Issue.record("Lost the pattern fill")
            return
        }
        #expect(restored == pattern)
        s.redo()
        #expect(s.updateEffectsAndFillsReason != nil)
        #expect(s.document.layer(child.id)?.style?.usesCoverageDrawing == true)
    }

    @Test func aMoveEndsBeforeTheUpdate() throws {
        var fill = PatternFill(pattern: Pattern.builtInPresets[0])
        fill.placement.usesPixelGrid = nil
        let layer = Layer(name: "Tile", content: .patternFill(fill))
        let s = session(Document(size: size, layers: [layer]))
        s.setActiveTool(.move)
        let tool = s.activeTool
        tool.mouseDown(ToolEvent(location: CGPoint(x: 20, y: 20), modifiers: .control), s)
        tool.mouseDragged(ToolEvent(location: CGPoint(x: 27, y: 24), modifiers: .control), s)
        try #require(tool.hasPendingState)
        s.updateEffectsAndFills()
        #expect(!tool.hasPendingState && s.history.entries.count == 3)
        s.undo()
        fill.offset = SIMD2(7, 4)
        guard case .patternFill(let moved) = s.document.activeLayer?.content else {
            Issue.record("Lost the moved fill")
            return
        }
        #expect(moved == fill)
    }

    @Test func onlyThePlacementNeedsUpdating() {
        var layer = Layer(name: "Overlay", content: .solidColor(.white))
        layer.style = LayerStyle()
        layer.style?.patternOverlay = PatternOverlayEffect(pattern: Pattern.builtInPresets[0])
        layer.style?.patternOverlay?.fill.placement.usesPixelGrid = nil
        let s = session(Document(size: size, layers: [layer]))
        #expect(s.updateEffectsAndFillsReason == nil)
        s.updateEffectsAndFills()
        #expect(s.updateEffectsAndFillsReason != nil)
        #expect(s.document.activeLayer?.style?.patternOverlay?.fill.placement.usesPixelGrid == true)
    }

    @Test func nativeInksGiveTheModeReason() throws {
        let s = session(Document(size: size, inkFormat: .cmyk8, profile: try .generic()))
        let reason = try #require(s.inkReason(.layerEffects))
        #expect(s.updateEffectsAndFillsReason == reason)
        s.updateEffectsAndFills()
        #expect(!s.history.canUndo)
    }
}
