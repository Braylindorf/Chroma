import ChromaCore
import ChromaRender
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Foundation
import simd
import Testing

/// Tool torture: every tool (`TortureTool.all`, one row per `ToolID` plus Free Transform) through the real
/// `EditorSession`, routed like the canvas routes input.
///
/// - `layerKinds`: one gesture per tool on every kind of active layer (pixel, empty, text, shape, group,
///   masked, painting the mask, each lock, hidden, Background, adjustment), with and without a selection,
///   8- and 16-bit. Checks that the tool settles (nothing pending, document committed, history consistent,
///   no stale handles), adds at most one history step (exactly the expected count on a plain pixel layer),
///   leaves other layers alone, and respects locks, hidden layers, non-pixel layers, masks and the selection.
/// - `interleavings`: real commands (delete, add, undo/redo/history, tool and layer switches, properties,
///   filters, Image ▸ operations, copy/paste, selection, Escape, Return) run mid-gesture and, for tools that
///   keep pending state after mouse-up, while it is pending. Checks that no command's effect is undone by the
///   tool finishing, and the settle invariants above.
///
/// Failing cases are listed in `TortureKnownIssues` and recorded with `withKnownIssue`, so the suite stays
/// green; a fix makes its entry fail as "known issue was not recorded" until the entry is removed.
/// `CHROMA_TORTURE_DUMP=<path-prefix>` writes every violation (known or not) to `<prefix>.<test>-<tool>.tsv`;
/// `CHROMA_TORTURE_PROFILE=1` prints each case's debug wall time to stderr.
@MainActor
@Suite(.serialized) struct ToolTortureTests {
    // MARK: Layer kinds

    @Test(arguments: TortureTool.all) func layerKinds(_ tool: TortureTool) {
        for format in [PixelFormat.rgba8, .rgba16f] {
            for kind in TortureKind.allCases where format == .rgba8 || TortureKind.deepKinds.contains(kind) {
                for selection in [false, true] where !selection || TortureKind.selectionKinds.contains(kind) {
                    let scenario = "kind:\(kind.rawValue)\(selection ? "+sel" : "")\(format == .rgba16f ? "@16" : "")"
                    let t0 = ContinuousClock.now
                    TortureReport.record(tool, scenario, Self.layerKindCase(tool, kind, format: format, selection: selection))
                    TortureReport.profile("\(tool.name) \(scenario)", since: t0)
                }
            }
        }
        TortureReport.flush("layerKinds-\(tool.name)")
    }

