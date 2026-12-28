import ChromaCore
import Dispatch
import os
import Synchronization

/// One stroke's serial rasterizer and mailbox. The worker owns its path, coverage and
/// destination. Published tiles are copy-on-write snapshots, including for GPU readers.
final class BrushWorker: Sendable {
    private static let signpost = OSSignposter(subsystem: "com.bsuite.chroma", category: "input")

    struct Batch: Sendable {
        var dirty: IntRect
        var timestamp: Double = 0
        var tiles: [TileCoord: Tile] = [:]
        var removed: Set<TileCoord> = []
        var mask: LayerMask?

        mutating func merge(_ newer: Self) {
            dirty = dirty.union(newer.dirty)
            timestamp = newer.timestamp
            for coord in newer.removed { tiles[coord] = nil }
            removed.formUnion(newer.removed)
            removed.subtract(newer.tiles.keys)
            tiles.merge(newer.tiles) { _, tile in tile }
            if let mask = newer.mask { self.mask = mask }
        }

        func apply(to layer: inout Layer) {
            if let mask {
                PaintImage.mask(mask).apply(to: &layer)
            } else {
                layer.withPixels { raster in
                    for coord in removed { raster.surface.setTile(nil, at: coord) }
                    for (coord, tile) in tiles { raster.surface.setTile(tile, at: coord) }
                }
            }
        }
    }

    private struct State {
        let stroke: BrushStroke
        var layer: Layer
        var drainedDirty: IntRect?
        var drainedTiles: Set<TileCoord> = []

        mutating func apply(_ input: BrushStroke.Input, finishing: Bool, shouldContinue: () -> Bool) -> Batch? {
            stroke.accept(input)
            var changed: Set<TileCoord> = []
            var dirty = stroke.apply(to: &layer, finishing: finishing, changedTile: { changed.insert($0) },
                                     shouldContinue: shouldContinue)
            guard shouldContinue() else { return nil }
            if finishing && stroke.needsExactFinalization && !input.isFinal {
                // The main actor is waiting for the terminal update. Intermediate snapshots
                // would retain the working tiles and force the next queued dab to copy them.
                drainedDirty = drainedDirty.union(dirty)
                drainedTiles.formUnion(changed)
                return nil
            }
            if input.isFinal {
                stroke.finalizeExactPreview(in: &layer) { coord, region in
                    changed.insert(coord)
                    dirty = dirty.union(region)
                }
                if let drainedDirty {
                    dirty = dirty.union(drainedDirty)
                    changed.formUnion(drainedTiles)
                }
            }
            guard let dirty, shouldContinue() else { return nil }
            if stroke.destination.isMask { return Batch(dirty: dirty, mask: layer.mask) }
            guard let raster = layer.raster else { return nil }
            var tiles: [TileCoord: Tile] = [:]
            var removed: Set<TileCoord> = []
            tiles.reserveCapacity(changed.count)
            for coord in changed {
                if let tile = raster.surface.tiles[coord] { tiles[coord] = tile }
                else { removed.insert(coord) }
            }
            return Batch(dirty: dirty, tiles: tiles, removed: removed)
        }
    }

    struct Update: Sendable {
        var tail: (deadline: ContinuousClock.Instant, pixels: BrushStroke.Tail)?
        var batch: Batch?
        var finishedAt: BrushSample?
        var failure: String?
        var exactDidChange: Bool?
    }

    let settings: BrushSettings
    private let state: Mutex<State>
    private let draining = Atomic<Bool>(false)
    private let worker = BrushRasterWorker<Update> { pending, next in
        pending.tail = next.tail
        if let batch = next.batch {
            if pending.batch == nil { pending.batch = batch } else { pending.batch?.merge(batch) }
        }
        if let end = next.finishedAt {
            pending.finishedAt = end
            pending.exactDidChange = next.exactDidChange
        }
        if let failure = next.failure { pending.failure = failure }
    }

    init(destination: PaintDestination, settings: BrushSettings, start: BrushSample,
         shape: BrushTipShape, ink: BrushStroke.Ink, layer: Layer) {
        self.settings = settings
        let stroke = BrushStroke(destination: destination, settings: settings, start: start, shape: shape, ink: ink)
        state = Mutex(State(stroke: stroke, layer: layer))
    }

    func submit(_ input: BrushStroke.Input, timestamp: Double, notify: @escaping @MainActor @Sendable () -> Void) {
        worker.submit({ [self] in
            var update = render(input)
            update?.batch?.timestamp = timestamp
            return update
        }, notify: notify)
    }

    func previewTail(to sample: BrushSample, deadline: ContinuousClock.Instant,
                     notify: @escaping @MainActor @Sendable () -> Void) {
        worker.submit({ [self] in
            guard !draining.load(ordering: .relaxed),
                  let tail = state.withLock({ $0.stroke.previewTail(to: sample, in: $0.layer) }) else { return nil }
            return Update(tail: (deadline, tail))
        }, notify: notify)
    }

    private func render(_ input: BrushStroke.Input) -> Update? {
        let interval = Self.signpost.beginInterval("rasterize brush batch")
        defer { Self.signpost.endInterval("rasterize brush batch", interval) }
        let (batch, finishedAt, failure, exactDidChange) = state.withLock { state -> (Batch?, BrushSample?, String?, Bool?) in
            let batch = state.apply(input, finishing: draining.load(ordering: .relaxed)) {
                !worker.isCancelled
            }
            if let failure = state.stroke.failure { return (nil, nil, failure, nil) }
            if input.isFinal { return (batch, state.stroke.endpoint, nil, state.stroke.exactDidChange) }
            return (batch, nil, nil, nil)
        }
        guard batch != nil || finishedAt != nil || failure != nil else { return nil }
        return Update(batch: batch, finishedAt: finishedAt, failure: failure, exactDidChange: exactDidChange)
    }

    /// Give queued work the finish budget before submitting the terminal sample.
    func beginDraining() { draining.store(true, ordering: .relaxed) }

    /// Used by the synchronous commit boundary. Only queue work can rasterize.
    func drain() { worker.drain() }

    func takeUpdates() -> Update { worker.take() ?? Update() }

    /// A Mixer Brush reads its reservoirs after the terminal update. Other strokes keep the ordinary mailbox.
    func mixerResidue() -> MixerBrushInk.Residue? { state.withLock { $0.stroke.mixerResidue } }

    func cancel() { worker.cancel() }
}
