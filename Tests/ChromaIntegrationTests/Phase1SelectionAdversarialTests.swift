import ChromaCore
import ChromaIO
import ChromaRender
import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Foundation
import Testing

/// Independent adversarial tests for Single Row/Column Marquee, Selection Brush, Object Selection and
/// Select ▸ Subject across all modes, depths, targets, extreme inputs, and async/mid-gesture interleavings.
@MainActor
@Suite(.serialized) struct Phase1SelectionAdversarialTests {
    private func makeSession(mode: ColorMode = .rgb, depth: BitDepth = .eight,
                             size: IntSize = IntSize(width: 80, height: 60),
                             app: AppModel = AppModel()) throws -> EditorSession {
        app.openWindow = nil
        if mode == .cmyk {
            return try app.createInkDocument(NewDocumentSpec(name: "CMYK", size: size, colorMode: .cmyk, bitDepth: depth),
                                             profile: .generic())
        }
        return app.createDocument(NewDocumentSpec(name: "Doc", size: size, colorMode: mode, bitDepth: depth))
    }

    private func waitUntil(_ condition: @MainActor () -> Bool, timeout: Duration = .seconds(20)) async {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    // MARK: - Single Row & Single Column Marquee

    @Test func stripMarqueesSelectExactSingleRowOrColumnWithModesAndFeather() throws {
        let app = AppModel()
        let s = try makeSession(size: IntSize(width: 40, height: 30), app: app)

        // Single Row Marquee: drag from y=5 to y=12 selects ONLY row 12 across all 40 columns.
        s.setActiveTool(.singleRowMarquee)
        let rowTool = s.activeTool
        rowTool.mouseDown(ToolEvent(location: CGPoint(x: 10, y: 5.3)), s)
        rowTool.mouseDragged(ToolEvent(location: CGPoint(x: 10, y: 12.7)), s)
        rowTool.mouseUp(ToolEvent(location: CGPoint(x: 10, y: 12.7)), s)
        let sel1 = try #require(s.document.selection)
        #expect(sel1.bounds == IntRect(x: 0, y: 12, width: 40, height: 1))
        for x in 0..<40 { #expect(sel1.mask[x, 12] == 255) }
        #expect(sel1.mask[10, 11] == 0 && sel1.mask[10, 13] == 0)
        #expect(s.history.current.name == "Single Row Marquee")

        // Shift adds another row; Option subtracts row 12.
        rowTool.mouseDown(ToolEvent(location: CGPoint(x: 10, y: 20.2), modifiers: .shift), s)
        rowTool.mouseUp(ToolEvent(location: CGPoint(x: 10, y: 20.2), modifiers: .shift), s)
        #expect(s.document.selection?.mask[10, 12] == 255)
        #expect(s.document.selection?.mask[10, 20] == 255)

        rowTool.mouseDown(ToolEvent(location: CGPoint(x: 10, y: 12.2), modifiers: .option), s)
        rowTool.mouseUp(ToolEvent(location: CGPoint(x: 10, y: 12.2), modifiers: .option), s)
        #expect(s.document.selection?.mask[10, 12] == 0)
        #expect(s.document.selection?.mask[10, 20] == 255)

        // Single Column Marquee with Shift+Option intersects row 20 with column 15 -> single pixel (15, 20)!
        s.setActiveTool(.singleColumnMarquee)
        let colTool = s.activeTool
        colTool.mouseDown(ToolEvent(location: CGPoint(x: 15.4, y: 5), modifiers: [.shift, .option]), s)
        colTool.mouseUp(ToolEvent(location: CGPoint(x: 15.4, y: 5), modifiers: [.shift, .option]), s)
        let intersection = try #require(s.document.selection)
        #expect(intersection.bounds == IntRect(x: 15, y: 20, width: 1, height: 1))
        #expect(intersection.mask[15, 20] == 255)

        // Feather softens coverage around the strip.
        app.toolOptions.selection.feather = 3
        colTool.mouseDown(ToolEvent(location: CGPoint(x: 20.5, y: 10)), s)
        colTool.mouseUp(ToolEvent(location: CGPoint(x: 20.5, y: 10)), s)
        let feathered = try #require(s.document.selection)
        #expect(feathered.mask[20, 10] > 0)
        #expect(feathered.mask[21, 10] > 0 && feathered.mask[21, 10] < 255, "feather should soften neighbor")
        app.toolOptions.selection.feather = 0

        // Out-of-bounds strip coordinate (y < 0, y >= height, NaN) leaves existing selection untouched.
        let histBefore = s.history.entries.count
        s.setActiveTool(.singleRowMarquee)
        for badY in [-1.0, 30.0, Double.nan, Double.infinity] {
            rowTool.mouseDown(ToolEvent(location: CGPoint(x: 10, y: badY)), s)
            rowTool.mouseUp(ToolEvent(location: CGPoint(x: 10, y: badY)), s)
        }
        #expect(s.history.entries.count == histBefore)
    }

    @Test func stripMarqueeAndSelectionBrushWorkAcrossAllModesDepthsSizesAndLayerTypes() throws {
        let cases: [(ColorMode, BitDepth, IntSize)] = [
            (.rgb, .eight, IntSize(width: 1, height: 1)),
            (.rgb, .sixteen, IntSize(width: 17, height: 23)),
            (.rgb, .thirtyTwo, IntSize(width: 24, height: 24)),
            (.grayscale, .eight, IntSize(width: 24, height: 24)),
            (.grayscale, .thirtyTwo, IntSize(width: 24, height: 24)),
            (.lab, .sixteen, IntSize(width: 24, height: 24)),
            (.bitmap, .one, IntSize(width: 24, height: 24)),
            (.cmyk, .eight, IntSize(width: 24, height: 24)),
            (.cmyk, .sixteen, IntSize(width: 17, height: 23)),
        ]
        for (mode, depth, size) in cases {
            let app = AppModel()
            let s = try makeSession(mode: mode, depth: depth, size: size, app: app)
            // Lock and hide the active layer: selection tools must still work.
            if let lid = s.document.activeLayerID {
                s.setLocks(lid, .all)
                s.setVisibility(lid, false)
            }
            s.setActiveTool(.singleRowMarquee)
            s.activeTool.mouseDown(ToolEvent(location: CGPoint(x: 0.2, y: 0.2)), s)
            s.activeTool.mouseUp(ToolEvent(location: CGPoint(x: 0.2, y: 0.2)), s)
            #expect(s.document.selection?.bounds == IntRect(x: 0, y: 0, width: size.width, height: 1),
                    "Single Row failed in \(mode)/\(depth) \(size)")

            s.deselect()
            s.setActiveTool(.selectionBrush)
            app.toolOptions.selection.selectionBrushDiameter = 6
            s.activeTool.mouseDown(ToolEvent(location: CGPoint(x: 0.5, y: 0.5)), s)
            s.activeTool.mouseUp(ToolEvent(location: CGPoint(x: 0.5, y: 0.5)), s)
            #expect(s.document.selection?.mask[0, 0] == 255, "Selection Brush failed in \(mode)/\(depth) \(size)")
        }
    }

    // MARK: - Selection Brush

    @Test func selectionBrushAddSubtractHardnessExtremeSizesAndNoOps() throws {
        let app = AppModel()
        let s = try makeSession(size: IntSize(width: 80, height: 80), app: app)
        s.setActiveTool(.selectionBrush)
        let tool = s.activeTool

        // Subtracting with no selection is a no-op (0 history steps).
        app.toolOptions.selection.selectionBrushMode = .subtract
        tool.mouseDown(ToolEvent(location: CGPoint(x: 40, y: 40)), s)
        tool.mouseUp(ToolEvent(location: CGPoint(x: 40, y: 40)), s)
        #expect(s.document.selection == nil)
        #expect(s.history.entries.count == 1)

        // Click completely outside canvas is a no-op.
        app.toolOptions.selection.selectionBrushMode = .add
        app.toolOptions.selection.selectionBrushDiameter = 10
        tool.mouseDown(ToolEvent(location: CGPoint(x: -50, y: -50)), s)
        tool.mouseUp(ToolEvent(location: CGPoint(x: -50, y: -50)), s)
        #expect(s.document.selection == nil)
        #expect(s.history.entries.count == 1)

        // Soft brush (hardness = 0) produces partial edge coverage; hard brush (hardness = 1) is binary at center.
        app.toolOptions.selection.selectionBrushDiameter = 20
        app.toolOptions.selection.selectionBrushHardness = 0
        tool.mouseDown(ToolEvent(location: CGPoint(x: 40.5, y: 40.5)), s)
        tool.mouseUp(ToolEvent(location: CGPoint(x: 40.5, y: 40.5)), s)
        let soft = try #require(s.document.selection)
        #expect(soft.mask[40, 40] == 255)
        let mid = soft.mask[46, 40]
        #expect(mid > 0 && mid < 255, "soft brush should produce feathered edge, got \(mid)")
        #expect(s.history.current.name == "Selection Brush")

        // Option-drag subtracts from the selection.
        app.toolOptions.selection.selectionBrushHardness = 1
        app.toolOptions.selection.selectionBrushDiameter = 8
        tool.mouseDown(ToolEvent(location: CGPoint(x: 40.5, y: 40.5), modifiers: .option), s)
        tool.mouseUp(ToolEvent(location: CGPoint(x: 40.5, y: 40.5), modifiers: .option), s)
        #expect(s.document.selection?.mask[40, 40] == 0)
        #expect(s.document.selection?.mask[46, 40] == mid)

        // Zero, negative, NaN and huge (5000px) brush diameters do not crash and select sensibly.
        for d in [0.0, -10.0, Double.nan] {
            s.deselect()
            app.toolOptions.selection.selectionBrushDiameter = d
            tool.mouseDown(ToolEvent(location: CGPoint(x: 20.5, y: 20.5)), s)
            tool.mouseUp(ToolEvent(location: CGPoint(x: 20.5, y: 20.5)), s)
            s.endPendingToolEdits()
            #expect(s.document.selection?.mask[20, 20] == 255, "clamped diameter \(d) should still paint")
        }
        s.deselect()
        app.toolOptions.selection.selectionBrushDiameter = 5000
        tool.mouseDown(ToolEvent(location: CGPoint(x: 40, y: 40)), s)
        tool.mouseUp(ToolEvent(location: CGPoint(x: 40, y: 40)), s)
        s.endPendingToolEdits()
        #expect(s.document.selection?.bounds == s.document.bounds)
    }

    @Test func asyncSelectionBrushAndStripMarqueeCommandUndoRedoAndDeleteInterleavings() async throws {
        // Use 300x300 (> 65_536 area) so SelectionEditQueue dispatches to SelectionWorker.masks asynchronously.
        let app = AppModel()
        let s = try makeSession(size: IntSize(width: 300, height: 300), app: app)
        s.newLayer()
        s.fillSelection(with: .white)
        let activeLayer = try #require(s.document.activeLayerID)

        // 1. Released async Selection Brush stroke MUST land before fillSelection command!
        s.setActiveTool(.selectionBrush)
        app.toolOptions.selection.selectionBrushDiameter = 80
        app.toolOptions.selection.selectionBrushHardness = 1
        let brush = s.activeTool
        brush.mouseDown(ToolEvent(location: CGPoint(x: 150, y: 150)), s)
        brush.mouseDragged(ToolEvent(location: CGPoint(x: 180, y: 150)), s)
        brush.mouseUp(ToolEvent(location: CGPoint(x: 180, y: 150)), s)
        #expect(brush.hasPendingState, "300x300 stroke with diameter 80 should run async")
        s.fillSelection(with: RGBA(r: 1, g: 0, b: 0))
        #expect(!brush.hasPendingState)
        let filled = try #require(s.document.layer(activeLayer)?.raster)
        #expect(filled.pixel(atDocument: IntPoint(x: 160, y: 150)).x > 0.9)
        #expect(filled.pixel(atDocument: IntPoint(x: 10, y: 10)).y > 0.9, "outside selection stayed white")

        // 2. Released async Selection Brush stroke + immediate Delete key (`deleteSelectedPixelsIfPossible`)
        //    MUST clear the selected pixels, NOT delete the entire active layer!
        s.deselect()
        let layerCountBeforeDelete = s.document.layers.count
        brush.mouseDown(ToolEvent(location: CGPoint(x: 100, y: 100)), s)
        brush.mouseUp(ToolEvent(location: CGPoint(x: 100, y: 100)), s)
        #expect(brush.hasPendingState)
        _ = s.deleteSelectedPixelsIfPossible()
        #expect(s.document.layers.count == layerCountBeforeDelete,
                "deleteSelectedPixelsIfPossible deleted the active layer instead of finishing the released Selection Brush stroke and clearing selected pixels")
        #expect(s.document.layer(activeLayer)?.raster?.pixel(atDocument: IntPoint(x: 100, y: 100)).w == 0)

        // 3. Undo and Redo while async Selection Brush is still running cancel unfinished work & keep redo!
        s.newLayer() // push a step we can undo & redo
        let redoTargetLayerID = try #require(s.document.activeLayerID)
        s.undo()
        #expect(s.history.canRedo)
        s.deselect()
        // Re-create an undoable step cleanly so canRedo is true right before the async stroke.
        s.newLayer()
        let redoLayer2 = try #require(s.document.activeLayerID)
        s.undo()
        #expect(s.history.canRedo)
        #expect(s.document.layer(redoLayer2) == nil)
        _ = redoTargetLayerID

        brush.mouseDown(ToolEvent(location: CGPoint(x: 150, y: 150)), s)
        brush.mouseUp(ToolEvent(location: CGPoint(x: 150, y: 150)), s)
        #expect(brush.hasPendingState)
        s.redo()
        #expect(!brush.hasPendingState)
        #expect(s.document.layer(redoLayer2) != nil, "redo must survive an unfinished async selection stroke")
        #expect(s.document.selection == nil)

        // 4. Mid-drag (NOT released) command drops the in-progress Selection Brush stroke.
        s.deselect()
        brush.mouseDown(ToolEvent(location: CGPoint(x: 50, y: 50)), s)
        brush.mouseDragged(ToolEvent(location: CGPoint(x: 70, y: 50)), s)
        #expect(brush.hasPendingState)
        s.setActiveTool(.singleRowMarquee)
        #expect(!brush.hasPendingState)
        #expect(s.document.selection == nil)

        // 5. Async Single Row Marquee: released strip lands before tool switch and save.
        let strip = s.activeTool
        strip.mouseDown(ToolEvent(location: CGPoint(x: 10, y: 42)), s)
        strip.mouseUp(ToolEvent(location: CGPoint(x: 10, y: 42)), s)
        #expect(strip.hasPendingState)
        s.setActiveTool(.move)
        #expect(!strip.hasPendingState)
        #expect(s.document.selection?.bounds == IntRect(x: 0, y: 42, width: 300, height: 1))

        // 6. Direct tool.keyDown(.escape) mid-drag cancels Strip Marquee and Selection Brush.
        s.deselect()
        s.setActiveTool(.selectionBrush)
        let b2 = s.activeTool
        b2.mouseDown(ToolEvent(location: CGPoint(x: 50, y: 50)), s)
        #expect(b2.hasPendingState)
        let handled = b2.keyDown(.escape, modifiers: [], s)
        #expect(handled && !b2.hasPendingState, "SelectionBrushTool.keyDown(.escape) should cancel pending drag")
        b2.cancelPending(s)
    }

