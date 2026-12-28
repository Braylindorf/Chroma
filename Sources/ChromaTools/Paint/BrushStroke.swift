import ChromaCore
import Darwin
import Dispatch
import simd

/// A separate, sparse coverage field for the gesture. Each write is recomputed
/// from the pre-stroke raster, so the same pixel can build up flow within the
/// stroke without compositing several times at full opacity.
final class BrushStroke {
    let destination: PaintDestination
    let settings: BrushSettings
    private var path: BrushPath
    private var dabs: [BrushSample] = []
    private var tip: BrushTipCache
    private let originalRaster: RasterContent?
    private let flow: Float
    private let opacity: Float
    private let loadsMixerBrush: Bool
    private var hasVariableInk: Bool
    private var coverage: [TileCoord: CoverageTile] = [:]
    /// Read only by a short-lived tail draft. Clone each tile on first use.
    private var previewBase: [TileCoord: CoverageTile]?
    private var toneTiles: [TileCoord: ToneTile] = [:]
    private let exactCoverage: Exact16StrokeCoverage?
    private var failedToKeepCoverage = false
    private let exactLive: Exact16LiveStroke?
    private var exactPreviewTiles: Set<TileCoord> = []
    private(set) var exactDidChange: Bool?
    private var ink: Ink
    private var workingRaster: RasterContent?
    private var healingComposite: HealingComposite?
    private var mixerComposite: (any CompositeBandSource)?

    enum Ink: Sendable {
        case fixed(DabInk)
        indirect case bounded(Ink)
        case blur(PaintImage, strength: Float, sharpen: Bool)
        case preciseBlur(Exact16CompositeSamples?, strength: Float, sharpen: Bool)
        case preciseClone(Exact16CompositeSamples, offset: IntPoint)
        case preciseHeal(Exact16CompositeSamples?, donor: IntPoint?, mode: HealingBrushMode)
        case smudge(SmudgeInk)
        case heal(PaintImage)
        case healWithSource(HealingBrushInk)
        case sampled(SampledBrushInk)
        case deferred(@Sendable () -> Ink)
        case unavailable

        var compositeFailed: Bool {
            switch self {
            case .fixed(.clone(let image, _, _)), .blur(let image, _, _), .heal(let image): image.failed
            case .smudge(let smudge): smudge.merged?.failed == true
            default: false
            }
        }
    }

    init(destination: PaintDestination, settings: BrushSettings, start: BrushSample,
         shape: BrushTipShape, ink: Ink) {
        self.destination = destination
        self.settings = settings
        if case .bounded(let exact) = ink {
            self.ink = exact
            switch exact {
            case .smudge:
                let field = Exact16StrokeCoverage(variable: true)
                exactCoverage = field
                exactLive = Exact16LiveStroke(destination: destination, field: field)
            case .preciseHeal:
                exactCoverage = Exact16StrokeCoverage(variable: true)
                exactLive = nil
            default:
                exactCoverage = Exact16StrokeCoverage()
                exactLive = nil
            }
        } else {
            self.ink = ink
            exactCoverage = nil
            exactLive = nil
        }
        self.tip = BrushTipCache(settings: settings, shape: shape)
        self.path = BrushPath(start: start, settings: settings)
        self.flow = Float(clamp(settings.flow, 0, 1))
        self.opacity = Float(clamp(settings.opacity, 0, 1))
        if case .smudge(let state) = self.ink, case .reservoir(let mixer) = state.mixer {
            loadsMixerBrush = mixer.loadOnly
        } else {
            loadsMixerBrush = false
        }
        if case .raster(let raster) = destination.original { originalRaster = raster } else { originalRaster = nil }
        switch self.ink {
        case .smudge, .heal, .healWithSource, .preciseHeal: hasVariableInk = true
        default: hasVariableInk = false
        }
        dabs.reserveCapacity(32)
        dabs.append(start)
    }

    enum Input: Sendable {
        case start(lineTo: BrushSample?)
        case drag(BrushSample)
        case pathLine(BrushSample)
        case pathBreak(end: BrushSample, next: BrushSample)
        case finish(BrushSample?, usePreviousPressure: Bool)
        case repeatDab

        var isFinal: Bool {
            if case .finish = self { return true }
            return false
        }
    }

    var endpoint: BrushSample { path.latest }

    func accept(_ input: Input) {
        path.accept(input, shape: tip.shape, into: &dabs)
    }

    struct Tail: Sendable {
        let raster: RasterContent
        let dirty: IntRect
    }

