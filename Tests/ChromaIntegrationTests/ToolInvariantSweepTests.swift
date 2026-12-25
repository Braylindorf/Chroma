import ChromaCore
import ChromaRender
import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Foundation
import Testing

/// Cross-tool adversarial invariant sweep driving every `ToolID` through the real `EditorSession`.
///
/// Covers:
/// 1. Every `ToolID` × every target layer/document kind (`SweepTarget`).
/// 2. Every `ToolID` × every gesture (`SweepGesture`), plus ⌘T Free Transform on Move.
/// 3. Every `ToolID` × every mid-gesture interleaving (`SweepInterleaving`), plus worker-brush and
///    special-mode mid-gesture interleavings (lifted selection, paragraph text box resize, 16-bit, mask).
/// 4. Every post-gesture pending state (`PostGesturePendingMode`) × every interleaving.
/// 5. Escape-cancel after mid-gesture interleaving and Quick Selection stale-selection resurrection checks.
/// 6. Indicative main-thread event cost per tool on a 4000×3000 pixel layer (reported only, never fails on timing).
@MainActor
@Suite(.serialized)
struct ToolInvariantSweepTests {

    // MARK: - Parameterized Case Types

    struct TargetCase: Sendable, CustomTestStringConvertible {
        let tool: ToolID
        let target: SweepTarget
        var testDescription: String { "\(tool.rawValue) / \(target.rawValue)" }

        static let all: [TargetCase] = ToolID.built.flatMap { tool in
            SweepTarget.allCases.map { TargetCase(tool: tool, target: $0) }
        }
    }

    struct GestureCase: Sendable, CustomTestStringConvertible {
        let tool: ToolID
        let gesture: SweepGesture
        var testDescription: String { "\(tool.rawValue) / \(gesture.rawValue)" }

        static let all: [GestureCase] = ToolID.built.flatMap { tool in
            SweepGesture.allCases.map { GestureCase(tool: tool, gesture: $0) }
        }
    }

    struct MidGestureCase: Sendable, CustomTestStringConvertible {
        let tool: ToolID
        let interleaving: SweepInterleaving
        var testDescription: String { "\(tool.rawValue) / \(interleaving.rawValue)" }

        static let all: [MidGestureCase] = ToolID.built.flatMap { tool in
            SweepInterleaving.allCases.map { MidGestureCase(tool: tool, interleaving: $0) }
        }
    }

    enum SpecialMidGestureMode: String, CaseIterable, Sendable, CustomTestStringConvertible {
        case workerBrush
        case moveLiftedSelection
        case moveParagraphTextBoxResize
        case brushOnMask
        case gradientSixteenBit

        var testDescription: String { rawValue }
    }

    struct SpecialMidGestureCase: Sendable, CustomTestStringConvertible {
        let mode: SpecialMidGestureMode
        let interleaving: SweepInterleaving
        var testDescription: String { "\(mode.rawValue) / \(interleaving.rawValue)" }

        static let all: [SpecialMidGestureCase] = SpecialMidGestureMode.allCases.flatMap { m in
            SweepInterleaving.allCases.map { SpecialMidGestureCase(mode: m, interleaving: $0) }
        }
    }

    struct PostGestureCase: Sendable, CustomTestStringConvertible {
        let mode: PostGesturePendingMode
        let interleaving: SweepInterleaving
        var testDescription: String { "\(mode.rawValue) / \(interleaving.rawValue)" }

        static let all: [PostGestureCase] = PostGesturePendingMode.allCases.flatMap { mode in
            SweepInterleaving.allCases.map { PostGestureCase(mode: mode, interleaving: $0) }
        }
    }

    struct CancelAfterInterleaveCase: Sendable, CustomTestStringConvertible {
        let tool: ToolID
        let interleaving: SweepInterleaving
        var testDescription: String { "\(tool.rawValue) / \(interleaving.rawValue)" }

        static let all: [CancelAfterInterleaveCase] = [
            .move, .quickSelection, .brush, .gradient, .rectangle,
        ].flatMap { tool in
            [SweepInterleaving.addLayer, .toggleVisibility, .selectAll, .deselect].map {
                CancelAfterInterleaveCase(tool: tool, interleaving: $0)
            }
        }
    }

    // MARK: - 1. Every Tool × Every Target