    // MARK: - Object Selection & Select ▸ Subject

    @Test func objectSelectionAndSelectSubjectInterleavingsCancellationAndEdgeCases() async throws {
        let app = AppModel()
        let s = try makeSession(size: IntSize(width: 120, height: 120), app: app)
        let other = try makeSession(size: IntSize(width: 120, height: 120), app: app)

        // Seed an existing selection on a solid white canvas: Select Subject finds no foreground -> keeps prior selection!
        s.setSelection(SelectionOps.rectangle(CGRect(x: 10, y: 10, width: 20, height: 20), canvas: s.document.size),
                       name: "Seed Selection")
        let priorBounds = s.document.selection?.bounds
        let histBefore = s.history.entries.count
        s.selectSubject()
        await waitUntil { !s.foregroundAnalysisInProgress }
        #expect(!s.foregroundAnalysisInProgress)
        #expect(s.document.selection?.bounds == priorBounds, "blank canvas Select Subject must keep prior selection")
        #expect(s.history.entries.count == histBefore)

        // Active layer only (`allLayers == false`) refuses hidden layer and adjustment layer cleanly.
        s.setActiveTool(.objectSelection)
        app.toolOptions.selection.objectSelectionSampleAllLayers = false
        let obj = s.activeTool

        s.addAdjustmentLayer(.invert)
        s.statusMessage = nil
        obj.mouseDown(ToolEvent(location: CGPoint(x: 10, y: 10)), s)
        obj.mouseUp(ToolEvent(location: CGPoint(x: 100, y: 100)), s)
        #expect(!obj.hasPendingState)
        #expect(!s.foregroundAnalysisInProgress)
        #expect(s.statusMessage?.contains("Sample All Layers") == true)

        s.newLayer()
        let hiddenID = try #require(s.document.activeLayerID)
        s.setVisibility(hiddenID, false)
        s.statusMessage = nil
        obj.mouseDown(ToolEvent(location: CGPoint(x: 10, y: 10)), s)
        obj.mouseUp(ToolEvent(location: CGPoint(x: 100, y: 100)), s)
        #expect(!obj.hasPendingState)
        #expect(s.statusMessage?.contains("Show the active layer") == true)

        // Start Select Subject while Brush is active, then immediately switch tool in OTHER session -> cancels cleanly.
        s.setActiveTool(.brush)
        s.selectSubject()
        #expect(s.foregroundAnalysisInProgress)
        other.setActiveTool(.move)
        #expect(!s.foregroundAnalysisInProgress)
        #expect(!s.tool(for: .objectSelection).hasPendingState)

        // Start Select Subject while Brush is active, then Undo -> should cancel analysis cleanly (and check history!).
        s.newLayer()
        let layerBeforeUndo = try #require(s.document.activeLayerID)
        s.setActiveTool(.brush)
        s.selectSubject()
        #expect(s.foregroundAnalysisInProgress)
        s.undo()
        #expect(!s.foregroundAnalysisInProgress)
        #expect(!s.tool(for: .objectSelection).hasPendingState)
        // Note: if Select Subject was active while Brush was the active tool, did Undo ALSO undo New Layer?
        #expect(s.document.layer(layerBeforeUndo) != nil,
                "Undo while Select Subject is running (with another tool active) undid the previous layer instead of only cancelling the running analysis")

