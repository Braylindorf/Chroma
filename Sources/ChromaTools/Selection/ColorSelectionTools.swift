import ChromaCore
import CoreGraphics
import Synchronization

@MainActor
final class WandTool: Tool {
    let id = ToolID.magicWand
    private let edits = SelectionEditQueue<Void>(name: ToolID.magicWand.displayName)

    var hasPendingState: Bool { edits.isRunning }
    var hasSeveralEdits: Bool { edits.hasSeveral }
    func cursor(_ ctx: any ToolContext) -> ToolCursor { .crosshair }

    func mouseDown(_ e: ToolEvent, _ ctx: any ToolContext) {
        let options = ctx.options.selection, seed = e.pixel
        guard ctx.document.bounds.contains(seed),
              let colors = SelectionGesture.colors(ctx, allLayers: options.wandSampleAllLayers) else { return }
        let mode = SelectionMode(starting: e.modifiers, fallback: options.mode)
        submit(in: ctx) { base in
            let colors = try colors()
            try Task.checkCancellation()
            let mask = SelectionOps.magicWand(colors: colors, seed: seed, tolerance: options.wandTolerance,
                                              contiguous: options.wandContiguous, antiAlias: options.antiAlias)
            return .comparing(SelectionGesture.combine(mask, with: base, mode: mode), with: base)
        }
    }

    func matchSelection(similar: Bool, in ctx: any ToolContext) {
        guard let colors = SelectionGesture.colors(ctx, allLayers: true) else { return }
        let tolerance = ctx.options.selection.wandTolerance
        submit(name: similar ? "Similar" : "Grow", in: ctx) { base in
            guard let base else { return .unchanged }
            let colors = try colors()
            try Task.checkCancellation()
            return .comparing(SelectionOps.match(base, colors: colors, tolerance: tolerance, contiguous: !similar), with: base)
        }
    }

    private func submit(name: String? = nil, in ctx: any ToolContext, _ operation: @escaping @Sendable (Selection?) throws -> SelectionChange) {
        edits.beginGesture(in: ctx)
        edits.submit(.init(preview: (), canRunInline: ctx.document.size.area <= SelectionGesture.inlineColorArea,
                           name: name, operation: operation), in: ctx)
    }

    func keyDown(_ key: ToolKey, modifiers: ToolModifiers, _ ctx: any ToolContext) -> Bool {
        guard key == .escape, hasPendingState else { return false }
        cancelPending(ctx)
        return true
    }

    func commitPending(_ ctx: any ToolContext) { edits.finish(in: ctx) }
    func cancelPending(_ ctx: any ToolContext) { edits.cancel() }
}

public extension SelectionOptions {
    /// Quick Selection's brush diameters in document pixels, for the tool, its Size field and the bracket keys.
    static let quickSelectionDiameters: ClosedRange<Double> = 1...2048
}

@MainActor
final class QuickSelectionTool: Tool {
    let id = ToolID.quickSelection
    private struct Stroke {
        let flood: QuickSelectionFlood
        let size: IntSize
        let runsInline: Bool
        /// Where the pointer went and no flood has started for yet.
        var queued: [QuickSelectionFlood.Segment]
        /// What the worker is flooding.
        var running: [QuickSelectionFlood.Segment] = []
        var last: CGPoint
        /// Revision of the selection this stroke last wrote, to notice changes made by anything else.
        var written: UInt64?
        var changed = false
        var released = false
    }
    private var stroke: Stroke?
    private let work = SelectionWork()

    var hasPendingState: Bool { stroke != nil }
    var isReleased: Bool { stroke?.released == true }

    func cursor(_ ctx: any ToolContext) -> ToolCursor {
        .brush(diameter: diameter(ctx.options.selection.quickSelectionDiameter))
    }

    func mouseDown(_ e: ToolEvent, _ ctx: any ToolContext) {
        commitPending(ctx)
        let options = ctx.options.selection
        guard let colors = SelectionGesture.colors(ctx, allLayers: options.quickSelectionSampleAllLayers) else { return }
        // New adds too: a selection is usually built from several strokes.
        let mode = SelectionMode(starting: e.modifiers, fallback: options.mode == .replace ? .add : options.mode)
        let base = ctx.document.selection, size = ctx.document.size
        var state = Stroke(flood: QuickSelectionFlood(size: size, colors: colors, base: base, mode: mode,
                                                      diameter: diameter(options.quickSelectionDiameter)),
                           size: size, runsInline: size.area <= SelectionGesture.inlineColorArea,
                           queued: [], last: e.location, written: base?.revision)
        if mode == .intersect, base != nil {
            // Intersecting starts from nothing and grows with the brush.
            ctx.document.selection = nil
            state.written = nil
            state.changed = true
            ctx.invalidate(base?.bounds)
            ctx.invalidateOverlay()
        }
        stroke = state
        mouseDragged(e, ctx)
    }