    /// Finish a copy of the pending curve. CoverageTile is a reference type, so lend the
    /// draft its own wrappers for just the affected tiles, sharing their arrays until written.
    func previewTail(to sample: BrushSample, in layer: Layer) -> Tail? {
        guard case .fixed(.paint) = ink, !destination.isMask, exactCoverage == nil, originalRaster != nil,
              !settings.airbrush, settings.diameter <= 256, path.canPreviewTail(to: sample) else { return nil }
        let draft = BrushStroke(destination: destination, settings: settings, start: endpoint, shape: tip.shape, ink: ink)
        draft.dabs.removeAll(keepingCapacity: true)
        draft.path = path
        draft.accept(.finish(sample, usePreviousPressure: false))
        // Cap speculative pixel work, including any new tip kernels, at four tiles' worth.
        let side = Int(max(1, settings.diameter).rounded(.up)) + 3
        guard !draft.dabs.isEmpty, draft.dabs.count * side * side <= 4 * Tile.size * Tile.size else { return nil }
        draft.previewBase = coverage
        var copy = layer
        guard let dirty = draft.apply(to: &copy), let raster = copy.raster else { return nil }
        return Tail(raster: raster, dirty: dirty)
    }

    var mixerResidue: MixerBrushInk.Residue? {
        guard case .smudge(let state) = ink, case .reservoir(let mixer) = state.mixer else { return nil }
        return mixer.residue
    }

    var hasDabs: Bool { !dabs.isEmpty }
    var needsExactFinalization: Bool { exactCoverage != nil }

    var failure: String? {
        if failedToKeepCoverage { return "Couldn’t keep the retouch stroke’s temporary coverage." }
        if exactLive?.failure == true { return "Couldn’t keep the retouch stroke’s temporary pickup." }
        if case .smudge(let smudge) = ink, smudge.preciseMerged?.failed == true {
            return "Couldn’t sample the precise composite for retouching."
        }
        if ink.compositeFailed { return "Couldn’t sample the composite for this stroke." }
        if case .preciseClone(let samples, _) = ink, samples.failed {
            return "Couldn’t sample the precise composite for the Clone Stamp."
        }
        if case .preciseBlur(let samples, _, _) = ink, samples?.failed == true {
            return "Couldn’t sample the precise composite for retouching."
        }
        if case .preciseHeal(let samples, _, _) = ink, samples?.failed == true {
            return "Couldn’t sample the precise composite for healing."
        }
        return nil
    }

    func apply(to layer: inout Layer, finishing: Bool = false, changedTile: (TileCoord) -> Void = { _ in },
               shouldContinue: () -> Bool = { true }) -> IntRect? {
        guard !dabs.isEmpty else { return nil }
        defer { dabs.removeAll(keepingCapacity: true) }
        guard failure == nil else { return nil }
        if loadsMixerBrush, let sample = dabs.first {
            _ = dabInk(sample, tip: tip.footprint(sample), area: .zero, live: destination.original,
                       shouldContinue: shouldContinue)
            return nil
        }
        guard flow > 0, opacity > 0, !destination.selectionBounds.isEmpty else { return nil }
        if case .deferred(let makeInk) = ink {
            guard shouldContinue(), dabs.contains(where: {
                !tip.footprint($0).rect.intersection(destination.selectionBounds).isEmpty
            }) else { return nil }
            ink = makeInk()
            switch ink {
            case .smudge, .heal, .healWithSource: hasVariableInk = true
            default: break
            }
        }
        if case .unavailable = ink { return nil }

        var dirty: IntRect?
        if destination.isMask {
            if var mask = layer.mask {
                layer.mask = nil
                for dab in dabs {
                    guard !failedToKeepCoverage, shouldContinue() else { break }
                    dirty = dirty.union(stampMask(dab, mask: &mask, shouldContinue: shouldContinue))
                }
                if let dirty { mask.touch(paintRect: dirty) }
                layer.mask = mask
            }
        } else {
            layer.withPixels { raster in
                if case .smudge = ink, raster.surface.format == .rgba8, let originalRaster {
                    // Retain the live pickup at working precision until the stroke ends.
                    var working = workingRaster ?? RasterContent(surface: TiledSurface(format: .rgba16f), offset: raster.offset)
                    workingRaster = nil
                    var updates: [TileCoord: IntRect] = [:]
                    for dab in dabs {
                        guard shouldContinue() else { break }
                        stampPixels(dab, raster: &working, workingOriginal: originalRaster,
                                    finishing: finishing, shouldContinue: shouldContinue) { coord, overlap in
                            updates[coord] = updates[coord].union(overlap)
                        }
                    }
                    for (coord, overlap) in updates {
                        raster.write(working.read(documentRect: overlap), atDocument: overlap.origin)
                        changedTile(coord)
                        dirty = dirty.union(overlap)
                    }
                    workingRaster = working
                } else {
                    for dab in dabs {
                        guard !failedToKeepCoverage, shouldContinue() else { break }
                        stampPixels(dab, raster: &raster, finishing: finishing, shouldContinue: shouldContinue) { coord, overlap in
                            if exactCoverage != nil { exactPreviewTiles.insert(coord) }
                            changedTile(coord)
                            dirty = dirty.union(overlap)
                        }
                    }
                }
            }
        }
        return dirty
    }