    static func layerKindCase(_ tool: TortureTool, _ kind: TortureKind, format: PixelFormat, selection: Bool) -> [String] {
        let doc = TortureFixture.document(kind, format: format, selection: selection)
        let run = TortureRun(doc, tool: tool, paintTarget: kind == .maskTarget ? .mask : .pixels)
        let s = run.s
        guard let targetID = doc.activeLayerID else { return ["fixture has no active layer"] }
        let descendants = Set(doc.layer(targetID)?.children?.map(\.id) ?? [])
        let before = DocPrint(s.document)
        let beforePixels = Self.targetPixels(s.document, targetID)
        let count = s.history.entries.count

        run.begin()
        run.runGesture(tool.gesture(s))
        run.canvas.syncTextEditor()
        run.finish()
        run.checkSettled("after gesture")

        let after = DocPrint(s.document)
        let steps = s.history.entries.count - count
        if steps > 1 { run.fail("\(steps) history steps for one gesture") }
        if kind == .pixel, !selection, steps != tool.steps { run.fail("expected \(tool.steps) history step(s), got \(steps)") }

        // Other layers are untouched (Crop changes the whole canvas).
        if tool.category != .crop {
            for l in before.layers where l.id != targetID && !descendants.contains(l.id) {
                if let a = after.layer(l.id), a != l { run.fail("\(tool.name) changed another layer, \(l.name)") }
            }
        }
        guard let tb = before.layer(targetID) else { return run.violations }
        guard let ta = after.layer(targetID) else {
            run.fail("the active layer disappeared")
            return run.violations
        }
        let cat = tool.category
        let paints = cat == .paint || cat == .fillAll
        let moves = cat == .move || cat == .transform
        if tool.editsPixels {
            let subtree = [targetID] + descendants
            let subtreeChanged = subtree.contains { before.layer($0) != after.layer($0) }
            switch kind {
            case .hidden:
                if subtreeChanged { run.fail("edited a hidden layer (\(before.diff(after)))") }
            case .lockAll:
                if subtreeChanged { run.fail("edited a fully locked layer (\(before.diff(after)))") }
            case .lockPixels:
                if ta.pixels != tb.pixels { run.fail("changed the pixels of a pixel-locked layer") }
            case .lockPosition, .background:
                if moves, ta.bounds != tb.bounds { run.fail("moved a position-locked layer (\(String(describing: tb.bounds)) → \(String(describing: ta.bounds)))") }
            case .lockTransparency:
                if paints, LayerPrint.alphaPrint(doc.layer(targetID)) != LayerPrint.alphaPrint(s.document.layer(targetID)) {
                    run.fail("changed the alpha of a transparency-locked layer")
                }
            case .text, .shape:
                if paints, ta != tb { run.fail("a paint tool changed a \(kind.rawValue) layer (\(before.diff(after)))") }
            case .group, .adjustment:
                if paints, subtreeChanged { run.fail("a paint tool changed a \(kind.rawValue) layer (\(before.diff(after)))") }
            case .masked:
                if paints, ta.mask != tb.mask { run.fail("painting pixels changed the layer mask") }
            case .maskTarget:
                if paints, ta.pixels != tb.pixels { run.fail("painting the mask changed the layer's pixels") }
            case .pixel, .empty:
                break
            }
            // Paint stays inside the selection.
            if selection, paints, let pb = beforePixels, let pa = Self.targetPixels(s.document, targetID),
               let sel = doc.selection, let outside = Self.firstChangeOutside(sel, pb, pa) {
                run.fail("painted outside the selection at \(outside)")
            }
        }
        run.checkHistoryRoundTrip(toolSteps: steps)
        return run.violations
    }

    /// The target layer's raster over the whole canvas (nil for layers without pixels).
    static func targetPixels(_ d: Document, _ id: LayerID) -> PixelBuffer? {
        d.layer(id)?.raster?.read(documentRect: d.bounds)
    }

    static func firstChangeOutside(_ sel: Selection, _ a: PixelBuffer, _ b: PixelBuffer) -> IntPoint? {
        guard a.size == b.size else { return nil }
        for y in 0..<a.height {
            for x in 0..<a.width where sel.coverage(x, y) == 0 && a.pixel(x, y) != b.pixel(x, y) {
                return IntPoint(x: x, y: y)
            }
        }
        return nil
    }

    // MARK: Interleavings

    @Test(arguments: TortureTool.all) func interleavings(_ tool: TortureTool) {
        let phases: [TorturePhase] = Interleaving.keepsPendingState(tool) ? [.mid, .pending] : [.mid]
        for op in TortureOp.allCases {
            for phase in phases {
                let t0 = ContinuousClock.now
                guard let violations = Interleaving(tool, op, phase).execute() else { continue }
                TortureReport.profile("\(tool.name) \(phase.rawValue):\(op.rawValue)", since: t0)
                TortureReport.record(tool, "\(phase.rawValue):\(op.rawValue)", violations)
            }
        }
        TortureReport.flush("interleavings-\(tool.name)")
    }
}

// MARK: - Interleaving cases

enum TorturePhase: String, CaseIterable, Sendable {
    /// Between drags (between mouse-down and mouse-up for clicks; between clicks for Polygonal Lasso).
    case mid
    /// After mouse-up, while the tool still holds pending state (transform, crop box, polygon, text editor).
    case pending
}

/// Commands a user can run while a tool is mid-gesture or pending.
enum TortureOp: String, CaseIterable, Sendable {
    case deleteActive, deleteOther, addLayer
    case undo, redo, historyJump
    case switchTool, switchLayer
    case hide, lock, opacity
    case filter, adjustment
    case imageCrop, canvasSize, rotate
    /// The Properties panel's Canvas W/H (centered Canvas Size, Background extended with its fill).
    case propertiesCanvas
    case copyPaste, selectAll, deselect
    case escape, returnKey
}