    func mouseDragged(_ e: ToolEvent, _ ctx: any ToolContext) {
        guard let state = stroke, !state.released else { return }
        stroke?.queued.append(.init(from: state.last, to: e.location))
        stroke?.last = e.location
        advance(ctx)
    }

    func mouseUp(_ e: ToolEvent, _ ctx: any ToolContext) {
        guard stroke?.released == false else { return }
        mouseDragged(e, ctx)
        stroke?.released = true
        if !work.isRunning { commitPending(ctx) }
    }

    /// Floods what is queued, one batch at a time, and shows the result.
    private func advance(_ ctx: any ToolContext) {
        guard !work.isRunning, stroke?.queued.isEmpty == false, resume(ctx), let state = stroke else { return }
        stroke?.queued = []
        let flood = state.flood, segments = state.queued
        if state.runsInline {
            do { try flood.run(segments) } catch { return fail(error, ctx) }
            return publish(ctx)
        }
        stroke?.running = segments
        work.start(in: ctx, operation: {
            try flood.run(segments)
            return .unchanged
        }) { [weak self] outcome, ctx in
            guard let self, stroke?.flood === flood else { return }
            stroke?.running = []
            switch outcome {
            case .success: publish(ctx)
            case .failure(let error): return fail(error, ctx)
            // The document changed meanwhile. Flood again from the selection it has now.
            case nil: stroke?.queued.insert(contentsOf: segments, at: 0)
            }
            if stroke?.queued.isEmpty == false { advance(ctx) }
            else if stroke?.released == true { commitPending(ctx) }
        }
    }

    /// Whether the stroke can go on in the document as it is now. Ends it if not.
    private func resume(_ ctx: any ToolContext) -> Bool {
        guard let state = stroke else { return false }
        guard ctx.document.size == state.size else {
            // Canvas size, crop or rotation mid-stroke: the sampled colors no longer line up. That command
            // recorded the selection so far; the stroke ends.
            stroke = nil
            return false
        }
        if ctx.document.selection?.revision != state.written {
            // Deselect, Select All, undo… changed the selection mid-stroke: continue from what it is now
            // instead of writing the stroke's old base back.
            state.flood.restart(from: ctx.document.selection)
            stroke?.written = ctx.document.selection?.revision
            stroke?.changed = false
        }
        return true
    }

    private func publish(_ ctx: any ToolContext) {
        guard let (selection, dirty) = stroke?.flood.takeResult() else { return }
        ctx.document.selection = selection
        stroke?.written = selection?.revision
        stroke?.changed = true
        ctx.invalidate(dirty)
        ctx.invalidateOverlay()
    }

    private func fail(_ error: any Error, _ ctx: any ToolContext) {
        cancelPending(ctx)
        if !(error is CancellationError) { ctx.showMessage("\(error)") }
    }

    func keyDown(_ key: ToolKey, modifiers: ToolModifiers, _ ctx: any ToolContext) -> Bool {
        guard key == .escape, hasPendingState else { return false }
        cancelPending(ctx)
        return true
    }

    /// Finishes the flood on the calling thread, so a command sees the selection the brush made.
    func commitPending(_ ctx: any ToolContext) {
        guard let state = stroke else { return }
        work.cancel()
        let rest = state.running + state.queued
        stroke?.running = []
        stroke?.queued = []
        if !rest.isEmpty, resume(ctx) {
            do { try state.flood.run(rest) } catch { return fail(error, ctx) }
            publish(ctx)
        }
        guard let changed = stroke?.changed else { return }
        stroke = nil
        if changed { ctx.commit(id.displayName) }
    }

    func cancelPending(_ ctx: any ToolContext) {
        work.cancel()
        guard let state = stroke else { return }
        stroke = nil
        if state.changed {
            ctx.revert()
            ctx.invalidateOverlay()
        }
    }

    private func diameter(_ value: Double) -> Double {
        let range = SelectionOptions.quickSelectionDiameters
        return value.isFinite ? clamp(value, range.lowerBound, range.upperBound) : 20
    }
}

