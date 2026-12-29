import ChromaCore
import CoreGraphics
import Foundation

@MainActor
final class MoveTool: Tool, TransformHost, SnapFeedbackProviding {
    let id = ToolID.move
    private var transform: FreeTransform? {
        didSet { if transform == nil { readout.close() } }
    }
    /// The open box as the options bar shows it.
    let readout = TransformReadout()
    /// The transform Return has applied, while a worker makes its pixels. No box or drag is open until it has landed.
    private var submitted: SubmittedTransform?
    private var move: MoveGesture?
    /// Dragging a paragraph text box's handle with transform controls shown: the box resizes and the text reflows.
    private var boxResize: TextBoxResize?
    /// The structure revision the pending state belongs to. Group disclosure updates an open box's
    /// snapshot. Other changes outside this tool's own previews leave the snapshot stale.
    private var pendingRevision = 0
    /// Move changes offsets without changing surface storage. Keep the handles tight without
    /// rescanning the selected rasters when their offsets change on a drag.
    private var controlRasterBounds: [LayerID: ControlRasterBounds] = [:]

    private struct SubmittedTransform {
        let transform: FreeTransform
        let operation: TransformRepeat
        let job: TransformJob
        /// `ctx.documentRevision` at Return. The result holds that document, so it may only replace that document.
        let documentRevision: UInt64
    }

    private struct ControlRasterBounds {
        let revision: UInt64
        let format: PixelFormat
        let extent: IntRect?
        let local: IntRect?
    }

    func didPresentTransform(_ preview: TransformPreview) -> Bool { transform?.didPresent(preview) ?? false }

    var hasPendingState: Bool { transform != nil || submitted != nil || move != nil || boxResize != nil }
    /// Whether a drag is under way that began with a selection. Its pixels can leave the canvas and take the selection along.
    func isDraggingSelection(_ ctx: any ToolContext) -> Bool { move?.base.selection != nil && !hasStaleState(ctx) }
    /// Whether an applied transform is still being made.
    var isApplyingTransform: Bool { submitted != nil }
    var snapFeedback: SnapFeedback? { transform?.snapFeedback ?? move?.feedback ?? boxResize?.feedback }

    func cursor(_ ctx: any ToolContext) -> ToolCursor { .move }

    func beginTransform(_ ctx: any ToolContext, mode: TransformMode? = nil) {
        finishSubmitted(ctx)
        discardIfStale(ctx)
        if move != nil || boxResize != nil { commitPending(ctx) }
        ctx.finishReleasedPaint()
        let doc = ctx.document
        let target = TransformTarget(mode)
        if let transform {
            if let reason = target.reason(in: doc) {
                ctx.showMessage(reason)
            } else if let mode {
                transform.setMode(mode, in: ctx)
                ctx.invalidateOverlay()
            }
            return
        }
        let layers: TransformLayers
        do {
            layers = try TransformLayers(doc, target: target)
        } catch {
            ctx.showMessage(error.reason)
            return
        }
        var lifted: LiftedPixels?
        if let layer = layers.selectionLayer, let selection = doc.selection {
            let format = doc.pixelFormat == .rgba16u ? layer.raster?.surface.format ?? .rgba16u : doc.pixelFormat
            guard let pixels = LiftedPixels(layer: layer, selection: selection, format: format) else {
                ctx.showMessage("The selection has no movable pixels.")
                return
            }
            lifted = pixels
        }
        let regions = layers.members.map { lifted?.sourceRect ?? $0.bounds() }
        let bounds = layers.box(regions)
        guard let source = bounds, !source.isEmpty else {
            ctx.showMessage("The selected layers have no content to transform.")
            return
        }
        let box = FreeTransform(base: doc, layers: layers, source: source, lifted: lifted,
                                regions: regions, mode: mode ?? .scale, readout: readout)
        if mode == .warp, let refusal = box.warpRefusal {
            ctx.showMessage(refusal.reason)
            return
        }
        transform = box
        readout.box = Revision.next()
        pendingRevision = ctx.structureRevision
        ctx.invalidateOverlay()
    }