    @Test(arguments: TargetCase.all)
    func toolAcrossTargets(_ c: TargetCase) {
        let (_, session, _, _) = c.target.makeSession()
        let checker = InvariantChecker(session: session, label: "target:\(c.testDescription)")

        SweepInput.selectTool(c.tool, on: session)
        let tool = session.activeTool
        checker.checkStep("selectTool")

        let p0 = CGPoint(x: 20, y: 20)
        let p1 = CGPoint(x: 32, y: 30)
        let p2 = CGPoint(x: 44, y: 42)
        if (c.tool == .patch || c.tool == .contentAwareMove), session.document.selection == nil {
            // Freehand selection is provisional until these tools drop the patch.
            tool.mouseDown(SweepInput.event(at: CGPoint(x: 16, y: 16), in: session), session)
            tool.mouseDragged(SweepInput.event(at: CGPoint(x: 26, y: 16), in: session), session)
            tool.mouseDragged(SweepInput.event(at: CGPoint(x: 26, y: 26), in: session), session)
            tool.mouseUp(SweepInput.event(at: CGPoint(x: 16, y: 26), in: session), session)
            checker.checkStep("definePatch")
        }
        tool.mouseDown(SweepInput.event(at: p0, in: session), session)
        checker.checkStep("mouseDown", dragTool: tool)
        tool.mouseDragged(SweepInput.event(at: p1, in: session), session)
        checker.checkStep("mouseDragged", dragTool: tool)
        tool.mouseUp(SweepInput.event(at: p2, in: session), session)
        checker.checkStep("mouseUp", dragTool: tool)

        if tool.hasPendingState {
            tool.commitPending(session)
            checker.checkStep("commitPending", dragTool: tool, requireNotPending: true)
        }

        session.setActiveTool(SweepInput.alternateTool(for: c.tool))
        checker.checkStep("deactivate", dragTool: tool, requireNotPending: true)
        checker.checkHistoryCoherence()

        if let reason = Self.knownIssueForTarget(c) {
            withKnownIssue(Comment(rawValue: reason)) {
                checker.assertNoViolations()
            }
        } else {
            checker.assertNoViolations()
        }
    }

    // MARK: - 2. Every Tool × Every Gesture (plus ⌘T Free Transform)

    @Test(arguments: GestureCase.all)
    func toolAcrossGestures(_ c: GestureCase) {
        let (_, session, _, _) = SweepTarget.pixelWithContent.makeSession()
        let checker = InvariantChecker(session: session, label: "gesture:\(c.testDescription)")

        SweepInput.selectTool(c.tool, on: session)
        let tool = session.activeTool

        let p0 = CGPoint(x: 20, y: 20)
        let p1 = CGPoint(x: 34, y: 28)
        let p2 = CGPoint(x: 46, y: 44)

        switch c.gesture {
        case .click:
            tool.mouseDown(SweepInput.event(at: p0, in: session), session)
            checker.checkStep("click.down", dragTool: tool)
            tool.mouseUp(SweepInput.event(at: p0, in: session), session)
            checker.checkStep("click.up", dragTool: tool)
            if tool.hasPendingState {
                tool.cancelPending(session)
                checker.checkStep("click.cleanupCancel", dragTool: tool, requireNotPending: true)
            }

        case .drag:
            tool.mouseDown(SweepInput.event(at: p0, in: session), session)
            tool.mouseDragged(SweepInput.event(at: p1, in: session), session)
            tool.mouseDragged(SweepInput.event(at: p2, in: session), session)
            tool.mouseUp(SweepInput.event(at: p2, in: session), session)
            checker.checkStep("drag.up", dragTool: tool)
            if tool.hasPendingState {
                tool.commitPending(session)
                checker.checkStep("drag.commitPending", dragTool: tool, requireNotPending: true)
            }

        case .dragShift:
            let mods: ToolModifiers = [.shift]
            tool.mouseDown(SweepInput.event(at: p0, in: session, modifiers: mods), session)
            tool.mouseDragged(SweepInput.event(at: p1, in: session, modifiers: mods), session)
            tool.mouseUp(SweepInput.event(at: p2, in: session, modifiers: mods), session)
            checker.checkStep("dragShift.up", dragTool: tool)
            if tool.hasPendingState {
                tool.commitPending(session)
                checker.checkStep("dragShift.commitPending", dragTool: tool, requireNotPending: true)
            }

        case .dragOption:
            let mods: ToolModifiers = [.option]
            tool.mouseDown(SweepInput.event(at: p0, in: session, modifiers: mods), session)
            tool.mouseDragged(SweepInput.event(at: p1, in: session, modifiers: mods), session)
            tool.mouseUp(SweepInput.event(at: p2, in: session, modifiers: mods), session)
            checker.checkStep("dragOption.up", dragTool: tool)
            if tool.hasPendingState {
                tool.commitPending(session)
                checker.checkStep("dragOption.commitPending", dragTool: tool, requireNotPending: true)
            }

        case .doubleClick:
            tool.mouseDown(SweepInput.event(at: p0, in: session, clickCount: 1), session)
            tool.mouseUp(SweepInput.event(at: p0, in: session, clickCount: 1), session)
            tool.mouseDown(SweepInput.event(at: p1, in: session, clickCount: 1), session)
            tool.mouseUp(SweepInput.event(at: p1, in: session, clickCount: 1), session)
            tool.mouseDown(SweepInput.event(at: p2, in: session, clickCount: 2), session)
            tool.mouseUp(SweepInput.event(at: p2, in: session, clickCount: 2), session)
            checker.checkStep("doubleClick.up", dragTool: tool)
            if tool.hasPendingState {
                tool.commitPending(session)
                checker.checkStep("doubleClick.commitPending", dragTool: tool, requireNotPending: true)
            }

        case .returnKey:
            tool.mouseDown(SweepInput.event(at: p0, in: session), session)
            tool.mouseDragged(SweepInput.event(at: p1, in: session), session)
            SweepInput.sendKey(.return, to: tool, session: session)
            checker.checkStep("returnKey", dragTool: tool, requireNotPending: true)
            tool.mouseUp(SweepInput.event(at: p2, in: session), session)
            checker.checkStep("returnKey.stragglerUp", dragTool: tool)
            if tool.hasPendingState {
                tool.commitPending(session)
                checker.checkStep("returnKey.cleanup", dragTool: tool, requireNotPending: true)
            }

        case .escapeKey:
            tool.mouseDown(SweepInput.event(at: p0, in: session), session)
            tool.mouseDragged(SweepInput.event(at: p1, in: session), session)
            SweepInput.sendKey(.escape, to: tool, session: session)
            checker.checkStep("escapeKey", dragTool: tool, requireNotPending: true)
            tool.mouseDragged(SweepInput.event(at: p2, in: session), session)
            tool.mouseUp(SweepInput.event(at: p2, in: session), session)
            checker.checkStep("escapeKey.stragglerUp", dragTool: tool, requireNotPending: true)
        }

        checker.checkHistoryCoherence()

        if let reason = Self.knownIssueForGesture(c) {
            withKnownIssue(Comment(rawValue: reason)) {
                checker.assertNoViolations()
            }
        } else {
            checker.assertNoViolations()
        }
    }