/// One tool × command × phase case on the standard pixel fixture, with a "Marker" layer added as the last
/// history step before the gesture (so undo and history jumps have something to remove).
@MainActor
final class Interleaving {
    let tool: TortureTool
    let op: TortureOp
    let phase: TorturePhase
    let run: TortureRun
    let target: LayerID
    let other: LayerID
    let marker: LayerID
    private var s: EditorSession { run.s }
    /// The tool had already recorded its step when the command ran.
    private var toolCommittedBeforeOp = false

    init(_ tool: TortureTool, _ op: TortureOp, _ phase: TorturePhase) {
        self.tool = tool; self.op = op; self.phase = phase
        let doc = TortureFixture.document(.pixel, format: .rgba8, selection: op == .deselect)
        run = TortureRun(doc, tool: tool)
        target = doc.activeLayerID ?? LayerID()
        other = doc.layers[1].id
        let m = TortureFixture.marker
        marker = m.id
        let other = other
        run.s.perform("Marker") { $0.insert(m, below: other) }
        if op == .redo { run.s.undo() }
    }

    /// Tools whose result can still be publishing after mouse-up (deferred paint).
    static let publishesInBackground: Set<ToolID> = [.brush, .pencil, .eraser, .cloneStamp, .spotHealing, .gradient,
                                                     .paintBucket, .blur, .sharpen, .smudge, .dodge, .burn, .sponge]

    /// Tools whose released edit commits before Redo if its result is ready by then, and is cancelled otherwise.
    static let commitsWhenReady: Set<ToolID> = [.healingBrush, .patternStamp, .colorReplacement, .backgroundEraser, .redEye, .magicEraser,
                                                .remove, .patch, .contentAwareMove]

    /// History names a tool records for its own gesture ("Brush Tool", "Rectangle Tool", "Type Layer"…).
    static func isToolStep(_ name: String, of tool: TortureTool) -> Bool {
        let base = tool.id.displayName
        if name == base || name == "\(base) Tool" { return true }
        switch tool.id {
        case .text: return name.hasSuffix("Type Layer")
        case .rectangle, .ellipse, .polygon, .line: return name.hasSuffix(" Tool")
        case .move: return name == "Free Transform" || name == "Resize Text Box"
        case .colorSampler: return name.hasSuffix("Color Sampler")
        case .sliceSelect: return name.hasSuffix(" Slice")
        default: return false
        }
    }

    /// Whether the tool still holds pending state after its gesture's mouse-up (the `pending` phase applies).
    static func keepsPendingState(_ tool: TortureTool) -> Bool {
        let run = TortureRun(TortureFixture.document(.pixel, format: .rgba8, selection: false), tool: tool)
        run.begin()
        run.runGesture(tool.gesture(run.s))
        run.canvas.syncTextEditor()
        defer { run.finish() }
        return run.pending
    }

    private var hasMarker: Bool { s.document.layer(marker) != nil }
    private var probe: SIMD4<Float>? {
        s.document.layer(target)?.raster?.pixel(atDocument: TortureFixture.probe)
    }

    /// Returns the violations, or nil when the case doesn't apply (no pending state after mouse-up).
    func execute() -> [String]? {
        let count = s.history.entries.count
        let startEntry = s.history.current.id
        run.begin()
        let gesture = tool.gesture(s)
        var opSteps = 0
        var verify: () -> Void = {}
        var toolCommitted = false
        let apply = {
            // Click tools (Magic Wand, Paint Bucket) commit on mouse-down: undo/redo/Escape then act on that step.
            // A paint gesture past mouse-up whose result is still publishing in the background (Gradient, Spot
            // Healing…), and Paint Bucket's click, are finished actions too: Escape doesn't undo
            // them and they clear Redo. Commands commit them first (`EditorSession.endPendingToolEdits`).
            let finishedPaint = (self.phase == .pending && Self.publishesInBackground.contains(self.tool.id))
                || self.tool.id == .paintBucket
            toolCommitted = self.s.history.current.id != startEntry || finishedPaint
            self.toolCommittedBeforeOp = toolCommitted
            let before = self.s.history.entries.count
            verify = self.apply()
            opSteps = self.s.history.entries.count - before
        }
        switch phase {
        case .mid:
            run.runGesture(gesture, mid: apply)
        case .pending:
            run.runGesture(gesture)
            run.canvas.syncTextEditor()
            guard run.pending else { return nil }
            apply()
        }
        run.canvas.syncTextEditor()
        run.finish()
        run.checkSettled("after finish")
        verify()
        let total = s.history.entries.count - count
        switch op {
        case .undo, .redo, .historyJump: break
        case .escape where !toolCommitted:
            if total != 0 { run.fail("Escape left \(total) history step(s); it should cancel the gesture") }
        default:
            if total - opSteps > 1 { run.fail("\(total - opSteps) tool history steps for one gesture") }
        }
        run.checkHistoryRoundTrip(toolSteps: max(0, total - opSteps))
        return run.violations
    }