    var openBox: TransformBox? { transform }

    func turnReason(_ ctx: any ToolContext) -> String? { TransformTarget.permutation.reason(in: ctx.document) }

    func mouseDown(_ e: ToolEvent, _ ctx: any ToolContext) {
        finishSubmitted(ctx)
        discardIfStale(ctx)
        if let transform {
            takeTyped(ctx)
            transform.mouseDown(e.location, zoom: ctx.viewport.zoom, option: e.modifiers.contains(.option),
                                snapper: ctx.makeSnapper(excluding: transform.snapExclusions))
            return
        }
        if ctx.document.inkFormat != nil {
            ctx.finishReleasedPaint()
            if move != nil { commitPending(ctx) }
        }
        let showsControls = ctx.document.colorMode != .cmyk && ctx.options.selection.showTransformControls
        if showsControls, TransformLayers.selected(in: ctx.document).count == 1,
           let resize = TextBoxResize(ctx, at: e.location) {
            boxResize = resize
            pendingRevision = ctx.structureRevision
            return
        }
        if showsControls, let bounds = controlBounds(ctx),
           BoxHandles.hit(e.location, among: BoxHandles.points(bounds.cgRect.corners), zoom: ctx.viewport.zoom) != nil {
            beginTransform(ctx)
            if let transform {
                transform.mouseDown(e.location, zoom: ctx.viewport.zoom, snapper: ctx.makeSnapper(excluding: transform.snapExclusions))
            }
            return
        }
        if let hit = MoveTargeting.autoSelectTarget(in: ctx.document, at: e.pixel, options: ctx.options.selection),
           !ctx.document.selectedLayerIDs.contains(hit.id) {
            // Expanding is part of the same focus change, before the gesture records its revision.
            let expand = (ctx as? any MoveTargetingContext)?.expandsGroupsOnAutoSelect == true ? hit.ancestors : []
            ctx.modifyWithoutHistory { doc in
                doc.setActiveLayer(hit.id)
                for id in expand {
                    doc.updateLayer(id) { layer in
                        if case .group(var group) = layer.content, !group.isExpanded {
                            group.isExpanded = true
                            layer.content = .group(group)
                        }
                    }
                }
            }
            ctx.invalidateOverlay()
        }
        move = makeMove(ctx, from: e.location, snapping: true)
        pendingRevision = ctx.structureRevision
    }

    func mouseDragged(_ e: ToolEvent, _ ctx: any ToolContext) {
        discardIfStale(ctx)
        if let transform {
            transform.update(e, ctx)
            return
        }
        if var resize = boxResize {
            resize.drag(to: e.location, modifiers: e.modifiers, ctx)
            boxResize = resize
            ctx.invalidateOverlay()
            return
        }
        drag(to: e.location, modifiers: e.modifiers, ctx)
    }

    /// Moves the gesture's content so it follows the pointer, pulled onto snap targets when close.
    private func drag(to location: CGPoint, modifiers: ToolModifiers, _ ctx: any ToolContext) {
        guard var gesture = move else { return }
        var travel = location - gesture.start
        // A click that never moves the pointer moves nothing: snapping starts only once the pointer has moved.
        if travel != .zero { gesture.pointerMoved = true }
        if gesture.pointerMoved, let snapper = gesture.snapper, let bounds = gesture.bounds, !modifiers.disablesSnapping {
            travel = travel + snapper.offset(for: bounds.offsetBy(dx: travel.x, dy: travel.y), zoom: ctx.viewport.zoom)
        }
        let delta = gesture.clamped(IntPoint(x: Int(travel.x.rounded()), y: Int(travel.y.rounded())))
        gesture.last = (location, modifiers)
        let feedback = gesture.bounds.flatMap { b in
            gesture.snapper?.feedback(for: b.offsetBy(dx: Double(delta.x), dy: Double(delta.y)))
        }
        let feedbackChanged = feedback != gesture.feedback
        let moved = delta != gesture.delta
        gesture.feedback = feedback
        gesture.delta = delta
        // Store before applying: applying redraws the overlay, which reads this gesture's feedback.
        move = gesture
        if moved && !gesture.isInkSelection {
            gesture.apply(ctx)
        } else if moved || feedbackChanged {
            ctx.invalidateOverlay()
        }
    }

