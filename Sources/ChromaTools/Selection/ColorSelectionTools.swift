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
        edits.cancelLatest()
        return true
    }

    func commitPending(_ ctx: any ToolContext) { edits.finish(in: ctx) }
    func cancelPending(_ ctx: any ToolContext) { edits.cancel() }
}

public extension SelectionOptions {
    /// Quick Selection's brush diameters in document pixels, for the tool, its Size field and the bracket keys.
    static let quickSelectionDiameters: ClosedRange<Double> = 1...2048
}

/// Strokes queue behind the one that is flooding. Each starts from the selection the one before it made and is a step of
/// its own.
@MainActor
final class QuickSelectionTool: Tool {
    let id = ToolID.quickSelection
    private struct Stroke {
        let flood: QuickSelectionFlood
        let size: IntSize
        let runsInline: Bool
        /// Where the pointer went and no flood has started for yet.
        var queued: [QuickSelectionFlood.Segment] = []
        /// What the worker is flooding.
        var running: [QuickSelectionFlood.Segment] = []
        var last: CGPoint
        /// Whether it is this stroke's turn and it has its base.
        var started = false
        /// Revision of the selection this stroke last wrote, to notice changes made by anything else.
        var written: UInt64?
        var changed = false
        var released = false
    }
    /// In input order. Only the first floods and shows its result, and only the last can be under the pointer.
    private var strokes: [Stroke] = []
    private let work = SelectionWork()

    var hasPendingState: Bool { !strokes.isEmpty }
    /// Whether a stroke is under the pointer.
    var isStroking: Bool { strokes.last?.released == false }

    func cursor(_ ctx: any ToolContext) -> ToolCursor {
        .brush(diameter: diameter(ctx.options.selection.quickSelectionDiameter))
    }

    func mouseDown(_ e: ToolEvent, _ ctx: any ToolContext) {
        release(ctx)
        let options = ctx.options.selection
        guard let colors = SelectionGesture.colors(ctx, allLayers: options.quickSelectionSampleAllLayers) else { return }
        // New adds too: a selection is usually built from several strokes.
        let mode = SelectionMode(starting: e.modifiers, fallback: options.mode == .replace ? .add : options.mode)
        let size = ctx.document.size
        strokes.append(Stroke(flood: QuickSelectionFlood(size: size, colors: colors, mode: mode,
                                                         diameter: diameter(options.quickSelectionDiameter)),
                              size: size, runsInline: size.area <= SelectionGesture.inlineColorArea, last: e.location))
        mouseDragged(e, ctx)
    }

    func mouseDragged(_ e: ToolEvent, _ ctx: any ToolContext) {
        guard let last = strokes.indices.last, !strokes[last].released else { return }
        strokes[last].queued.append(.init(from: strokes[last].last, to: e.location))
        strokes[last].last = e.location
        advance(ctx)
    }

    func mouseUp(_ e: ToolEvent, _ ctx: any ToolContext) {
        mouseDragged(e, ctx)
        release(ctx)
    }

    private func release(_ ctx: any ToolContext) {
        guard let last = strokes.indices.last, !strokes[last].released else { return }
        strokes[last].released = true
        advance(ctx)
    }

    /// Floods what is queued, one batch at a time, shows the result and goes on to the next stroke.
    private func advance(_ ctx: any ToolContext) {
        while !work.isRunning, let stroke = strokes.first {
            guard !stroke.queued.isEmpty else {
                guard stroke.released else { return }
                commitFirst(ctx)
                continue
            }
            guard resume(ctx) else { continue }
            if stroke.runsInline { floodFirst(ctx) } else { startFirst(ctx) }
        }
    }

    private func startFirst(_ ctx: any ToolContext) {
        let flood = strokes[0].flood, segments = strokes[0].queued
        strokes[0].queued = []
        strokes[0].running = segments
        work.start(in: ctx, operation: {
            try flood.run(segments)
            return .unchanged
        }) { [weak self] outcome, ctx in
            guard let self, strokes.first?.flood === flood else { return }
            strokes[0].running = []
            switch outcome {
            case .success: publish(ctx)
            case .failure(let error): fail(error, ctx)
            // The document changed meanwhile. Flood again from the selection it has now.
            case nil: strokes[0].queued.insert(contentsOf: segments, at: 0)
            }
            advance(ctx)
        }
    }