    /// Compare the final native bytes for published tiles. A tile restored by a later dab
    /// gets its original version and identity back before the worker commits the stroke.
    func finalizeExactPreview(in layer: inout Layer, restored: (TileCoord, IntRect) -> Void) {
        guard needsExactFinalization, failure == nil else { return }
        if case .mask(let original) = destination.original {
            guard let final = layer.mask else { return }
            let same = final.origin == original.origin && final.buffer == original.buffer
                && final.wordBuffer == original.wordBuffer
            exactDidChange = !same
            if same { destination.original.apply(to: &layer) }
            return
        }
        guard let originalRaster else { return }
        var changes = false
        layer.withPixels { raster in
            for coord in exactPreviewTiles {
                let before = originalRaster.surface.tiles[coord]
                let after = raster.surface.tiles[coord]
                if let before, let after {
                    guard before.storage === after.storage
                        || memcmp(before.storage.baseAddress, after.storage.baseAddress, before.storage.byteCount) == 0 else {
                        changes = true
                        continue
                    }
                } else if after?.uniformPixelBits != 0 && (before != nil || after != nil) {
                    changes = true
                    continue
                }
                raster.surface.setTile(before, at: coord)
                restored(coord, TiledSurface.tileRect(coord).offset(by: raster.offset).intersection(destination.bounds))
            }
        }
        exactDidChange = changes
    }

    private func dabInk(_ sample: BrushSample, tip: BrushFootprint, area: IntRect,
                        live: @autoclosure () -> PaintImage, shouldContinue: () -> Bool) -> DabInk? {
        switch ink {
        case .fixed(let paint):
            if case .clone(let image, let offset, let bounds) = paint, exactCoverage != nil {
                let donor = area.offset(by: offset).intersection(bounds)
                if donor.area <= 8 * Tile.size * Tile.size {
                    let pixels = ContentAwarePixels(rect: donor, image: image)
                    return .pattern { x, y in pixels[x + offset.x, y + offset.y] }
                }
            }
            if case .clone(.composite(let composite), let offset, _) = paint { composite.prepare(area.offset(by: offset)) }
            return paint
        case .blur(let image, let strength, let sharpen):
            return RetouchInk.blurOrSharpen(image, rect: area, canvas: destination.bounds,
                                          strength: strength, sharpen: sharpen)
        case .preciseBlur(let samples, let strength, let sharpen):
            return RetouchInk.preciseBlurOrSharpen(destination.original, composite: samples, area: area,
                                                 canvas: destination.bounds, strength: strength, sharpen: sharpen,
                                                 extended: destination.usesFloat32RGB)
        case .preciseClone(let samples, let offset):
            let donor = area.offset(by: offset).intersection(destination.bounds)
            if donor.area <= 8 * Tile.size * Tile.size {
                let pixels = samples.region(donor)
                return .pattern { x, y in pixels[x + offset.x, y + offset.y] }
            }
            return .pattern { x, y in samples.pixel(x + offset.x, y + offset.y) }
        case .preciseHeal(let samples, let donor, let mode):
            let original = destination.original
            let read: @Sendable (Int, Int) -> SIMD4<Float> = { x, y in
                samples?.pixel(x, y) ?? original.pixel(x, y)
            }
            if let donor {
                let region = area.offset(by: donor).intersection(destination.bounds)
                guard !region.isEmpty else { return nil }
                let healing = HealingBrushInk(donor: donor, mode: mode, merged: nil)
                if region.area <= 8 * Tile.size * Tile.size {
                    let pixels = samples?.region(region) ?? ContentAwarePixels(rect: region, image: original)
                    return healing.dab(to: destination, tip: tip, area: area, source: read,
                                       texture: { pixels[$0, $1] }, backdrop: read)
                }
                return healing.dab(to: destination, tip: tip, area: area, source: read, backdrop: read)
            }
            return SpotHealing.preciseInk(read, tip: tip, area: area, canvas: destination.bounds,
                                          extended: destination.usesFloat32RGB)
        case .heal(let image):
            return SpotHealing.ink(image, tip: tip, area: area, canvas: destination.bounds)
        case .healWithSource(let healing):
            if let makeSource = healing.merged {
                do {
                    if healingComposite == nil { healingComposite = try HealingComposite(makeSource, mode: healing.mode) }
                    guard let healingComposite else { return nil }
                    return try healing.dab(to: destination, tip: tip, area: area, composite: healingComposite,
                                           shouldContinue: shouldContinue)
                } catch {
                    ink = .unavailable
                    return nil
                }
            }
            guard destination.bounds.intersects(area.offset(by: healing.donor)) else { return nil }
            let source = destination.original
            return healing.dab(to: destination, tip: tip, area: area, source: { source.pixel($0, $1) })
        case .sampled(let sampled):
            return sampled.ink
        case .smudge(var smudge):
            if let exactLive {
                exactLive.beginRead()
                defer { exactLive.endRead() }
                do {
                    let result: DabInk?
                    if case .reservoir(var mixer) = smudge.mixer {
                        result = try mixer.preciseDab(footprint: tip, center: sample.position.intPoint,
                                                     canvas: destination.bounds, live: exactLive, initial: smudge.initial,
                                                     composite: smudge.preciseMerged, shouldContinue: shouldContinue)
                        smudge.mixer = .reservoir(mixer)
                    } else {
                        result = try smudge.preciseDab(at: sample.position.intPoint, rect: area, canvas: destination.bounds,
                                                      live: exactLive, shouldContinue: shouldContinue)
                    }
                    ink = .smudge(smudge)
                    return result
                } catch is CancellationError {
                    return nil
                } catch {
                    failedToKeepCoverage = true
                    return nil
                }
            }
            if case .reservoir(var mixer) = smudge.mixer {
                do {
                    if mixerComposite == nil, let source = mixer.merged { mixerComposite = try source() }
                    let result = try mixer.dab(footprint: tip, center: sample.position.intPoint, canvas: destination.bounds,
                                               live: live(), initial: smudge.initial, composite: mixerComposite,
                                               precise: smudge.preciseMerged, shouldContinue: shouldContinue)
                    smudge.mixer = .reservoir(mixer)
                    ink = .smudge(smudge)
                    return result
                } catch {
                    ink = .unavailable
                    return nil
                }
            }
            let result = smudge.dab(at: sample.position.intPoint, rect: area,
                                    canvas: destination.bounds, live: live(), extended: destination.usesFloat32RGB)
            ink = .smudge(smudge)
            return result
        case .bounded, .deferred, .unavailable:
            return nil
        }
    }