    @Test(arguments: SweepTarget.allCases)
    func moveFreeTransformAcrossTargets(_ target: SweepTarget) {
        let (_, session, _, _) = target.makeSession()
        let checker = InvariantChecker(session: session, label: "freeTransform:\(target.rawValue)")

        SelectionTools.beginFreeTransform(session)
        let move = session.activeTool
        checker.checkStep("beginFreeTransform", dragTool: move)

        if move.hasPendingState {
            // Drag bottom-right corner handle (50, 50) outward to (58, 58), then commit with Return.
            let handle = CGPoint(x: 50, y: 50)
            let dest = CGPoint(x: 58, y: 58)
            move.mouseDown(SweepInput.event(at: handle, in: session), session)
            move.mouseDragged(SweepInput.event(at: dest, in: session), session)
            move.mouseUp(SweepInput.event(at: dest, in: session), session)
            checker.checkStep("freeTransform.dragged", dragTool: move)
            SweepInput.sendKey(.return, to: move, session: session)
            checker.checkStep("freeTransform.return", dragTool: move, requireNotPending: true)
        }

        checker.checkHistoryCoherence()
        checker.assertNoViolations()
    }

    // MARK: - 3. Mid-Gesture Interleavings: Every Tool × Every Interleaving

    @Test(arguments: MidGestureCase.all)
    func midGestureInterleaving(_ c: MidGestureCase) {
        let (_, session, _, bgID) = SweepTarget.pixelWithContent.makeSession()
        let checker = InvariantChecker(session: session, label: "mid:\(c.testDescription)")
        checker.preparePreconditions(for: c.interleaving)

        let startedWithLiftedSelection = (c.tool == .move && session.document.selection != nil)
        let allowSelectionMutation = c.tool.modifiesSelection || startedWithLiftedSelection
        let allowGuideMutation = (c.tool == .crop)
        let allowActiveLayerMutation = (c.tool == .text)

        SweepInput.selectTool(c.tool, on: session)
        let dragTool = session.activeTool

        let p0 = CGPoint(x: 20, y: 20)
        let p1 = CGPoint(x: 32, y: 28)
        let p2 = CGPoint(x: 44, y: 38)
        let p3 = CGPoint(x: 48, y: 44)

        dragTool.mouseDown(SweepInput.event(at: p0, in: session), session)
        dragTool.mouseDragged(SweepInput.event(at: p1, in: session), session)
        checker.checkStep("beforeInterleaving", dragTool: dragTool)

        checker.perform(c.interleaving, secondaryLayerID: bgID, currentToolID: c.tool)
        let mustBeIdleNow = (c.interleaving == .switchTool || c.interleaving == .undo)
        checker.checkStep("afterInterleaving",
                          dragTool: dragTool,
                          requireNotPending: mustBeIdleNow,
                          allowSelectionMutation: allowSelectionMutation,
                          allowGuideMutation: allowGuideMutation,
                          allowActiveLayerMutation: allowActiveLayerMutation)

        // Continue gesture after interleaving (matches CanvasNSView sending remaining events to dragTool).
        dragTool.mouseDragged(SweepInput.event(at: p2, in: session), session)
        checker.checkStep("continuedDrag",
                          dragTool: dragTool,
                          allowSelectionMutation: allowSelectionMutation,
                          allowGuideMutation: allowGuideMutation,
                          allowActiveLayerMutation: allowActiveLayerMutation)
        dragTool.mouseUp(SweepInput.event(at: p3, in: session), session)
        checker.checkStep("mouseUp",
                          dragTool: dragTool,
                          allowSelectionMutation: allowSelectionMutation,
                          allowGuideMutation: allowGuideMutation,
                          allowActiveLayerMutation: allowActiveLayerMutation)

        if dragTool.hasPendingState {
            dragTool.commitPending(session)
            checker.checkStep("commitDragTool",
                              dragTool: dragTool,
                              requireNotPending: true,
                              allowSelectionMutation: allowSelectionMutation,
                              allowGuideMutation: allowGuideMutation,
                              allowActiveLayerMutation: allowActiveLayerMutation)
        }
        if session.activeTool.hasPendingState {
            session.activeTool.commitPending(session)
            checker.checkStep("commitActiveTool",
                              dragTool: dragTool,
                              requireNotPending: true,
                              allowSelectionMutation: allowSelectionMutation,
                              allowGuideMutation: allowGuideMutation,
                              allowActiveLayerMutation: allowActiveLayerMutation)
        }

        checker.checkHistoryCoherence()

        if let reason = Self.knownIssueForMidGesture(c) {
            withKnownIssue(Comment(rawValue: reason)) {
                checker.assertNoViolations()
            }
        } else {
            checker.assertNoViolations()
        }
    }