    private func floodFirst(_ ctx: any ToolContext) {
        let segments = strokes[0].queued
        strokes[0].queued = []
        do { try strokes[0].flood.run(segments) } catch { return fail(error, ctx) }
        publish(ctx)
    }

    /// Whether the first stroke can go on in the document as it is now. Drops it if not.
    private func resume(_ ctx: any ToolContext) -> Bool {
        guard ctx.document.size == strokes[0].size else {
            // Canvas size, crop or rotation since the press: the sampled colors no longer line up. That command
            // recorded the selection so far; the stroke ends.
            strokes.removeFirst()
            return false
        }
        let base = ctx.document.selection
        if !strokes[0].started {
            strokes[0].started = true
            strokes[0].written = base?.revision
            if strokes[0].flood.start(from: base) {
                ctx.document.selection = nil
                strokes[0].written = nil
                strokes[0].changed = true
                ctx.invalidate(base?.bounds)
                ctx.invalidateOverlay()
            }
        } else if base?.revision != strokes[0].written {
            // Deselect, Select All, undo… changed the selection mid-stroke: continue from what it is now
            // instead of writing the stroke's old base back.
            strokes[0].flood.restart(from: base)
            strokes[0].written = base?.revision
            strokes[0].changed = false
        }
        return true
    }

    private func publish(_ ctx: any ToolContext) {
        guard let (selection, dirty) = strokes.first?.flood.takeResult() else { return }
        ctx.document.selection = selection
        strokes[0].written = selection?.revision
        strokes[0].changed = true
        ctx.invalidate(dirty)
        ctx.invalidateOverlay()
    }

    /// Drops the first stroke. The ones behind it go on without it.
    private func fail(_ error: any Error, _ ctx: any ToolContext) {
        if strokes.removeFirst().changed {
            ctx.revert()
            ctx.invalidateOverlay()
        }
        if !(error is CancellationError) { ctx.showMessage("\(error)") }
    }

    /// Only the first stroke can have published a preview. Escape drops the newest and lets earlier ones finish.
    func keyDown(_ key: ToolKey, modifiers: ToolModifiers, _ ctx: any ToolContext) -> Bool {
        guard key == .escape, hasPendingState else { return false }
        if strokes.count > 1 { strokes.removeLast() } else { cancelPending(ctx) }
        return true
    }

    /// Finishes every stroke on the calling thread, in order, so a command sees the selection the brush made.
    func commitPending(_ ctx: any ToolContext) {
        while !strokes.isEmpty { finishFirst(ctx) }
    }

    /// Before a step in the history: finishes the released strokes. Undo has nothing to finish when a stroke is alone. What
    /// is left is for the caller to cancel.
    func finishReleased(undoing: Bool, _ ctx: any ToolContext) {
        guard !undoing || strokes.count > 1 else { return }
        while strokes.first?.released == true { finishFirst(ctx) }
    }

    private func finishFirst(_ ctx: any ToolContext) {
        work.cancel()
        strokes[0].queued.insert(contentsOf: strokes[0].running, at: 0)
        strokes[0].running = []
        if !strokes[0].queued.isEmpty {
            guard resume(ctx) else { return }
            let flood = strokes[0].flood
            floodFirst(ctx)
            guard strokes.first?.flood === flood else { return }
        }
        commitFirst(ctx)
    }

    private func commitFirst(_ ctx: any ToolContext) {
        if strokes.removeFirst().changed { ctx.commit(id.displayName) }
    }

    func cancelPending(_ ctx: any ToolContext) {
        work.cancel()
        let changed = strokes.first?.changed == true
        strokes.removeAll()
        if changed {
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

    init(size: IntSize, colors: @escaping @Sendable () throws -> SelectionColors, mode: SelectionMode, diameter: Double) {
        self.size = size
        self.colors = colors
        self.mode = mode
        self.diameter = diameter
        state = Mutex(State())
    }

    /// Takes the selection the stroke adds to. Returns whether the stroke clears it first: intersecting starts from
    /// nothing and grows with the brush.
    func start(from base: Selection?) -> Bool {
        let clears = mode == .intersect && base != nil
        state.withLock { $0 = State(base: base, selection: clears ? nil : base) }
        return clears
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