    private func footprint(for sample: BrushSample, shouldContinue: () -> Bool) -> BrushFootprint? {
        let footprint = tip.footprint(sample)
        if case .sampled(let sampled) = ink {
            return sampled.footprint(footprint, center: sample.position.intPoint, destination: destination,
                                     shouldContinue: shouldContinue)
        }
        return footprint
    }

    private func stampPixels(_ sample: BrushSample, raster: inout RasterContent,
                             workingOriginal: RasterContent? = nil, finishing: Bool,
                             shouldContinue: () -> Bool, changed: (TileCoord, IntRect) -> Void) {
        guard let footprint = footprint(for: sample, shouldContinue: shouldContinue) else { return }
        let area = footprint.rect.intersection(destination.selectionBounds)
        let cap = opacity * (settings.pressureControlsOpacity ? sample.pressure : 1)
        guard !area.isEmpty, cap > 0,
              let ink = dabInk(sample, tip: footprint, area: area,
                               live: workingOriginal.map { .working(raster, original: $0) } ?? .raster(raster),
                               shouldContinue: shouldContinue) else { return }
        let offset = raster.offset
        let dab = DabRasterizer(destination: destination, footprint: footprint, ink: ink, cap: cap,
                                mode: settings.blendMode, flow: flow, hasVariableInk: hasVariableInk)
        let local = area.offset(by: .zero - offset)
        if case .tone = ink { keepToneTiles(covering: local) }
        let tone = toneTiles

        // Keep cores available for canvas preparation throughout the drag.
        // Final dabs can fan out while mouse-up is waiting for the worker.
        // A bounded exact dab can lend distinct resident coverage tiles to each lane.
        // Keep spill-backed Smudge pickups on the serial path.
        let tileArea = Tile.size * Tile.size
        let parallelDab = finishing && (exactCoverage == nil ? area.area >= tileArea
            : area.area >= tileArea / 2 && area.area <= Exact16SmudgePickup.inlinePixelLimit
                && TiledSurface.tileCoords(covering: local).count <= 8)
        if parallelDab {
            var coverage: [TileCoord: CoverageTile] = [:]
            forEachTile(in: local) { coord in
                let original = originalRaster?.surface.tiles[coord]
                if destination.preserveTransparency && original == nil { return }
                if workingOriginal != nil, raster.surface.tiles[coord] == nil, let original {
                    raster.surface.setTile(original, at: coord)
                }
                coverage[coord] = coverageTile(at: coord)
            }
            guard !failedToKeepCoverage else { return }
            let tiles = coverage
            let originals = originalRaster?.surface.tiles
            let format = raster.surface.format
            let edits = raster.surface.editIndependentTiles(at: Array(tiles.keys), lanes: 4) { coord, bytes in
                guard let coverage = tiles[coord] else { return false }
                let rect = TiledSurface.tileRect(coord).offset(by: offset)
                return dab.paintTile(PaintTile(address: bytes, format: format), base: originals?[coord],
                                     overlap: area.intersection(rect), tileRect: rect, coverage: coverage, tone: tone[coord])
            }
            for coord in edits { changed(coord, area.intersection(TiledSurface.tileRect(coord).offset(by: offset))) }
            return
        }

        forEachTile(in: local) { coord in
            let tileRect = TiledSurface.tileRect(coord).offset(by: offset)
            let overlap = area.intersection(tileRect)
            let original = originalRaster?.surface.tiles[coord]
            if destination.preserveTransparency && original == nil { return }
            if workingOriginal != nil, raster.surface.tiles[coord] == nil, let original {
                raster.surface.setTile(original, at: coord)
            }
            guard let coverage = coverageTile(at: coord) else { return }
            if raster.editPaintTile(coord, { dab.paintTile($0, base: original, overlap: overlap,
                                                          tileRect: tileRect, coverage: coverage, tone: tone[coord]) }) {
                changed(coord, overlap)
            }
        }
    }