        // Object Selection Lasso mode mid-drag interleaving with mode conversion.
        let s2 = try makeSession(size: IntSize(width: 80, height: 80), app: app)
        s2.setActiveTool(.objectSelection)
        app.toolOptions.selection.objectSelectionShape = .lasso
        let obj2 = s2.activeTool
        obj2.mouseDown(ToolEvent(location: CGPoint(x: 10, y: 10)), s2)
        obj2.mouseDragged(ToolEvent(location: CGPoint(x: 60, y: 10)), s2)
        obj2.mouseDragged(ToolEvent(location: CGPoint(x: 60, y: 60)), s2)
        #expect(obj2.hasPendingState)
        s2.convertMode(to: .grayscale, depth: .eight)
        #expect(!obj2.hasPendingState)
        try await waitForDocumentConversion(s2)
        #expect(s2.document.colorMode == .grayscale)
    }

    @Test func objectSelectionAndSelectSubjectModesAndEdgeSizes() async throws {
        let app = AppModel()

        // 1x1 document Select Subject must not crash or leave foregroundAnalysisInProgress stuck true.
        let tiny = try makeSession(size: IntSize(width: 1, height: 1), app: app)
        tiny.selectSubject()
        await waitUntil { !tiny.foregroundAnalysisInProgress }
        #expect(!tiny.foregroundAnalysisInProgress)

        // CMYK 8-bit Object Selection / Select Subject completes cleanly without crashing.
        let cmyk = try makeSession(mode: .cmyk, depth: .eight, size: IntSize(width: 64, height: 64), app: app)
        cmyk.selectSubject()
        await waitUntil { !cmyk.foregroundAnalysisInProgress }
        #expect(!cmyk.foregroundAnalysisInProgress)

        // Large (> 1024px) 32-bit RGB document exercises `Compositor.foregroundAnalysisImage` preview box shader on .rgba32Float!
        let large32 = try makeSession(mode: .rgb, depth: .thirtyTwo, size: IntSize(width: 1100, height: 1100), app: app)
        large32.statusMessage = nil
        large32.selectSubject()
        await waitUntil { !large32.foregroundAnalysisInProgress }
        #expect(!large32.foregroundAnalysisInProgress)
        let failedMsg = large32.statusMessage ?? ""
        #expect(!failedMsg.contains("failed"), "32-bit >1024px foregroundAnalysisImage failed: \(failedMsg)")
    }
}