    func mouseUp(_ e: ToolEvent, _ ctx: any ToolContext) {
        mouseDragged(e, ctx)
        if let transform {
            transform.endDrag()
            ctx.invalidateOverlay()
        } else if submitted == nil {
            // Return during a drag leaves its release behind, which has nothing to end.
            commitPending(ctx)
        }
    }

    func modifiersChanged(_ modifiers: ToolModifiers, _ ctx: any ToolContext) {
        discardIfStale(ctx)
        if let transform {
            transform.modifiersChanged(modifiers, ctx)
        } else if var resize = boxResize, let last = resize.last {
            resize.drag(to: last, modifiers: modifiers, ctx)
            boxResize = resize
            ctx.invalidateOverlay()
        } else if let last = move?.last {
            drag(to: last.location, modifiers: modifiers, ctx)
        }
    }

    func keyDown(_ key: ToolKey, modifiers: ToolModifiers, _ ctx: any ToolContext) -> Bool {
        discardIfStale(ctx)
        if key == .escape, hasPendingState {
            cancelPending(ctx)
            return true
        }
        if key == .return, hasPendingState {
            if submitted == nil { commitPending(ctx, onWorker: true) }
            return true
        }
        // An arrow moves what the transform made.
        if key.nudgeDelta(modifiers: modifiers) != nil { finishSubmitted(ctx) }
        guard !hasPendingState else { return false }
        guard let delta = key.nudgeDelta(modifiers: modifiers) else { return false }
        // Grow and Similar can still be matching while Move is active. A nudge needs the same selection as a drag.
        SelectionTools.finishMatches(in: ctx)
        if ctx.document.inkFormat != nil { ctx.finishReleasedPaint() }
        if var gesture = makeMove(ctx, from: .zero, snapping: false) {
            gesture.delta = gesture.clamped(delta)
            guard gesture.delta != .zero else { return true }
            if !gesture.isInkSelection { gesture.apply(ctx) }
            gesture.commit(ctx)
        }
        return true
    }

    func overlay(_ ctx: any ToolContext) -> [OverlayItem] {
        let stale = hasStaleState(ctx)
        if stale {
            // SwiftUI may be updating the canvas, and the options bar observes the box, so the box closes once that is
            // over. The preview isn't observed and must not cover the newer document.
            _ = ctx.setTransformPreview(nil)
            Task { [weak self, weak ctx] in if let ctx { self?.discardIfStale(ctx) } }
        } else {
            // The layers are about to be elsewhere, so there is nothing to put handles on.
            if submitted != nil { return [] }
            if let transform { return transform.overlay(zoom: ctx.viewport.zoom) }
            if let preview = move?.inkSelectionPreview { return [.rect(preview.cgRect, .dashed)] }
        }
        guard ctx.document.colorMode != .cmyk, ctx.options.selection.showTransformControls else { return [] }
        if TransformLayers.selected(in: ctx.document).count == 1, let layer = ctx.document.activeLayer,
           case .text(let text, _) = layer.content, text.boxSize != nil,
           !layer.locks.contains(.position) {
            // Paragraph text shows its box: dragging a handle resizes the box and reflows the text.
            var items: [OverlayItem] = [.path(TextRenderer.framePath(of: text), .solid), .handles(TextBoxGeometry.handles(of: text))]
            if !stale, boxResize != nil, let size = text.boxSize {
                items.append(.label(geometryLabel(size), at: TextBoxGeometry.corners(of: text)[2]))
            }
            return items
        }
        guard let bounds = controlBounds(ctx) else { return [] }
        return [.rect(bounds.cgRect, .solid), .handles(BoxHandles.points(bounds.cgRect.corners))]
    }

