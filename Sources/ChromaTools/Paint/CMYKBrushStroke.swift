import ChromaCore
import Dispatch
import os
import Synchronization

/// Owns one stroke's path, accumulated weights and COW raster. Input and publication
/// have separate locks so a pointer event never waits on a tile being rasterized.
final class CMYKBrushStroke: Sendable {
    typealias Input = BrushStroke.Input

    private struct State {
        var path: BrushPath
        var tips: BrushTipCache
        let bounds: IntRect
        var base: CMYKRaster
        var raster: CMYKRaster
        let selection: Selection?
        var source: CMYKSample
        let locked: Bool
        let erase: Bool
        var predecessor: CMYKBrushStroke?
        var sampledSource: CMYKSampleJob?
        var changed = false
        var weights: [TileCoord: InkCoverageTile] = [:]

        mutating func apply(_ input: Input, cancelled: () -> Bool) -> IntRect? {
            var dabs: [BrushSample] = []
            if case .start = input {
                if let predecessor {
                    base = predecessor.finalRaster()
                    raster = base
                    self.predecessor = nil
                }
                if let sampledSource {
                    source = sampledSource.value()
                    self.sampledSource = nil
                }
                dabs.append(path.latest)
            }
            path.accept(input, shape: tips.shape, into: &dabs)
            guard erase || source.alpha > 0 else { return nil }
            var dirty: IntRect?
            let settings = tips.settings
            let format = base.format
            for dab in dabs {
                let tip = tips.footprint(dab)
                let rect = tip.rect.intersection(bounds)
                let cap = Float(clamp(settings.opacity, 0, 1)) * (settings.pressureControlsOpacity ? dab.pressure : 1)
                guard !rect.isEmpty, !cancelled() else { continue }
                let dab = InkDab(tip: tip, source: source, selection: selection, cap: cap,
                                 flow: Float(clamp(settings.flow, 0, 1)), erase: erase, locked: locked)
                let local = rect.offset(by: .zero - base.offset)
                for coord in TiledSurface.tileCoords(covering: local) where weights[coord] == nil {
                    weights[coord] = InkCoverageTile()
                }
                let accumulators = weights, originals = base.tiles
                let before = raster.revision
                raster.editIndependentTiles(in: rect) { coord, tileRect, tile in
                    guard let coverage = accumulators[coord] else { return false }
                    return dab.stamp(in: rect.intersection(tileRect), tileRect: tileRect, original: originals[coord],
                                     format: format, coverage: coverage, tile: &tile)
                }
                if before != raster.revision { dirty = dirty.union(rect) }
            }
            if dirty != nil { changed = true }
            return dirty
        }
    }

    struct Update: Sendable {
        var raster: CMYKRaster?
        var dirty: IntRect?
        var started = false
        var finished = false
    }

    let layer: LayerID
    private let deferred: Bool
    private let state: Mutex<State>
    private let worker = BrushRasterWorker<Update> { pending, next in
        if let raster = next.raster { pending.raster = raster }
        if let dirty = next.dirty { pending.dirty = pending.dirty.union(dirty) }
        pending.started = pending.started || next.started
        pending.finished = pending.finished || next.finished
    }
    private static let signpost = OSSignposter(subsystem: "com.bsuite.chroma", category: "input")

    init(layer: LayerID, base: CMYKRaster, bounds: IntRect, selection: Selection?, source: CMYKSample,
         locked: Bool, erase: Bool, settings: BrushSettings, shape: BrushTipShape, start: BrushSample, deferred: Bool,
         predecessor: CMYKBrushStroke?, sampledSource: CMYKSampleJob?) {
        self.layer = layer
        self.deferred = deferred || predecessor != nil || sampledSource != nil
        state = Mutex(State(path: BrushPath(start: start, settings: settings), tips: BrushTipCache(settings: settings, shape: shape),
                            bounds: bounds, base: base, raster: base, selection: selection, source: source, locked: locked, erase: erase,
                            predecessor: predecessor, sampledSource: sampledSource))
    }

    @MainActor func submit(_ input: Input, notify: @escaping @MainActor @Sendable () -> Void) {
        if deferred {
            worker.submit({ [self] in render(input) }, notify: notify)
        } else if let update = render(input), worker.put(update) { notify() }
    }

    private func render(_ input: Input) -> Update? {
        let interval = Self.signpost.beginInterval("rasterize CMYK brush")
        defer { Self.signpost.endInterval("rasterize CMYK brush", interval) }
        return state.withLock { state in
            let dirty = state.apply(input) { worker.isCancelled }
            var update = Update()
            if case .start = input { update.started = true }
            if case .finish = input { update.finished = true }
            if let dirty { update.raster = state.raster; update.dirty = dirty }
            return dirty != nil || update.started || update.finished ? update : nil
        }
    }

    /// Called on the serial raster queue after this stroke's finish input.
    private func finalRaster() -> CMYKRaster {
        state.withLock { $0.changed ? $0.raster : $0.base }
    }

    func takeUpdate() -> Update { worker.take() ?? Update() }
    func drain() { worker.drain() }
    func cancel() { worker.cancel() }
}