    // MARK: - 3b. Special Mid-Gesture Modes (Worker Brush, Lifted Selection Move, TextBoxResize, 16-bit, Mask)

    @Test(arguments: SpecialMidGestureCase.all)
    func specialMidGestureInterleaving(_ c: SpecialMidGestureCase) {
        let target: SweepTarget = switch c.mode {
        case .workerBrush: .pixelWithContent
        case .moveLiftedSelection: .activeSelection
        case .moveParagraphTextBoxResize: .textLayer
        case .brushOnMask: .layerMaskTarget
        case .gradientSixteenBit: .sixteenBitDocument
        }
        let (_, session, _, bgID) = target.makeSession()
        let checker = InvariantChecker(session: session, label: "specialMid:\(c.testDescription)")
        checker.preparePreconditions(for: c.interleaving)

        let toolID: ToolID
        let p0: CGPoint
        let p1: CGPoint
        let p2: CGPoint
        let allowSelectionMutation: Bool
        switch c.mode {
        case .workerBrush:
            toolID = .brush
            session.app.toolOptions.paint.brush.diameter = 220 // forces BrushWorker path
            p0 = CGPoint(x: 20, y: 20); p1 = CGPoint(x: 34, y: 30); p2 = CGPoint(x: 46, y: 42)
            allowSelectionMutation = false
        case .moveLiftedSelection:
            toolID = .move
            p0 = CGPoint(x: 30, y: 30); p1 = CGPoint(x: 38, y: 36); p2 = CGPoint(x: 44, y: 42)
            allowSelectionMutation = true
        case .moveParagraphTextBoxResize:
            toolID = .move
            session.app.toolOptions.selection.showTransformControls = true
            // Paragraph text box is origin (12, 16), size (40, 28) -> bottom-right handle at (52, 44).
            p0 = CGPoint(x: 52, y: 44); p1 = CGPoint(x: 56, y: 48); p2 = CGPoint(x: 60, y: 52)
            allowSelectionMutation = false
        case .brushOnMask:
            toolID = .brush
            p0 = CGPoint(x: 20, y: 20); p1 = CGPoint(x: 34, y: 30); p2 = CGPoint(x: 46, y: 42)
            allowSelectionMutation = false
        case .gradientSixteenBit:
            toolID = .gradient
            p0 = CGPoint(x: 16, y: 16); p1 = CGPoint(x: 36, y: 36); p2 = CGPoint(x: 48, y: 48)
            allowSelectionMutation = false
        }

        SweepInput.selectTool(toolID, on: session)
        let dragTool = session.activeTool

        dragTool.mouseDown(SweepInput.event(at: p0, in: session), session)
        dragTool.mouseDragged(SweepInput.event(at: p1, in: session), session)
        checker.checkStep("beforeInterleaving", dragTool: dragTool)

        checker.perform(c.interleaving, secondaryLayerID: bgID, currentToolID: toolID)
        let mustBeIdleNow = (c.interleaving == .switchTool || c.interleaving == .undo)
        checker.checkStep("afterInterleaving",
                          dragTool: dragTool,
                          requireNotPending: mustBeIdleNow,
                          allowSelectionMutation: allowSelectionMutation)

        dragTool.mouseDragged(SweepInput.event(at: p2, in: session), session)
        checker.checkStep("continuedDrag", dragTool: dragTool, allowSelectionMutation: allowSelectionMutation)
        dragTool.mouseUp(SweepInput.event(at: p2, in: session), session)
        checker.checkStep("mouseUp", dragTool: dragTool, allowSelectionMutation: allowSelectionMutation)

        if dragTool.hasPendingState {
            dragTool.commitPending(session)
            checker.checkStep("commitDragTool", dragTool: dragTool, requireNotPending: true, allowSelectionMutation: allowSelectionMutation)
        }
        if session.activeTool.hasPendingState {
            session.activeTool.commitPending(session)
            checker.checkStep("commitActiveTool", dragTool: dragTool, requireNotPending: true, allowSelectionMutation: allowSelectionMutation)
        }

        checker.checkHistoryCoherence()

        if let reason = Self.knownIssueForSpecialMidGesture(c) {
            withKnownIssue(Comment(rawValue: reason)) {
                checker.assertNoViolations()
            }
        } else {
            checker.assertNoViolations()
        }
    }