    private func stampMask(_ sample: BrushSample, mask: inout LayerMask, shouldContinue: () -> Bool) -> IntRect? {
        guard let footprint = footprint(for: sample, shouldContinue: shouldContinue) else { return nil }
        let area = footprint.rect.intersection(destination.selectionBounds)
        let cap = opacity * (settings.pressureControlsOpacity ? sample.pressure : 1)
        guard !area.isEmpty, cap > 0,
              let ink = dabInk(sample, tip: footprint, area: area, live: .mask(mask), shouldContinue: shouldContinue) else { return nil }
        let unexpanded = mask.containPaintArea(area, canvas: destination.selectionBounds)
        let stride = mask.size.width, origin = mask.origin
        let original = destination.original
        let mode = settings.blendMode
        let dab = DabRasterizer(destination: destination, footprint: footprint, ink: ink, cap: cap,
                                mode: mode, flow: flow, hasVariableInk: hasVariableInk)
        if mask.adjustments != .standard {
            let word = mask.is16Bit
            var dirty: IntRect?
            forEachTile(in: area) { coord in
                guard let coverage = coverageTile(at: coord) else { return }
                let tile = TiledSurface.tileRect(coord)
                let overlap = area.intersection(tile)
                let changed = mask.editPaintTile(coord) { samples in
                    samples.withUnsafeMutableBufferPointer { pixels in
                        dab.paintMask(pixels, stride: Tile.size, origin: tile.origin, original: original,
                                      overlap: overlap, tileRect: tile, coverage: coverage) {
                            word ? Exact16.quantize(RGBA(premultiplied: $0).luma) : UInt16(maskValue($0)) * 257
                        }
                    }
                }
                if changed { dirty = dirty.union(overlap) }
            }
            if dirty == nil, let unexpanded { mask = unexpanded }
            return dirty
        }
        func paint<T: FixedWidthInteger & UnsignedInteger & Sendable>(
            _ pixels: UnsafeMutableBufferPointer<T>, quantize: @escaping @Sendable (SIMD4<Float>) -> T
        ) -> IntRect? {
            if exactCoverage == nil && area.area >= Tile.size * Tile.size {
                let coords = TiledSurface.tileCoords(covering: area)
                let tiles = coords.map { legacyCoverageTile(at: $0) }
                var regions = [IntRect?](repeating: nil, count: coords.count)
                regions.withUnsafeMutableBufferPointer { regions in
                    // Each lane owns disjoint mask pixels, coverage, and one result slot.
                    nonisolated(unsafe) let output = pixels
                    nonisolated(unsafe) let changed = regions
                    DispatchQueue.concurrentPerform(iterations: coords.count) { i in
                        let tileRect = TiledSurface.tileRect(coords[i])
                        let overlap = area.intersection(tileRect)
                        if dab.paintMask(output, stride: stride, origin: origin, original: original,
                                         overlap: overlap, tileRect: tileRect, coverage: tiles[i], quantize: quantize) {
                            changed[i] = overlap
                        }
                    }
                }
                return regions.compactMap { $0 }.reduce(nil as IntRect?) { $0.union($1) }
            }
            var dirty: IntRect?
            forEachTile(in: area) { coord in
                guard let coverage = coverageTile(at: coord) else { return }
                let tileRect = TiledSurface.tileRect(coord)
                let overlap = area.intersection(tileRect)
                if dab.paintMask(pixels, stride: stride, origin: origin, original: original,
                                 overlap: overlap, tileRect: tileRect, coverage: coverage, quantize: quantize) {
                    dirty = dirty.union(overlap)
                }
            }
            return dirty
        }
        let dirty: IntRect?
        if mask.is16Bit {
            dirty = mask.wordBuffer?.data.withUnsafeMutableBufferPointer { pixels in
                paint(pixels) { Exact16.quantize(RGBA(premultiplied: $0).luma) }
            }
        } else {
            dirty = mask.buffer.data.withUnsafeMutableBufferPointer { paint($0, quantize: maskValue) }
        }
        if dirty == nil, let unexpanded { mask = unexpanded }
        return dirty
    }

