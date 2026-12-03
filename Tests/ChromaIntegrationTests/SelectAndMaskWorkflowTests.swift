import ChromaCore
import ChromaTools
@testable import ChromaUI
import Testing

@MainActor
@Suite(.serialized) struct SelectAndMaskWorkflowTests {
    private let size = IntSize(width: 80, height: 60)

    private func session(selection: Bool = true) -> (EditorSession, LayerID) {
        let app = AppModel()
        app.openWindow = nil
        let layer = Layer.pixels("Photo", buffer: PixelBuffer(width: 80, height: 60, fill: .white), at: .zero, format: .rgba8)
        var document = Document(size: size, pixelFormat: .rgba8, layers: [layer])
        document.setActiveLayer(layer.id)
        if selection { document.selection = Selection(rect: IntRect(x: 20, y: 15, width: 40, height: 30), canvas: size) }
        return (EditorSession(document: document, name: "Select and Mask", app: app), layer.id)
    }

    private let refinement = SelectionRefinement(feather: 4)

    @Test func everyOutputNeedsASelection() {
        let (s, _) = session(selection: false)
        for output in SelectAndMaskOutput.allCases {
            #expect(s.selectAndMaskReason(output, in: s.document) == "Make a selection first.")
        }
        s.applySelectAndMask(refinement, output: .selection)
        #expect(s.document.selection == nil)
        #expect(!s.history.canUndo)
    }

    @Test func outputToSelectionIsOneUndoableStep() {
        let (s, _) = session()
        let before = s.document.selection
        s.applySelectAndMask(refinement, output: .selection)
        let refined = try! #require(s.document.selection)
        #expect(!refined.isHardEdged)
        s.undo()
        #expect(s.document.selection == before)
    }

    @Test func outputToLayerMaskReplacesTheMaskAndDeselects() {
        let (s, id) = session()
        s.applySelectAndMask(refinement, output: .layerMask)
        let mask = try! #require(s.document.layer(id)?.mask)
        #expect(mask.coverage(atDocument: IntPoint(x: 40, y: 30)) == 1)
        #expect(mask.coverage(atDocument: IntPoint(x: 2, y: 2)) == 0)
        #expect(s.document.selection == nil)
        s.undo()
        #expect(s.document.layer(id)?.mask == nil)
        #expect(s.document.selection != nil)
    }

    @Test func newLayerOutputsHideTheSourceInOneStep() {
        for output in [SelectAndMaskOutput.newLayer, .newLayerWithMask] {
            let (s, id) = session()
            let count = s.document.layers.count
            s.applySelectAndMask(refinement, output: output)
            #expect(s.document.layers.count == count + 1)
            #expect(s.document.layer(id)?.isVisible == false)
            #expect(s.document.activeLayerID != id)
            #expect(s.document.selection == nil)
            if output == .newLayerWithMask { #expect(s.document.activeLayer?.mask != nil) }
            s.undo()
            #expect(s.document.layers.count == count)
            #expect(s.document.layer(id)?.isVisible == true)
        }
    }

    @Test func freeTransformCheckboxFollowsThePendingTransform() {
        let (s, _) = session(selection: false)
        #expect(!s.isFreeTransforming)
        SelectionTools.beginFreeTransform(s)
        #expect(s.isFreeTransforming)
        s.endPendingToolEdits()
        #expect(!s.isFreeTransforming)
        SelectionTools.beginFreeTransform(s)
        #expect(s.isFreeTransforming)
        s.activeTool.cancelPending(s)
        #expect(!s.isFreeTransforming)
    }
}