    func commitPending(_ ctx: any ToolContext) { commitPending(ctx, onWorker: false) }

    /// With `onWorker` a transform that resamples a lot of pixels is only submitted. Its preview stays until it lands.
    private func commitPending(_ ctx: any ToolContext, onWorker: Bool) {
        finishSubmitted(ctx)
        discardIfStale(ctx)
        takeTyped(ctx)
        if let transform {
            self.transform = nil
            let interpolation = ctx.options.selection.interpolation
            if transform.changed, let operation = transform.repeatOperation(interpolation: interpolation),
               let commit = transform.makeCommit(ctx, interpolation: interpolation) {
                if onWorker, ctx.supportsDeferredBrushCommit, let preview = transform.previewWhileApplying,
                   ctx.setTransformPreview(preview) {
                    let job = TransformJob(commit) { [weak self, weak ctx] job in
                        guard let self, let ctx, submitted?.job === job else { return }
                        finishSubmitted(ctx)
                    }
                    submitted = SubmittedTransform(transform: transform, operation: operation, job: job,
                                                   documentRevision: ctx.documentRevision)
                } else {
                    publish(commit.finish(), of: transform, repeating: operation, ctx)
                }
            } else {
                _ = ctx.setTransformPreview(nil)
            }
        } else if let move {
            self.move = nil
            move.commit(ctx)
        } else if let resize = boxResize {
            boxResize = nil
            if resize.changed { ctx.commit("Resize Text Box") }
        }
        ctx.invalidateOverlay()
    }

    /// Replaces the preview with the finished layers in one turn of the main actor, so no frame shows neither.
    private func publish(_ outcome: TransformCommit.Outcome, of transform: FreeTransform, repeating operation: TransformRepeat,
                         _ ctx: any ToolContext) {
        _ = ctx.setTransformPreview(nil)
        if transform.accept(outcome, in: ctx) {
            ctx.commitTransform(transform.isBent ? "Warp" : "Free Transform", repeating: operation, exact: transform.appliedPermutation)
        }
    }

    /// Waits for the submitted transform, if there is one, and records it. Nothing happens to an open box.
    private func finishSubmitted(_ ctx: any ToolContext) {
        guard submitted != nil else { return }
        discardIfStale(ctx)
        guard let submitted else { return }
        let outcome = submitted.job.wait()
        self.submitted = nil
        publish(outcome, of: submitted.transform, repeating: submitted.operation, ctx)
        ctx.invalidateOverlay()
    }

    /// Before Undo, a group's disclosure and a snapshot, a transform that was already applied lands. A command
    /// (`includeInProgress`) goes on to `resolvePendingBeforeCommand`, which knows the layers it deletes.
    func resolvePendingPaint(_ ctx: any ToolContext, includeInProgress: Bool) {
        if !includeInProgress { finishSubmitted(ctx) }
    }

    func cancelPending(_ ctx: any ToolContext) {
        discardIfStale(ctx)
        let edited = submitted != nil || transform?.changed == true || (move.map { $0.delta != .zero } ?? false) || boxResize?.changed == true
        clearPending(ctx)
        if edited { ctx.revert() }
        ctx.invalidateOverlay()
    }