    /// A nonempty dab footprint visits a handful of tiles. Walk them directly
    /// so a cached tip on already allocated tiles needs no coordinate array.
    @inline(__always)
    private func forEachTile(in area: IntRect, _ body: (TileCoord) -> Void) {
        let x0 = floorDiv(area.minX, Tile.size), x1 = floorDiv(area.maxX - 1, Tile.size)
        let y0 = floorDiv(area.minY, Tile.size), y1 = floorDiv(area.maxY - 1, Tile.size)
        for y in y0...y1 {
            for x in x0...x1 { body(TileCoord(x: x, y: y)) }
        }
    }

    private func keepToneTiles(covering rect: IntRect) {
        let active = TiledSurface.tileCoords(covering: rect)
        var updated: [TileCoord: ToneTile] = [:]
        if active.count <= 8 {
            for coord in active { updated[coord] = toneTiles[coord] ?? ToneTile() }
        }
        toneTiles = updated
    }

    private func coverageTile(at coord: TileCoord) -> CoverageTile? {
        guard let exactCoverage else { return legacyCoverageTile(at: coord) }
        guard !failedToKeepCoverage else { return nil }
        do {
            return try exactCoverage.tile(at: coord)
        } catch {
            failedToKeepCoverage = true
            return nil
        }
    }

    private func legacyCoverageTile(at coord: TileCoord) -> CoverageTile {
        if let tile = coverage[coord] { return tile }
        let tile = previewBase?[coord].map(CoverageTile.init(copying:)) ?? CoverageTile(variable: hasVariableInk)
        coverage[coord] = tile
        return tile
    }
}

@inline(__always)
func withOptionalBuffer<T, R>(_ array: [T]?, _ body: (UnsafeBufferPointer<T>) -> R) -> R {
    if let array { return array.withUnsafeBufferPointer(body) }
    return body(UnsafeBufferPointer(start: nil, count: 0))
}

/// The stroke lends each coverage tile to at most one parallel edit per dab.
final class CoverageTile: @unchecked Sendable {
    var values: [Float]
    var mixed: [SIMD4<Float>]

    init(copying source: CoverageTile) {
        values = source.values
        mixed = source.mixed
    }

    init(variable: Bool) {
        values = [Float](repeating: 0, count: Tile.size * Tile.size)
        mixed = variable ? [SIMD4<Float>](repeating: .zero, count: Tile.size * Tile.size) : []
    }
}

/// The original raster is fixed for the gesture. Keep its unquantized tonal
/// result for just the tiles under the current dab, with one writer per tile.
private final class ToneTile: @unchecked Sendable {
    var values = [SIMD4<Float>](repeating: .zero, count: Tile.size * Tile.size)
}

private struct DabRasterizer: Sendable {
    let destination: PaintDestination
    let footprint: BrushFootprint
    let ink: DabInk
    let cap: Float
    let mode: BlendMode
    let flow: Float
    let hasVariableInk: Bool

    func paintMask<T: Equatable>(_ pixels: UnsafeMutableBufferPointer<T>, stride: Int, origin: IntPoint,
                                 original: PaintImage, overlap: IntRect, tileRect: IntRect, coverage: CoverageTile,
                                 quantize: (SIMD4<Float>) -> T) -> Bool {
        forEachCoveredPixel(overlap, in: tileRect, footprint: footprint, cap: cap,
                            tile: coverage, variable: hasVariableInk) { x, y, i, amount, fraction, mixed in
            let index = (y - origin.y) * stride + x - origin.x
            let result = dabResult(ink, original: original.pixel(x, y), x: x, y: y, coverage: amount,
                                   fraction: fraction, mixed: mixed, index: i, mode: mode, preserve: true)
            let gray = quantize(result)
            guard pixels[index] != gray else { return false }
            pixels[index] = gray
            return true
        }
    }