    // MARK: - 4. Post-Gesture Pending-State Interleavings

    @Test(arguments: PostGestureCase.all)
    func postGesturePendingInterleaving(_ c: PostGestureCase) {
        let target: SweepTarget = switch c.mode {
        case .moveFreeTransformLiftedSelection: .activeSelection
        case .moveFreeTransformTextLayer: .textLayer
        case .moveFreeTransformShapeLayer: .shapeLayer
        default: .pixelWithContent
        }
        let (_, session, _, bgID) = target.makeSession()
        let checker = InvariantChecker(session: session, label: "pending:\(c.testDescription)")
        checker.preparePreconditions(for: c.interleaving)

        let startedWithLiftedSelection = (c.mode == .moveFreeTransformLiftedSelection)
            || ((c.mode == .moveFreeTransform || c.mode == .moveFreeTransformAfterDrag) && session.document.selection != nil)
        let allowSelectionMutation = c.mode.toolID.modifiesSelection || startedWithLiftedSelection
        let allowGuideMutation = (c.mode == .cropPending)

        switch c.mode {
        case .moveFreeTransform, .moveFreeTransformLiftedSelection,
             .moveFreeTransformTextLayer, .moveFreeTransformShapeLayer:
            SelectionTools.beginFreeTransform(session)

        case .moveFreeTransformAfterDrag:
            SelectionTools.beginFreeTransform(session)
            let move = session.activeTool
            // Drag bottom-right corner handle of the 36×36 box at (14,14) -> (50,50) to (56,56).
            move.mouseDown(SweepInput.event(at: CGPoint(x: 50, y: 50), in: session), session)
            move.mouseDragged(SweepInput.event(at: CGPoint(x: 56, y: 56), in: session), session)
            move.mouseUp(SweepInput.event(at: CGPoint(x: 56, y: 56), in: session), session)

        case .cropPending:
            SweepInput.selectTool(.crop, on: session)
            let crop = session.activeTool
            crop.mouseDown(SweepInput.event(at: CGPoint(x: 64, y: 64), in: session), session)
            crop.mouseDragged(SweepInput.event(at: CGPoint(x: 50, y: 50), in: session), session)
            crop.mouseUp(SweepInput.event(at: CGPoint(x: 50, y: 50), in: session), session)

        case .polygonalLassoPending:
            SweepInput.selectTool(.polygonalLasso, on: session)
            let lasso = session.activeTool
            lasso.mouseDown(SweepInput.event(at: CGPoint(x: 16, y: 16), in: session), session)
            lasso.mouseUp(SweepInput.event(at: CGPoint(x: 16, y: 16), in: session), session)
            lasso.mouseDown(SweepInput.event(at: CGPoint(x: 46, y: 16), in: session), session)
            lasso.mouseUp(SweepInput.event(at: CGPoint(x: 46, y: 16), in: session), session)

        case .lassoOptionPolygonPending:
            SweepInput.selectTool(.lasso, on: session)
            let lasso = session.activeTool
            lasso.mouseDown(SweepInput.event(at: CGPoint(x: 16, y: 16), in: session), session)
            lasso.mouseDragged(SweepInput.event(at: CGPoint(x: 46, y: 16), in: session, modifiers: [.option]), session)
            lasso.mouseUp(SweepInput.event(at: CGPoint(x: 46, y: 16), in: session, modifiers: [.option]), session)
        }

        let originalTool = session.activeTool
        #expect(originalTool.hasPendingState, "\(c.mode) should be pending before interleaving")
        checker.checkStep("enteredPending", dragTool: originalTool)

        // Adversarial interleaving while pending!
        checker.perform(c.interleaving, secondaryLayerID: bgID, currentToolID: c.mode.toolID)
        let mustBeIdleNow = (c.interleaving == .switchTool || c.interleaving == .undo)
        checker.checkStep("afterInterleaving",
                          dragTool: originalTool,
                          requireNotPending: mustBeIdleNow,
                          allowSelectionMutation: allowSelectionMutation,
                          allowGuideMutation: allowGuideMutation)

        // Send more mouse events after the interleaving (exact owner repro: delete layer -> drag!).
        let activeAfter = session.activeTool
        // A Move drag over an active selection (e.g. after Select All committed the transform) lifts the
        // selected pixels and carries the selection outline with them: legitimate.
        let postAllowsSelection = allowSelectionMutation || (activeAfter.id == .move && session.document.selection != nil)
        let dragFrom = CGPoint(x: 32, y: 32)
        let dragTo = CGPoint(x: 44, y: 42)
        activeAfter.mouseDown(SweepInput.event(at: dragFrom, in: session), session)
        checker.checkStep("postInterleave.mouseDown",
                          dragTool: activeAfter,
                          allowSelectionMutation: postAllowsSelection,
                          allowGuideMutation: allowGuideMutation)
        activeAfter.mouseDragged(SweepInput.event(at: dragTo, in: session), session)
        checker.checkStep("postInterleave.mouseDragged",
                          dragTool: activeAfter,
                          allowSelectionMutation: postAllowsSelection,
                          allowGuideMutation: allowGuideMutation)
        activeAfter.mouseUp(SweepInput.event(at: dragTo, in: session), session)
        checker.checkStep("postInterleave.mouseUp",
                          dragTool: activeAfter,
                          allowSelectionMutation: postAllowsSelection,
                          allowGuideMutation: allowGuideMutation)

        if activeAfter.hasPendingState {
            activeAfter.commitPending(session)
            checker.checkStep("postInterleave.commit",
                              dragTool: activeAfter,
                              requireNotPending: true,
                              allowSelectionMutation: postAllowsSelection,
                              allowGuideMutation: allowGuideMutation)
        }
        if originalTool !== activeAfter, originalTool.hasPendingState {
            originalTool.commitPending(session)
            checker.checkStep("postInterleave.commitOriginal",
                              dragTool: originalTool,
                              requireNotPending: true,
                              allowSelectionMutation: postAllowsSelection,
                              allowGuideMutation: allowGuideMutation)
        }

        checker.checkHistoryCoherence()

        if let reason = Self.knownIssueForPostGesture(c) {
            withKnownIssue(Comment(rawValue: reason)) {
                checker.assertNoViolations()
            }
        } else {
            checker.assertNoViolations()
        }
    }