    /// Before a command changes the document: commit the pending transform, move or box resize, or discard
    /// it when the command deletes a layer it edits (or a group holding one), so nothing is applied to a
    /// layer that is about to go.
    func resolvePendingBeforeCommand(removing layers: Set<LayerID>, _ ctx: any ToolContext) {
        discardIfStale(ctx)
        guard hasPendingState else { return }
        let doc = ctx.document
        let removesPendingLayer = !layers.isEmpty && pendingLayerIDs.contains { id in
            var current: LayerID? = id
            while let c = current {
                if layers.contains(c) { return true }
                current = doc.parentID(of: c)
            }
            return false
        }
        if removesPendingLayer { cancelPending(ctx) } else { commitPending(ctx) }
    }

    /// Layers the pending transform, move or box resize writes.
    private var pendingLayerIDs: [LayerID] {
        if let transform = transform ?? submitted?.transform { return transform.layerIDs }
        if let move {
            switch move.target {
            case .lifted(let lifted): return [lifted.layerID]
            case .exactSelection(let id, _), .inkSelection(let id, _): return [id]
            case .layers(let ids): return ids
            }
        }
        if let boxResize { return [boxResize.id] }
        return []
    }

    /// Ends pending state whose document snapshot no longer matches the document: something committed,
    /// restored history or changed layers outside this tool, or a layer it edits is gone. Its previews
    /// start from that snapshot, so continuing would write the old document back over the newer one. The
    /// newer document stays as it is (no commit, no revert). O(1) plus a layer lookup per pending layer.
    func discardIfStale(_ ctx: any ToolContext) {
        guard hasStaleState(ctx) else { return }
        clearPending(ctx)
        ctx.invalidateOverlay()
    }

    func groupDisclosureDidChange(from previous: Int, to revision: Int, update: (inout Document) -> Void) {
        guard let transform, pendingRevision == previous else { return }
        update(&transform.base)
        pendingRevision = revision
    }

    func hasStaleState(_ ctx: any ToolContext) -> Bool {
        hasPendingState && (ctx.structureRevision != pendingRevision
            || pendingLayerIDs.contains { ctx.document.layer($0) == nil }
            || submitted.map { $0.documentRevision != ctx.documentRevision } == true)
    }

    private func clearPending(_ ctx: any ToolContext) {
        submitted?.job.cancel()
        let hadPreview = transform != nil || submitted != nil
        submitted = nil
        transform = nil
        move = nil
        boxResize = nil
        // The GPU preview draws from the transform's own source, so it goes with the transform. The session looks at what is
        // left when it goes.
        if hadPreview { _ = ctx.setTransformPreview(nil) }
    }