    @inline(__always)
    func paintTile(_ pixels: PaintTile, base original: Tile?, overlap: IntRect, tileRect: IntRect,
                   coverage: CoverageTile, tone: ToneTile?) -> Bool {
        let preserve = destination.preserveTransparency
        if pixels.format == .rgba16u {
            let paint: Exact16Paint?
            switch ink {
            case .paint(let source):
                paint = Exact16Paint(source: source, mode: mode, preserveTransparency: preserve, gray: destination.exact16Gray)
            case .erase, .replace, .tone, .clone, .pattern: paint = nil
            }
            func edit(from source: UnsafeRawBufferPointer?, cached: UnsafeMutableBufferPointer<SIMD4<Float>>) -> Bool {
                let output = pixels.address.assumingMemoryBound(to: SIMD4<UInt16>.self)
                let input = source?.bindMemory(to: SIMD4<UInt16>.self)
                let gray = destination.exact16Gray
                return forEachCoveredPixel(overlap, in: tileRect, footprint: footprint, cap: cap,
                                           tile: coverage, variable: hasVariableInk) { x, y, i, amount, fraction, mixed in
                    let original = input?[i] ?? .zero
                    let next: SIMD4<UInt16>
                    switch ink {
                    case .paint where !hasVariableInk:
                        next = paint?.pixel(over: original, coverage: amount,
                                            noise: mode == .dissolve ? paintNoise(x, y) : 0) ?? original
                    case .erase:
                        next = Exact16.reducingAlpha(original, by: amount)
                    case .paint, .replace, .tone, .clone, .pattern:
                        let before = PixelConversion.unpackRGBA16(original)
                        let after: SIMD4<Float>
                        if case .tone(let transfer) = ink, !cached.isEmpty {
                            guard original.w > 0 else { return false }
                            var effect = cached[i]
                            if effect.w == 0 {
                                effect = transfer(before)
                                cached[i] = effect
                            }
                            after = DabInk.mix(effect, over: before, coverage: amount, preserveTransparency: preserve)
                        } else {
                            after = dabResult(ink, original: before, x: x, y: y, coverage: amount,
                                              fraction: fraction, mixed: mixed, index: i, mode: mode, preserve: preserve)
                        }
                        if after == before {
                            next = original
                        } else if let gray {
                            next = Exact16.encodeEdit(after, over: original, gray: gray)
                        } else {
                            let words = Exact16.encodeAssociated(after)
                            next = words.w == 0 ? SIMD4(original.x, original.y, original.z, 0) : words
                        }
                    }
                    guard output[i] != next else { return false }
                    output[i] = next
                    return true
                }
            }
            func edit(cached: UnsafeMutableBufferPointer<SIMD4<Float>>) -> Bool {
                if let original { return original.withUnsafeBytes { edit(from: $0, cached: cached) } }
                return edit(from: nil, cached: cached)
            }
            if let tone { return tone.values.withUnsafeMutableBufferPointer { edit(cached: $0) } }
            return edit(cached: UnsafeMutableBufferPointer(start: nil, count: 0))
        }
        func paint(from base: PaintTileSource?) -> Bool {
            // Flat and transparent tiles have a constant pre-stroke backdrop. For a
            // normal brush we can blend and quantize directly in byte units.
            let uniform = base == nil ? SIMD4<Float>.zero : base?.uniform
            if pixels.format == .rgba8, mode == .normal, !hasVariableInk,
               case .paint(let color) = ink, let uniform {
                if color.w <= 0 || (preserve && uniform.w == 0) { return false }
                if uniform.w == 1 {
                    let start = uniform * 255 + 0.5
                    let delta = (color - uniform * color.w) * 255
                    return forEachCoveredPixel(overlap, in: tileRect, footprint: footprint, cap: cap,
                                                    tile: coverage, variable: false) { _, _, i, amount, _, _ in
                        let bytes = simd_uchar_sat(start.addingProduct(delta, SIMD4(repeating: amount)))
                        return pixels.writeRGBA8(unsafeBitCast(bytes, to: UInt32.self), at: i)
                    }
                }
                if uniform.w == 0 {
                    let straight = color / color.w
                    let rgb = PixelConversion.packRGBA8(straight) & 0x00FF_FFFF
                    let alphaScale = color.w * 255
                    return forEachCoveredPixel(overlap, in: tileRect, footprint: footprint, cap: cap,
                                                    tile: coverage, variable: false) { _, _, i, amount, _, _ in
                        let alpha = UInt32(clamp(alphaScale * amount + 0.5, 0, 255))
                        return pixels.writeRGBA8(alpha == 0 ? 0 : rgb | (alpha << 24), at: i)
                    }
                }
            }
            // Specialize normal paint on a textured backdrop as well. Keep the
            // same premultiplied source-over operations as BlendMath.composite.
            if mode == .normal, !preserve, !hasVariableInk, case .paint(let color) = ink {
                return forEachCoveredPixel(overlap, in: tileRect, footprint: footprint, cap: cap,
                                           tile: coverage, variable: false) { _, _, i, amount, _, _ in
                    let initial = base?.read(i) ?? .zero
                    let source = color * clamp(amount, 0, 1)
                    let result = source.w > 0 ? source + initial * (1 - source.w) : initial
                    return pixels.write(result, at: i)
                }
            }
            if destination.usesFloat32RGB {
                return forEachCoveredPixel(overlap, in: tileRect, footprint: footprint, cap: cap,
                                           tile: coverage, variable: hasVariableInk) { x, y, i, amount, fraction, mixed in
                    let initial = base?.read(i) ?? .zero
                    let result = floatDabResult(initial, x: x, y: y, coverage: amount,
                                                fraction: fraction, mixed: mixed, index: i)
                    return pixels.write(result, at: i)
                }
            }
            return forEachCoveredPixel(overlap, in: tileRect, footprint: footprint, cap: cap,
                                            tile: coverage, variable: hasVariableInk) { x, y, i, amount, inkFraction, mixed in
                let initial = base?.read(i) ?? .zero
                let result = dabResult(ink, original: initial, x: x, y: y, coverage: amount,
                                            fraction: inkFraction, mixed: mixed, index: i,
                                            mode: mode, preserve: preserve)
                return pixels.write(result, at: i)
            }
        }
        return original?.withPaintSource { paint(from: $0) } ?? paint(from: nil)
    }