    /// Runs the command and returns the check to make once the gesture is finished.
    private func apply() -> () -> Void {
        // A released Eyedropper sample is a finished choice of color and no edit, so Undo goes on to the step before it.
        let wasPending = run.pending && !(phase == .pending && tool.id == .eyedropper)
        let dirty = DocPrint(s.document) != DocPrint(s.committedDocument)
        let countBefore = s.history.entries.count
        let idsAtOp = DocPrint(s.document).ids
        var verify: () -> Void = {}
        let size = s.document.size
        let probeBefore = probe

        switch op {
        case .deleteActive:
            if let id = s.document.activeLayerID { run.deleted.insert(id) }
            s.deleteSelectedLayers()
            if run.pending, run.canvas.overlay.contains(where: { if case .handles = $0 { true } else { false } }), tool.id != .crop {
                run.fail("handles still drawn for the deleted layer")
            }
        case .deleteOther:
            run.deleted.insert(other)
            s.selectLayer(other)
            s.deleteSelectedLayers()
        case .addLayer:
            s.newLayer()
            let id = s.document.activeLayerID
            verify = { [unowned self] in if id.flatMap({ self.s.document.layer($0) }) == nil { self.run.fail("the added layer is gone") } }
        case .undo:
            s.undo()
            let undidToolStep = toolCommittedBeforeOp
            verify = { [unowned self] in
                if wasPending, !self.hasMarker { self.run.fail("undo while pending should cancel the gesture, but it also undid the previous step") }
                if !wasPending, !undidToolStep, self.hasMarker { self.run.fail("the undone step came back") }
            }
        case .redo:
            let before = s.history.current.id
            s.redo()
            let strokeWasReady = wasPending && Self.commitsWhenReady.contains(tool.id)
                && s.history.current.id != before && Self.isToolStep(s.history.current.name, of: tool)
            if !toolCommittedBeforeOp, !strokeWasReady {
                verify = { [unowned self] in if !self.hasMarker { self.run.fail("the redone step was lost") } }
            }
        case .historyJump:
            s.jumpToHistory(0)
            verify = { [unowned self] in if self.hasMarker { self.run.fail("the history jump was reverted") } }
        case .switchTool:
            let otherTool: ToolID = tool.id == .hand ? .zoom : .hand
            s.setActiveTool(otherTool)
            run.canvas.toolChanged()
            if run.toolInstance.hasPendingState { run.fail("pending state survived switching tools") }
        case .switchLayer:
            s.selectLayer(other)
            verify = { [unowned self] in
                let active = self.s.document.activeLayerID
                if active != self.other, active.map({ idsAtOp.contains($0) }) ?? true {
                    self.run.fail("the active-layer switch was reverted")
                }
            }
        case .hide:
            s.setVisibility(target, false)
            verify = { [unowned self] in if self.s.document.layer(self.target)?.isVisible == true { self.run.fail("hiding the layer was reverted") } }
        case .lock:
            s.setLocks(target, .all)
            let locked = s.document.layer(target).map(LayerPrint.init)
            verify = { [unowned self] in
                guard let l = self.s.document.layer(self.target) else { return }
                if l.locks != .all { self.run.fail("locking the layer was reverted") }
                let now = LayerPrint(l)
                if self.tool.category != .crop, let locked, now.pixels != locked.pixels || now.bounds != locked.bounds {
                    self.run.fail("wrote into the layer after it was locked")
                }
            }
        case .opacity:
            s.setOpacity(target, 0.5, commit: true)
            verify = { [unowned self] in
                if let l = self.s.document.layer(self.target), l.opacity != 0.5 { self.run.fail("the opacity change was reverted (\(l.opacity))") }
            }
        case .filter, .adjustment:
            if op == .filter { s.applyFilter(.solarize) } else { s.applyAdjustment(.invert) }
            let after = probe
            if after != probeBefore, tool.category != .fillAll, tool.category != .crop {
                verify = { [unowned self] in
                    if let now = self.probe, let after, simd_distance(now, after) > 0.02 {
                        self.run.fail("the \(self.op.rawValue)'s pixels were reverted (probe \(now) ≠ \(after))")
                    }
                }
            }
        case .imageCrop, .canvasSize, .rotate, .propertiesCanvas:
            let expected: IntSize
            switch op {
            case .imageCrop:
                expected = IntSize(width: size.width - 16, height: size.height - 16)
                s.transformDocument("Crop") { ImageOps.crop($0, to: IntRect(x: 0, y: 0, width: expected.width, height: expected.height)) }
            case .canvasSize:
                expected = IntSize(width: size.width + 32, height: size.height + 24)
                s.transformDocument("Canvas Size") { ImageOps.resizeCanvas($0, to: expected, anchor: .center, fill: nil) }
            case .propertiesCanvas:
                expected = IntSize(width: size.width + 20, height: size.height - 8)
                s.resizeCanvasCentered(to: expected)
            default:
                expected = IntSize(width: size.height, height: size.width)
                s.rotateCanvas(.clockwise90)
            }
            if tool.category != .crop {
                verify = { [unowned self] in
                    if self.s.document.size != expected { self.run.fail("the \(self.op.rawValue) was reverted (size \(self.s.document.size), expected \(expected))") }
                }
            }
        case .copyPaste:
            // Edit ▸ Copy + Paste minus the system pasteboard (tests must not clobber the user's clipboard):
            // Layer via Copy, then what `paste()` does with decoded pasteboard pixels.
            s.layerVia(cut: false)
            let copied = s.document.activeLayerID
            let pasted = Layer.pixels(s.document.nextLayerName(), buffer: PixelBuffer(width: 8, height: 8, fill: .black),
                                      at: IntPoint(x: 60, y: 44), format: s.document.pixelFormat)
            s.addLayer(pasted, name: "Paste")
            verify = { [unowned self] in
                for id in [copied, pasted.id].compactMap({ $0 }) where id != self.target && self.s.document.layer(id) == nil {
                    self.run.fail("a pasted layer is gone")
                }
            }
        case .selectAll:
            s.selectAll()
            if tool.category != .select, tool.category != .crop {
                verify = { [unowned self] in
                    if self.s.document.selection?.bounds != self.s.document.bounds { self.run.fail("Select All was reverted") }
                }
            }
        case .deselect:
            s.deselect()
            if tool.category != .select {
                verify = { [unowned self] in if self.s.document.selection != nil { self.run.fail("Deselect was reverted") } }
            }
        case .escape, .returnKey:
            run.canvas.key(op == .escape ? .escape : .return)
            if run.pending, run.canvas.dragTool == nil { run.fail("\(op == .escape ? "Escape" : "Return") left the tool pending") }
            if run.canvas.dragTool == nil, DocPrint(s.document) != DocPrint(s.committedDocument) {
                run.fail("\(op == .escape ? "Escape" : "Return") left uncommitted edits")
            }
        }
        // A command that records history while the tool holds uncommitted edits must not fold them into its step.
        let added = s.history.entries.count - countBefore
        // The tool's own step (committed first, by the pending-edit barrier) is the intended outcome, and an edit to
        // a layer the command deleted can't be folded into anything.
        let targetDeleted = op == .deleteActive && s.document.layer(target) == nil
        if dirty, added == 1, op != .escape, op != .returnKey, op != .switchTool, !targetDeleted,
           !Self.isToolStep(s.history.current.name, of: tool) {
            run.fail("“\(s.history.current.name)” absorbed the in-progress \(tool.name) edit into its history step")
        }
        if DocPrint(s.committedDocument).ignoringActive != DocPrint(s.history.current.document).ignoringActive {
            run.fail("after \(op.rawValue): committedDocument diverged from history.current")
        }
        run.checkDeleted("after \(op.rawValue)")
        return verify
    }
}
