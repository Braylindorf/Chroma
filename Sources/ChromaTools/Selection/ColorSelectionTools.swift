import ChromaCore
import CoreGraphics

@MainActor
final class WandTool: Tool {
    let id = ToolID.magicWand

    func cursor(_ ctx: any ToolContext) -> ToolCursor { .crosshair }

    func mouseDown(_ e: ToolEvent, _ ctx: any ToolContext) {
        let options = ctx.options.selection
        guard ctx.document.bounds.contains(e.pixel),
              let colors = SelectionGesture.colors(ctx, allLayers: options.wandSampleAllLayers) else { return }
        let mode = SelectionMode(starting: e.modifiers, fallback: options.mode)
        let mask = SelectionOps.magicWand(colors: colors, seed: e.pixel, tolerance: options.wandTolerance,
                                          contiguous: options.wandContiguous, antiAlias: options.antiAlias)
        SelectionGesture.finish(SelectionGesture.combine(mask, with: ctx.document.selection, mode: mode),
                                in: ctx, name: id.displayName)
    }
}

public extension SelectionOptions {
    /// Quick Selection's brush diameters in document pixels, for the tool, its Size field and the bracket keys.
    static let quickSelectionDiameters: ClosedRange<Double> = 1...2048
}

@MainActor
final class QuickSelectionTool: Tool {
    let id = ToolID.quickSelection
    private struct Stroke {
        let source: SelectionColors
        /// The selection the stroke adds to (or subtracts from); replaced if a command changes the selection mid-stroke.
        var base: Selection?
        let mode: SelectionMode
        let diameter: Double
        /// Pixels the brush has flooded so far (canvas-sized).
        var region: GrayBuffer
        var last: CGPoint
        /// Revision of the selection this stroke last wrote, to notice changes made by anything else.
        var written: UInt64?
        var changed = false
    }
    private var stroke: Stroke?

    var hasPendingState: Bool { stroke != nil }

    func cursor(_ ctx: any ToolContext) -> ToolCursor {
        .brush(diameter: diameter(ctx.options.selection.quickSelectionDiameter))
    }

    func mouseDown(_ e: ToolEvent, _ ctx: any ToolContext) {
        let options = ctx.options.selection
        guard let colors = SelectionGesture.colors(ctx, allLayers: options.quickSelectionSampleAllLayers) else { return }
        // New adds too: a selection is usually built from several strokes.
        let mode = SelectionMode(starting: e.modifiers, fallback: options.mode == .replace ? .add : options.mode)
        stroke = Stroke(source: colors, base: ctx.document.selection, mode: mode,
                        diameter: diameter(options.quickSelectionDiameter), region: GrayBuffer(size: colors.size),
                        last: e.location, written: ctx.document.selection?.revision)
        if mode == .intersect {
            // Intersecting starts from nothing and grows with the brush.
            if ctx.document.selection != nil {
                ctx.document.selection = nil
                stroke?.written = nil
                stroke?.changed = true
                ctx.invalidate(stroke?.base?.bounds)
                ctx.invalidateOverlay()
            }
        }
        mouseDragged(e, ctx)
    }