    private func makeMove(_ ctx: any ToolContext, from origin: CGPoint, snapping: Bool) -> MoveGesture? {
        let doc = ctx.document
        // The selected rows decide what moves, whichever of them is active. Moving a hidden target is refused rather
        // than changing pixels nobody can see. Only a single pixel layer lifts its selected pixels, under its own locks.
        let selected = TransformLayers.selected(in: doc)
        let single = selected.count == 1 ? selected.first.flatMap(doc.layer) : nil
        if let single, !doc.isEffectivelyVisible(single.id) {
            ctx.showMessage("The target layer is hidden.")
            return nil
        }
        let lifts = single?.kind == .pixels && doc.selection != nil
        if !lifts, let reason = TransformTarget.move.reason(in: doc) {
            ctx.showMessage(reason)
            return nil
        }
        if lifts, let layer = single, let selection = doc.selection {
            guard !layer.locks.contains(.position), !layer.locks.contains(.pixels), !layer.locks.contains(.transparency) else {
                ctx.showMessage("The layer is locked.")
                return nil
            }
            if layer.inkRaster != nil || layer.raster?.surface.format == .rgba16u {
                guard let bounds = selection.bounds else { return nil }
                let target: MoveGesture.Target = layer.inkRaster != nil
                    ? .inkSelection(layer.id, selection) : .exactSelection(layer.id, selection)
                var gesture = MoveGesture(base: doc, start: origin, target: target)
                if snapping {
                    gesture.snapper = ctx.makeSnapper(excluding: [layer.id])
                    gesture.bounds = bounds.cgRect
                }
                return gesture
            }
            let format = doc.pixelFormat == .rgba16u ? layer.raster?.surface.format ?? .rgba16f : doc.pixelFormat
            guard let lifted = LiftedPixels(layer: layer, selection: selection, format: format) else { return nil }
            var gesture = MoveGesture(base: doc, start: origin, target: .lifted(lifted))
            if snapping, let snapper = ctx.makeSnapper(excluding: [layer.id]) {
                gesture.snapper = snapper
                gesture.bounds = lifted.sourceRect.cgRect
            }
            return gesture
        }
        let movable = Self.movable(in: doc.layers, selected: selected)
        guard !movable.isEmpty else {
            if !selected.isEmpty {
                ctx.showMessage(Self.locksPosition(in: doc.layers, selected: selected)
                    ? "There are no unlocked layers to move." : "The selected layers have no content to move.")
            }
            return nil
        }
        // Nothing to move (only empty layers): no gesture, so no empty "Move" step.
        func hasContent(_ id: LayerID) -> Bool {
            doc.layer(id).map {
                ($0.mask.map { $0.isLinked && !$0.bounds.isEmpty } ?? false)
                    || ($0.vectorMask.map { $0.isLinked && !$0.bounds.isEmpty } ?? false)
                    || $0.raster?.declaredExtent != nil
                    || $0.inkRaster?.tiles.isEmpty == false
                    || ($0.raster?.surface.format == .rgba16u && $0.raster?.surface.isEmpty == false)
                    || SnapBoundsCache.bounds(of: $0, documentBounds: doc.bounds) != nil
            } ?? false
        }
        guard movable.contains(where: { doc.isEffectivelyVisible($0) && hasContent($0) }) else {
            ctx.showMessage(movable.contains(where: hasContent)
                ? "The selected layers have no visible content to move."
                : "The selected layers have no content to move.")
            return nil
        }
        var gesture = MoveGesture(base: doc, start: origin, target: .layers(movable))
        for layer in doc.layers {
            if let rect = layer.artboard?.rect, movable.contains(layer.id) {
                gesture.artboardBounds = gesture.artboardBounds.union(rect)
            }
        }
        if snapping, let snapper = ctx.makeSnapper(excluding: selected.union(movable)) {
            gesture.snapper = snapper
            gesture.bounds = movable.reduce(nil as CGRect?) { r, id in
                guard let layer = doc.layer(id), let b = SnapBoundsCache.bounds(of: layer, documentBounds: doc.bounds) else { return r }
                return r?.union(b) ?? b
            }
        }
        return gesture
    }

    private func controlBounds(_ ctx: any ToolContext) -> IntRect? {
        let doc = ctx.document
        guard let layers = try? TransformLayers(doc, target: .interactive) else { return nil }
        if layers.selectionLayer != nil, let selection = doc.selection { return selection.bounds }
        let ids = Set(layers.members.map(\.id))
        controlRasterBounds = controlRasterBounds.filter { ids.contains($0.key) }
        return layers.box(layers.members.map { member in
            member.bounds { raster in
                let revision = raster.surface.storageRevision
                let format = raster.surface.format
                if let cached = controlRasterBounds[member.id], cached.revision == revision,
                   cached.format == format, cached.extent == raster.declaredExtent {
                    return cached.local?.offset(by: raster.offset)
                }
                let bounds = transformRasterBounds(raster)
                controlRasterBounds[member.id] = ControlRasterBounds(revision: revision, format: format,
                    extent: raster.declaredExtent, local: bounds?.offset(by: .zero - raster.offset))
                return bounds
            }
        })
    }

    /// Whether a selected layer, or one inside a selected group, has its position locked.
    private static func locksPosition(in layers: [Layer], selected: Set<LayerID>, parentSelected: Bool = false) -> Bool {
        layers.contains { layer in
            let applies = parentSelected || selected.contains(layer.id)
            return applies && layer.locks.contains(.position)
                || locksPosition(in: layer.children ?? [], selected: selected, parentSelected: applies)
        }
    }