    // MARK: - 5. Escape-Cancel After Mid-Gesture Interleaving & Quick Selection Stale Base

    /// A command run mid-gesture first commits the tool's in-progress edit as its own step (see
    /// `EditorSession.endPendingToolEdits`). Afterwards nothing is pending, Escape changes nothing, and undo walks
    /// back through the command and the tool edit to exactly the pre-gesture document: no edit leaks past history.
    @Test(arguments: CancelAfterInterleaveCase.all)
    func midGestureInterleavingCommitsToolEditAsItsOwnStep(_ c: CancelAfterInterleaveCase) {
        let (_, session, _, bgID) = SweepTarget.pixelWithContent.makeSession()
        let checker = InvariantChecker(session: session, label: "midCommit:\(c.testDescription)")
        checker.preparePreconditions(for: c.interleaving)
        let startIndex = session.history.currentIndex
        let beforeDoc = session.document

        SweepInput.selectTool(c.tool, on: session)
        let tool = session.activeTool
        tool.mouseDown(SweepInput.event(at: CGPoint(x: 20, y: 20), in: session), session)
        tool.mouseDragged(SweepInput.event(at: CGPoint(x: 42, y: 40), in: session), session)

        checker.perform(c.interleaving, secondaryLayerID: bgID, currentToolID: c.tool)
        let afterCommand = session.document
        SweepInput.sendKey(.escape, to: tool, session: session)
        checker.checkStep("afterEscape", dragTool: tool, requireNotPending: true)
        if let diff = DocumentComparison.diff(afterCommand, session.document, ignoreLayerSelection: true) {
            Issue.record("[\(c.testDescription)] Escape after the command changed committed work: \(diff)")
        }
        checker.checkHistoryCoherence()
        checker.assertNoViolations()

        while session.history.currentIndex > startIndex { session.undo() }
        if let diff = DocumentComparison.diff(beforeDoc, session.document, ignoreLayerSelection: true) {
            Issue.record("[\(c.testDescription)] undo back to the pre-gesture step left a difference: \(diff)")
        }
        #expect(session.document.selection?.mask == beforeDoc.selection?.mask,
                "[\(c.testDescription)] undo restores the pre-gesture selection")
    }

    @Test func quickSelectionDeselectMidGestureDoesNotResurrectOldSelection() {
        let (_, session, _, _) = SweepTarget.pixelWithContent.makeSession()
        // Seed a selection far from where Quick Selection will drag: top-left corner (0..8, 0..8).
        let oldSel = Selection(rect: IntRect(x: 0, y: 0, width: 8, height: 8), canvas: session.document.size)
        session.setSelection(oldSel, name: "Seed Far Selection")

        SweepInput.selectTool(.quickSelection, on: session)
        let qs = session.activeTool
        // Start dragging inside the inner orange square (24..40, 24..40).
        qs.mouseDown(SweepInput.event(at: CGPoint(x: 30, y: 30), in: session), session)
        // Deselect mid-gesture!
        session.deselect()
        #expect(session.document.selection == nil)
        // Continue dragging across the color boundary into the green border (18, 18) so `expanded == true`.
        qs.mouseDragged(SweepInput.event(at: CGPoint(x: 18, y: 18), in: session), session)
        qs.mouseUp(SweepInput.event(at: CGPoint(x: 18, y: 18), in: session), session)

        // Regression: Deselect is a command, so it first commits the in-progress Quick Selection stroke; the
        // stroke can't later re-combine against its stale `base` selection and resurrect deselected pixels.
        #expect((session.document.selection?.coverage(2, 2) ?? 0) == 0,
                "QuickSelection resurrected deselected pixel (2,2) from stale Stroke.base snapshot")
    }

    // MARK: - 6. Large-Canvas (4000×3000) Main-Thread Cost Sweep (Report Only)

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CHROMA_TORTURE_TIMING"] != nil))
    func mainThreadEventCostOn4000x3000() {
        let size = IntSize(width: 4000, height: 3000)
        var baseDoc = Document(size: size, resolution: 72, colorProfile: .sRGB, pixelFormat: .rgba8, background: .white)
        var patch = PixelBuffer(width: 1200, height: 900, fill: RGBA(r: 0.25, g: 0.55, b: 0.75, a: 1))
        // Paint a bounded 120×120 contrasting island around the click/drag region so flood-fill tools
        // exercise a realistic local region on the 4000×3000 canvas without stalling debug runs.
        let island = RGBA(r: 0.9, g: 0.3, b: 0.15, a: 1).premultiplied
        for y in 290..<410 {
            for x in 340..<460 {
                patch.setPixel(x, y, island)
            }
        }
        let layer = Layer.pixels("Large Content", buffer: patch, at: IntPoint(x: 1400, y: 1050), format: .rgba8)
        baseDoc.insert(layer, above: baseDoc.activeLayerID)
        baseDoc.setActiveLayer(layer.id)

        let clock = ContinuousClock()
        let budgetMs = 5.0
        var rows: [(tool: String, downMs: Double, dragMaxMs: Double, upMs: Double, overBudget: Bool)] = []

        func elapsedMs(_ duration: Duration) -> Double {
            let c = duration.components
            return Double(c.seconds) * 1000 + Double(c.attoseconds) / 1e15
        }

        for toolID in ToolID.built {
            let app = AppModel()
            app.openWindow = nil
            app.foregroundColor = RGBA(r: 0.9, g: 0.1, b: 0.2, a: 1)
            app.toolOptions = ToolOptions()
            let session = EditorSession(document: baseDoc, name: "Timing-\(toolID.rawValue)", app: app)
            session.viewSize = CGSize(width: 1200, height: 900)
            session.viewport = .fit(size, in: session.viewSize)

            SweepInput.selectTool(toolID, on: session)
            let tool = session.activeTool

            let start = CGPoint(x: 1780, y: 1380)
            let downTime = clock.measure {
                tool.mouseDown(SweepInput.event(at: start, in: session), session)
            }
            var dragMax = 0.0
            for step in 1...4 {
                let p = CGPoint(x: 1780 + Double(step) * 10, y: 1380 + Double(step) * 8)
                let dt = clock.measure {
                    tool.mouseDragged(SweepInput.event(at: p, in: session), session)
                }
                dragMax = max(dragMax, elapsedMs(dt))
            }
            let end = CGPoint(x: 1820, y: 1412)
            let upTime = clock.measure {
                tool.mouseUp(SweepInput.event(at: end, in: session), session)
            }
            if tool.hasPendingState {
                tool.cancelPending(session)
            }

            let dMs = elapsedMs(downTime)
            let uMs = elapsedMs(upTime)
            let worst = max(dMs, dragMax, uMs)
            rows.append((toolID.rawValue, dMs, dragMax, uMs, worst > budgetMs))
        }

        // Also time Move Free Transform (⌘T) drag on 4000×3000.
        do {
            let app = AppModel()
            app.openWindow = nil
            let session = EditorSession(document: baseDoc, name: "Timing-freeTransform", app: app)
            session.viewSize = CGSize(width: 1200, height: 900)
            session.viewport = .fit(size, in: session.viewSize)
            let beginTime = clock.measure { SelectionTools.beginFreeTransform(session) }
            let move = session.activeTool
            let downTime = clock.measure {
                move.mouseDown(SweepInput.event(at: CGPoint(x: 2600, y: 1950), in: session), session)
            }
            var dragMax = 0.0
            for step in 1...3 {
                let p = CGPoint(x: 2600 + Double(step) * 20, y: 1950 + Double(step) * 15)
                let dt = clock.measure { move.mouseDragged(SweepInput.event(at: p, in: session), session) }
                dragMax = max(dragMax, elapsedMs(dt))
            }
            let upTime = clock.measure {
                move.mouseUp(SweepInput.event(at: CGPoint(x: 2660, y: 1995), in: session), session)
            }
            move.cancelPending(session)
            let dMs = max(elapsedMs(beginTime), elapsedMs(downTime))
            let uMs = elapsedMs(upTime)
            rows.append(("move(freeTransform)", dMs, dragMax, uMs, max(dMs, dragMax, uMs) > budgetMs))
        }

        // Report timings only (indicative; never fail or mark known issues on wall-clock timing).
        var lines = ["[4000x3000 Main-Thread Event Timings (indicative budget ~\(budgetMs) ms, debug build)]"]
        for row in rows {
            let flag = row.overBudget ? "  <-- OVER BUDGET" : ""
            lines.append(String(format: "  %-22s down=%7.2f ms  dragMax=%7.2f ms  up=%7.2f ms%@",
                                (row.tool as NSString).utf8String!, row.downMs, row.dragMaxMs, row.upMs, flag))
        }
        print(lines.joined(separator: "\n"))
        #expect(rows.count == ToolID.built.count + 1)
    }

    // MARK: - Known Issues Catalog (Remove Entries as Fixes Land)

    private static func knownIssueForTarget(_ c: TargetCase) -> String? {
        nil
    }


    private static func knownIssueForGesture(_ c: GestureCase) -> String? {
        nil
    }


    private static func knownIssueForMidGesture(_ c: MidGestureCase) -> String? {
        nil
    }


    private static func knownIssueForSpecialMidGesture(_ c: SpecialMidGestureCase) -> String? {
        nil
    }


    private static func knownIssueForPostGesture(_ c: PostGestureCase) -> String? {
        nil
    }


}