    func mouseDragged(_ e: ToolEvent, _ ctx: any ToolContext) {
        guard var state = stroke else { return }
        stroke = nil  // Keep the accumulating coverage buffer uniquely owned.
        guard ctx.document.size == state.source.size else {
            // Canvas size, crop or rotation mid-stroke: the sampled colors no longer line up. That command
            // recorded the selection so far; the stroke ends.
            return
        }
        if ctx.document.selection?.revision != state.written {
            // Deselect, Select All, undo… changed the selection mid-stroke: continue from what it is now
            // instead of writing the stroke's old base back.
            state.base = ctx.document.selection
            state.region = GrayBuffer(size: state.source.size)
            state.written = ctx.document.selection?.revision
            state.changed = false
        }
        let movement = e.location - state.last
        let budget = Double(max(state.source.size.width, state.source.size.height)) * 2
        let steps = max(1, Int((min(movement.length, budget) / max(state.diameter / 4, 1)).rounded(.up)))
        let source = state.source
        let seedTolerance = 48 * source.codesPerByte
        let edgeTolerance = 24 * source.codesPerByte
        let width = source.size.width
        var dirty: IntRect?
        for part in 1...steps {
            let center = state.last + movement * (Double(part) / Double(steps))
            for seed in seedPoints(center, diameter: state.diameter) where state.region.bounds.contains(seed) {
                let index = seed.y * width + seed.x
                guard state.region.data[index] == 0 else { continue }
                state.region.data[index] = 255
                let reference = source[index]
                let flooded = source.flood(from: [index], into: &state.region.data) { previous, next in
                    // Bound the region by both the seed color and the local image gradient.
                    SelectionColors.distance(source[next], reference) <= seedTolerance
                        && SelectionColors.distance(source[next], source[previous]) <= edgeTolerance
                }
                dirty = dirty.union(flooded)
            }
        }
        state.last = e.location
        if let dirty {
            if apply(dirty, &state, ctx) {
                state.changed = true
                ctx.invalidate(dirty)
                ctx.invalidateOverlay()
            }
            state.written = ctx.document.selection?.revision
        }
        stroke = state
    }

    /// Writes the stroke's result inside `dirty` into the document's selection, in place. Only pixels the
    /// brush newly flooded can change, so the rest of a large selection isn't copied or rescanned.
    private func apply(_ dirty: IntRect, _ state: inout Stroke, _ ctx: any ToolContext) -> Bool {
        let size = state.source.size
        var selection = ctx.document.selection ?? Selection(size: size)
        ctx.document.selection = nil  // Edit the mask without a second reference to its storage.
        var changed = false
        let base = state.base
        let mode = state.mode
        let empty: [UInt8] = []
        let baseData = base?.mask.data ?? empty
        state.region.data.withUnsafeBufferPointer { region in
            baseData.withUnsafeBufferPointer { basePixels in
                selection.modifyMask(in: dirty, grows: mode != .subtract) { mask in
                    mask.data.withUnsafeMutableBufferPointer { out in
                        for y in dirty.minY..<dirty.maxY {
                            let row = y * size.width
                            for i in row + dirty.minX..<row + dirty.maxX {
                                let r = Int(region[i])
                                guard r != 0 else { continue }
                                let b = basePixels.isEmpty ? 0 : Int(basePixels[i])
                                let value = UInt8(truncatingIfNeeded: mode == .subtract ? b * (255 - r) / 255
                                                  : mode == .intersect ? b * r / 255 : max(b, r))
                                if out[i] != value {
                                    out[i] = value
                                    changed = true
                                }
                            }
                        }
                    }
                }
            }
        }
        ctx.document.selection = selection.isEmpty ? nil : selection
        return changed
    }

    func mouseUp(_ e: ToolEvent, _ ctx: any ToolContext) {
        mouseDragged(e, ctx)
        commitPending(ctx)
    }

    func keyDown(_ key: ToolKey, modifiers: ToolModifiers, _ ctx: any ToolContext) -> Bool {
        guard key == .escape, hasPendingState else { return false }
        cancelPending(ctx)
        return true
    }

    func commitPending(_ ctx: any ToolContext) {
        guard let state = stroke else { return }
        stroke = nil
        if state.changed { ctx.commit(id.displayName) }
    }

    func cancelPending(_ ctx: any ToolContext) {
        guard let state = stroke else { return }
        stroke = nil
        if state.changed {
            ctx.revert()
            ctx.invalidateOverlay()
        }
    }

    private func seedPoints(_ center: CGPoint, diameter: Double) -> [IntPoint] {
        let r = diameter * 0.32
        return [center.intPoint, (center + CGPoint(x: -r, y: 0)).intPoint, (center + CGPoint(x: r, y: 0)).intPoint,
                (center + CGPoint(x: 0, y: -r)).intPoint, (center + CGPoint(x: 0, y: r)).intPoint]
    }

    private func diameter(_ value: Double) -> Double {
        let range = SelectionOptions.quickSelectionDiameters
        return value.isFinite ? clamp(value, range.lowerBound, range.upperBound) : 20
    }
}