    private static func movable(in layers: [Layer], selected: Set<LayerID>, parentSelected: Bool = false) -> [LayerID] {
        layers.flatMap { layer -> [LayerID] in
            let applies = parentSelected || selected.contains(layer.id)
            if layer.locks.contains(.position), applies { return [] }
            if layer.artboard != nil, applies { return [layer.id] }
            var result: [LayerID] = []
            let linkedPattern: Bool
            if case .patternFill(let fill) = layer.content { linkedPattern = fill.linkWithLayer }
            else { linkedPattern = false }
            if applies && (layer.raster != nil || layer.inkRaster != nil || linkedPattern
                           || (layer.isGroup && layer.style?.patternOverlay?.linkWithLayer == true)
                           || layer.mask?.isLinked == true || layer.vectorMask?.isLinked == true) {
                result.append(layer.id)
            }
            if let children = layer.children {
                // A pivot follows the moving children, even on a group with no linked mask or pattern of its own.
                let carriesPivot = applies && result.isEmpty && layer.psdReferencePoint != nil
                result += movable(in: children, selected: selected, parentSelected: applies)
                if carriesPivot, !result.isEmpty { result.append(layer.id) }
            }
            return result
        }
    }
}

@MainActor
private struct MoveGesture {
    enum Target {
        case lifted(LiftedPixels)
        case exactSelection(LayerID, Selection)
        case inkSelection(LayerID, Selection)
        case layers([LayerID])
    }
    let base: Document
    let start: CGPoint
    let target: Target
    var delta: IntPoint = .zero
    var artboardBounds: IntRect?
    /// Snapping for this drag (nil for keyboard nudges or when snapping is off).
    var snapper: Snapper?
    /// Content bounds of what moves, at the start of the drag.
    var bounds: CGRect?
    var feedback: SnapFeedback?
    /// Whether the pointer has left `start` during this drag.
    var pointerMoved = false
    /// Last pointer position and modifiers, to re-snap when ⌃ is pressed or released mid-drag.
    var last: (location: CGPoint, modifiers: ToolModifiers)?

    func clamped(_ delta: IntPoint) -> IntPoint {
        guard let artboardBounds else { return delta }
        return ArtboardTools.travel(delta, for: artboardBounds, in: base.bounds)
    }

    var isInkSelection: Bool {
        if case .inkSelection = target { return true }
        return false
    }

    /// Selected ink uses a bounds preview; splitting and compositing the plates happens once on commit.
    var inkSelectionPreview: IntRect? {
        guard case .inkSelection(_, let selection) = target, delta != .zero else { return nil }
        return selection.bounds?.offset(by: delta)
    }

    func commit(_ ctx: any ToolContext) {
        guard delta != .zero else { return }
        if isInkSelection { apply(ctx) }
        ctx.commit(isInkSelection ? "Move Selection" : ToolID.move.displayName)
    }

    func apply(_ ctx: any ToolContext) {
        // Replay placement from the original layers while retaining live document metadata, such as sampled swatches.
        var doc = ctx.document
        doc.layers = base.layers
        doc.selection = base.selection
        if delta != .zero {
            switch target {
            case .lifted(let picked):
                let affine = CGAffineTransform(translationX: Double(delta.x), y: Double(delta.y))
                let quad = picked.sourceRect.cgRect.corners.map { $0.applying(affine) }
                picked.apply(to: &doc, quad: quad, mapping: ImageMapping(affine), interpolation: .nearestNeighbor)
            case .exactSelection(let id, let selection):
                doc.updateLayer(id) { $0.withPixels { $0 = $0.movingExact16(selection, by: delta) } }
                doc.selection = selection.translated(by: delta, canvas: doc.size)
            case .inkSelection(let id, let selection):
                doc.updateLayer(id) { $0.withInks { $0 = $0.moving(selection, by: delta) } }
                doc.selection = selection.translated(by: delta, canvas: doc.size)
            case .layers(let ids):
                let colorSpace = doc.colorSpace
                let format = doc.pixelFormat
                for id in ids {
                    doc.updateLayer(id) { layer in
                        if layer.artboard != nil {
                            ArtboardTools.translate(&layer, by: delta)
                        } else {
                            VectorGeometry.translate(&layer, by: delta, colorSpace: colorSpace, format: format, linkedMasksOnly: true)
                        }
                    }
                }
            }
        }
        ctx.document = doc
        ctx.invalidate(nil)
        ctx.invalidateOverlay()
    }
}