/// The region one Quick Selection stroke has flooded, and the selection it makes. One thread works on it at a time.
private final class QuickSelectionFlood: Sendable {
    struct Segment: Sendable {
        let from: CGPoint, to: CGPoint
    }

    private struct State {
        /// Built by the first flood.
        var source: SelectionColors?
        /// Pixels the brush has flooded so far (canvas-sized).
        var region: [UInt8] = []
        /// The selection the stroke adds to (or subtracts from).
        var base: Selection?
        /// The selection with the stroke so far.
        var selection: Selection?
        /// Flooded pixels not in `selection` yet.
        var flooded: IntRect?
        /// Changes to `selection` that haven't been taken.
        var changed: IntRect?
    }

    private let size: IntSize
    private let mode: SelectionMode
    private let diameter: Double
    private let colors: @Sendable () throws -> SelectionColors
    private let state: Mutex<State>

    init(size: IntSize, colors: @escaping @Sendable () throws -> SelectionColors, base: Selection?, mode: SelectionMode, diameter: Double) {
        self.size = size
        self.colors = colors
        self.mode = mode
        self.diameter = diameter
        // Intersecting starts from nothing and grows with the brush.
        state = Mutex(State(base: base, selection: mode == .intersect ? nil : base))
    }

    /// Starts over from a selection something else made.
    func restart(from selection: Selection?) {
        state.withLock { $0 = State(source: $0.source, base: selection, selection: selection) }
    }

    /// The selection and the area that changed since the last call, or nil when nothing did.
    func takeResult() -> (Selection?, IntRect)? {
        state.withLock { state in
            guard let changed = state.changed else { return nil }
            state.changed = nil
            return (state.selection.flatMap { $0.isEmpty ? nil : $0 }, changed)
        }
    }

    /// Floods along `segments`. A run that was cancelled can be repeated: what it had flooded is kept.
    func run(_ segments: [Segment]) throws {
        try state.withLock { state in
            let source = try state.source ?? colors()
            state.source = source
            if state.region.isEmpty { state.region = [UInt8](repeating: 0, count: size.area) }
            let seedTolerance = 48 * source.codesPerByte, edgeTolerance = 24 * source.codesPerByte
            let bounds = IntRect(size: size), budget = Double(max(size.width, size.height)) * 2
            for segment in segments {
                let movement = segment.to - segment.from
                let steps = max(1, Int((min(movement.length, budget) / max(diameter / 4, 1)).rounded(.up)))
                for part in 1...steps {
                    let center = segment.from + movement * (Double(part) / Double(steps))
                    for seed in seedPoints(center) where bounds.contains(seed) {
                        let index = seed.y * size.width + seed.x
                        guard state.region[index] == 0 else { continue }
                        try Task.checkCancellation()
                        state.region[index] = 255
                        let reference = source[index]
                        let area = source.flood(from: [index], into: &state.region) { previous, next in
                            // Bound the region by both the seed color and the local image gradient.
                            SelectionColors.distance(source[next], reference) <= seedTolerance
                                && SelectionColors.distance(source[next], source[previous]) <= edgeTolerance
                        }
                        state.flooded = state.flooded.union(area)
                    }
                }
            }
            if let flooded = state.flooded {
                state.flooded = nil
                if apply(flooded, &state) { state.changed = state.changed.union(flooded) }
            }
        }
    }

    /// Writes the stroke's result inside `dirty` into its selection. Only pixels the brush newly flooded can change, so
    /// the rest of a large selection isn't rescanned.
    private func apply(_ dirty: IntRect, _ state: inout State) -> Bool {
        var selection = state.selection ?? Selection(size: size)
        state.selection = nil  // Edit the mask without a second reference to its storage.
        var changed = false
        let empty: [UInt8] = []
        let baseData = state.base?.mask.data ?? empty
        state.region.withUnsafeBufferPointer { region in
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
        state.selection = selection.isEmpty ? nil : selection
        return changed
    }

    private func seedPoints(_ center: CGPoint) -> [IntPoint] {
        let r = diameter * 0.32
        return [center.intPoint, (center + CGPoint(x: -r, y: 0)).intPoint, (center + CGPoint(x: r, y: 0)).intPoint,
                (center + CGPoint(x: 0, y: -r)).intPoint, (center + CGPoint(x: 0, y: r)).intPoint]
    }
}
