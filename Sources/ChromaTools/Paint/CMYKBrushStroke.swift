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
        var previousEndpoint: BrushSample?
        var sampledSource: CMYKSampleJob?
        var changed = false
        var weights: [TileCoord: InkCoverageTile] = [:]

        mutating func apply(_ input: Input, layer: LayerID, cancelled: () -> Bool) -> IntRect? {
            var dabs: [BrushSample] = []
            var input = input
            if case .start = input {
                if let predecessor {
                    let result = predecessor.result()
                    if predecessor.layer == layer {
                        base = result.raster
                        raster = base
                    }
                    previousEndpoint = result.endpoint
                    self.predecessor = nil
                }
                if let sampledSource {
                    source = sampledSource.value()
                    self.sampledSource = nil
                }
                let start = path.latest
                if start.constrainsLine, let anchor = previousEndpoint, !anchor.hasSamePathPoint(as: start) {
                    path = BrushPath(start: anchor, settings: tips.settings)
                    input = .start(lineTo: start)
                }
                dabs.append(path.latest)
            }
            let settings = tips.settings
            let flow = Float(clamp(settings.flow, 0, 1))
            let opacity = Float(clamp(settings.opacity, 0, 1))
            guard flow > 0, opacity > 0, erase || source.alpha > 0 else { return nil }
            path.accept(input, shape: tips.shape, into: &dabs)
            var dirty: IntRect?
            let format = base.format
            for dab in dabs {
                let tip = tips.footprint(dab)
                let rect = tip.rect.intersection(bounds)
                let cap = opacity * (settings.pressureControlsOpacity ? dab.pressure : 1)
                guard !rect.isEmpty, cap > 0, !cancelled() else { continue }
                let dab = InkDab(tip: tip, source: source, selection: selection, cap: cap,
                                 flow: flow, erase: erase, locked: locked)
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
        var finishedAt: BrushSample?
    }

    let layer: LayerID
    private let deferred: Bool
    private let state: Mutex<State>
    private let worker = BrushRasterWorker<Update> { pending, next in
        if let raster = next.raster { pending.raster = raster }
        if let dirty = next.dirty { pending.dirty = pending.dirty.union(dirty) }
        pending.started = pending.started || next.started
        if let endpoint = next.finishedAt { pending.finishedAt = endpoint }
    }
    private static let signpost = OSSignposter(subsystem: "com.bsuite.chroma", category: "input")

    init(layer: LayerID, base: CMYKRaster, bounds: IntRect, selection: Selection?, source: CMYKSample,
         locked: Bool, erase: Bool, settings: BrushSettings, shape: BrushTipShape, start: BrushSample,
         previousEndpoint: BrushSample?, deferred: Bool,
         predecessor: CMYKBrushStroke?, sampledSource: CMYKSampleJob?) {
        self.layer = layer
        self.deferred = deferred || predecessor != nil || sampledSource != nil
        state = Mutex(State(path: BrushPath(start: start, settings: settings), tips: BrushTipCache(settings: settings, shape: shape),
                            bounds: bounds, base: base, raster: base, selection: selection, source: source, locked: locked, erase: erase,
                            predecessor: predecessor, previousEndpoint: previousEndpoint, sampledSource: sampledSource))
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
            let dirty = state.apply(input, layer: layer) { worker.isCancelled }
            var update = Update()
            if case .start = input { update.started = true }
            if input.isFinal { update.finishedAt = state.path.latest }
            if let dirty { update.raster = state.raster; update.dirty = dirty }
            return dirty != nil || update.started || input.isFinal ? update : nil
        }
    }

    /// Called on the serial raster queue after this stroke's finish input.
    private func result() -> (raster: CMYKRaster, endpoint: BrushSample?) {
        state.withLock { state in
            (state.raster, state.changed ? state.path.latest : state.previousEndpoint)
        }
    }

    func takeUpdate() -> Update { worker.take() ?? Update() }
    func drain() { worker.drain() }
    func cancel() { worker.cancel() }
}