private extension CMYKRaster {
    /// Lift from the original plates and composite over the cut backdrop in the same native format.
    func moving(_ selection: Selection, by delta: IntPoint) -> CMYKRaster {
        guard let bounds = selection.bounds else { return self }
        var moved = self
        moved.edit(bounds) { p, pixel in
            let weight = selection.coverage(p.x, p.y)
            guard weight > 0 else { return pixel }
            return pixel.painted(with: .clear, coverage: weight, format: format, locked: false, erase: true)
        }
        moved.edit(bounds.offset(by: delta)) { p, pixel in
            let source = p - delta
            let weight = selection.coverage(source.x, source.y)
            guard weight > 0 else { return pixel }
            let sample = self.sample(at: source)
            if weight == 1, pixel.alpha == 0 { return sample }
            guard sample.alpha > 0 else { return pixel }
            return pixel.painted(with: sample, coverage: weight, format: format, locked: false, erase: false)
        }
        return moved
    }
}

/// Move tool: a paragraph text box's handle dragged with transform controls shown. The box resizes and
/// the text reflows live; the opposite edges stay put.
@MainActor
private struct TextBoxResize {
    let id: LayerID
    let base: Document
    let original: TextContent
    let handle: Int
    let snapper: Snapper?
    var feedback: SnapFeedback?
    var changed = false
    var last: CGPoint?

    init?(_ ctx: any ToolContext, at point: CGPoint) {
        guard let layer = ctx.document.activeLayer, case .text(let text, _) = layer.content, text.boxSize != nil,
              !layer.locks.contains(.position), !layer.locks.contains(.pixels),
              let handle = TextBoxGeometry.handle(at: point, of: text, zoom: ctx.viewport.zoom) else { return nil }
        id = layer.id
        base = ctx.document
        original = text
        self.handle = handle
        snapper = ctx.makeSnapper(excluding: [layer.id])
    }

    mutating func drag(to location: CGPoint, modifiers: ToolModifiers, _ ctx: any ToolContext) {
        last = location
        var p = location
        if let snapper, !modifiers.disablesSnapping { p = snapper.snap(p, zoom: ctx.viewport.zoom) }
        let resized = TextBoxGeometry.resize(original, handle: handle, to: p)
        feedback = snapper?.feedback(forPoint: TextBoxGeometry.handles(of: resized)[handle])
        changed = resized != original
        var doc = base
        if !changed, base.layer(id)?.raster?.surface.format == .rgba16u {
            ctx.document = base
            ctx.invalidate(nil)
            ctx.invalidateOverlay()
            return
        }
        let colorSpace = doc.colorSpace
        let baseline = doc.layer(id)?.raster
        let format = baseline?.surface.format == .rgba16u || doc.pixelFormat == .rgba16u
            ? baseline?.surface.format ?? doc.pixelFormat : doc.pixelFormat
        let raster = TextRenderer.render(resized, colorSpace: colorSpace, format: format, retaining: baseline)
        doc.updateLayer(id) { $0.content = .text(resized, rendered: raster) }
        ctx.document = doc
        ctx.invalidate(nil)
        ctx.invalidateOverlay()
    }
}