    @inline(__always)
    func forEachCoveredPixel(
        _ area: IntRect, in tileRect: IntRect, footprint: BrushFootprint, cap: Float, tile: CoverageTile, variable: Bool,
        _ body: (Int, Int, Int, Float, Float, UnsafeMutableBufferPointer<SIMD4<Float>>) -> Bool
    ) -> Bool {
        let bounds = footprint.rect
        let selectionStride = destination.selection?.width ?? 0
        return withOptionalBuffer(footprint.mask) { weights in
            withOptionalBuffer(destination.selection?.data) { selection in
                tile.values.withUnsafeMutableBufferPointer { coverage in
                    tile.mixed.withUnsafeMutableBufferPointer { mixed in
                        var changed = false
                        for y in area.minY..<area.maxY {
                            var i = (y - tileRect.y) * Tile.size + area.x - tileRect.x
                            var t = (y - bounds.y) * bounds.width + area.x - bounds.x
                            var s = y * selectionStride + area.x
                            for x in area.minX..<area.maxX {
                                defer { i += 1; t += 1; s += 1 }
                                let old = coverage[i]
                                if !variable && old >= cap { continue }
                                let selectionWeight = selection.isEmpty ? 1 : Float(selection[s]) / 255
                                if selectionWeight == 0 { continue }
                                let shape = weights.isEmpty ? footprint.kernel.weight(x - bounds.x, y - bounds.y) : weights[t]
                                if shape == 0 { continue }
                                let k = shape * flow
                                let next = old + max(cap - old, 0) * k
                                if next == old && (!variable || old == 0) { continue }
                                coverage[i] = next
                                let fraction = variable ? min(cap * k / next, 1) : 0
                                if body(x, y, i, next * selectionWeight, fraction, mixed) { changed = true }
                            }
                        }
                        return changed
                    }
                }
            }
        }
    }

    @inline(__always)
    private func floatDabResult(_ original: SIMD4<Float>, x: Int, y: Int, coverage: Float,
                                fraction: Float, mixed: UnsafeMutableBufferPointer<SIMD4<Float>>,
                                index: Int) -> SIMD4<Float> {
        let preserve = destination.preserveTransparency
        if mixed.isEmpty {
            return ink.apply(to: original, at: x, y, coverage: coverage, mode: mode,
                             preserveTransparency: preserve, extended: true)
        }
        let effect = ink.apply(to: original, at: x, y, coverage: 1, mode: mode,
                               preserveTransparency: preserve, extended: true)
        let next = DabInk.interpolate(mixed[index], effect, weight: fraction)
        mixed[index] = next
        var result = DabInk.interpolate(original, next, weight: coverage)
        if preserve { result.w = original.w }
        return result
    }

    @inline(__always)
    func dabResult(_ ink: DabInk, original: SIMD4<Float>, x: Int, y: Int,
                           coverage: Float, fraction: Float, mixed: UnsafeMutableBufferPointer<SIMD4<Float>>,
                           index: Int, mode: BlendMode, preserve: Bool) -> SIMD4<Float> {
        if !mixed.isEmpty {
            let effect = ink.apply(to: original, at: x, y, coverage: 1, mode: mode, preserveTransparency: preserve)
            let next = mixed[index] + (effect - mixed[index]) * fraction
            mixed[index] = next
            return original + (next - original) * coverage
        }
        return ink.apply(to: original, at: x, y, coverage: coverage, mode: mode, preserveTransparency: preserve)
    }
}
