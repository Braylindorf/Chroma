import ChromaCore
import Dispatch
import Metal

/// Incremental display state. A display frame uses a document-aligned grid; its offset in the
/// window changes independently. Checkpoints end at a top-level clipping-chain boundary.
final class ViewportComposite {
    private struct CheckpointKey: Hashable {
        let canvas: IntRect
        let format: PixelFormat
        let chunk: IntRect
        let grid: DisplayGrid
        let layerCount: Int
    }

    private struct Checkpoint {
        let dependencies: [DisplayLayerState]
        let localDependencies: [LocalDependency]
        let plane: CompositePlane
    }

    private struct LocalDependency: Equatable {
        let signature: LayerSignature
        let versions: [TileCoord: UInt64]
        let mask: UInt64?
        let vectorMask: UInt64?
        let alignment: IntRect?

        static func stack(_ plan: [RenderLayer], within region: IntRect,
                          styles: LayerStyleCache, light: GlobalLight) -> [Self] {
            plan.flatMap { node in
                let layer = node.layer
                var versions: [TileCoord: UInt64] = [:]
                if node.isDrawn, let raster = layer.raster {
                    let local = region.offsetBy(dx: -raster.offset.x, dy: -raster.offset.y)
                    for coord in TiledSurface.tileCoords(covering: local) {
                        versions[coord] = raster.surface.tiles[coord]?.version
                    }
                }
                let mask = layer.mask.flatMap {
                    $0.isEnabled && $0.effectiveBounds.intersects(region) ? $0.revision : nil
                }
                return [Self(signature: LayerSignature(layer, light: light, isExposed: node.isExposed), versions: versions,
                             mask: mask, vectorMask: layer.vectorMask.flatMap { $0.affectsCoverage ? $0.revision : nil },
                             alignment: styles.fills[layer.id]?.bounds ?? styles.alignments[layer.id])]
                    + stack(node.children, within: region, styles: styles, light: light)
            }
        }
    }

    private struct Frame {
        let target: CanvasTarget
        let plane: CompositePlane
        let command: FrameCommand?
        let residency: Metal4Residency.Lease?
        let overview: DisplayPreviewSource?
        /// These regions contain the provisional image and still need an exact composite.
        let pending: [IntRect]
        let viewport: Viewport?
        let didRefine: Bool
    }

    let styles = LayerStyleCache(budget: 40 * 1024 * 1024)
    private var checkpoints = RenderTextureLRU<CheckpointKey, Checkpoint>(budget: 48 * 1024 * 1024)
    private var state: [[DisplayLayerState]] = []
    private var previousMode: ColorMode?
    private var previousFormat: PixelFormat?
    private var previousBounds: IntRect?
    private var damagePadding: Int?
    private var frame: Frame?
    private var damage = CompositeDamage()
    private var split = 0
    private var previousActive: LayerID?
    private var previousTransform: TransformPreview?

    func removeAll() {
        checkpoints.removeAll()
        styles.removeAll()
        state.removeAll()
        previousBounds = nil
        damagePadding = nil
        frame = nil
        damage = CompositeDamage()
        split = 0
        previousActive = nil
        previousTransform = nil
    }

    var hasFrame: Bool { frame != nil && frame?.command?.failed != true }

    func settledTarget(for bounds: IntRect) -> CanvasTarget? {
        guard previousBounds == bounds, let frame, frame.pending.isEmpty, frame.command?.failed != true else {
            return nil
        }
        return frame.target
    }

    func render(_ document: Document, target: CanvasTarget, dirty: IntRect?, compositor: Compositor,
                pyramid: LayerPyramid, immutable: Bool = false,
                coarseBootstrap: Bool = false, transform: TransformPreview? = nil) throws -> any MTLTexture {
        try renderFrame(document, target: target, dirty: dirty, compositor: compositor, pyramid: pyramid,
                        immutable: immutable, refinement: nil, coarseBootstrap: coarseBootstrap,
                        transform: transform).texture
    }

    func renderFrame(_ document: Document, target: CanvasTarget, dirty: IntRect?, compositor: Compositor,
                     pyramid: LayerPyramid, immutable: Bool = false,
                     refinement: CanvasRefinement?, coarseBootstrap: Bool = false,
                     transform: TransformPreview? = nil) throws -> (texture: any MTLTexture, isFinal: Bool) {
        let region = target.grid.covering(target.rect)
        guard !region.isEmpty, max(region.width, region.height) <= Compositor.textureLimit else {
            throw RenderError.canvasSize(region.size, limit: Compositor.textureLimit)
        }
        if frame?.command?.failed == true {
            removeAll()
            pyramid.removeAll()
            compositor.transformRenderer.retainSource(for: nil)
        }
        do {
            return try update(document, target: target, region: region, dirty: dirty,
                              compositor: compositor, pyramid: pyramid, immutable: immutable,
                              refinement: refinement, coarseBootstrap: coarseBootstrap, transform: transform)
        } catch {
            removeAll()
            pyramid.removeAll()
            compositor.transformRenderer.retainSource(for: nil)
            throw error
        }
    }

    private func update(_ document: Document, target: CanvasTarget, region: IntRect, dirty: IntRect?,
                        compositor: Compositor, pyramid: LayerPyramid, immutable: Bool,
                        refinement: CanvasRefinement?, coarseBootstrap: Bool,
                        transform sample: TransformPreview?) throws -> (texture: any MTLTexture, isFinal: Bool) {
        let context = compositor.context
        let grid = target.grid
        compositor.transformRenderer.retainSource(for: sample)
        let transform = sample.flatMap { preview -> TransformPreview? in
            guard !preview.isIdentity else { return nil }
            let renderer = compositor.transformRenderer
            let prepared = renderer.includingVectorBounds(preview, colorSpace: document.colorSpace)
            if preview.additionalLayers.isEmpty { return prepared }
            return prepared.includingLayers(preview.additionalLayers.map {
                renderer.includingVectorBounds($0, colorSpace: document.colorSpace)
            })
        }
        let plan = RenderLayer.plan(document, transform: transform)
        let transformChanged = previousTransform?.revision != transform?.revision
        let transformFrame = sample != nil || previousTransform != nil
        let sameSource = previousTransform?.source.id == transform?.source.id
        let transformDamage = transformChanged
            ? (sameSource ? previousTransform.map(\.displayBounds).union(transform.map(\.displayBounds))
                          : previousTransform.map(\.damage).union(transform.map(\.damage))) : nil
        previousTransform = transform
        let next = DisplayLayerState.stack(plan, light: document.globalLight)
        let canvasChanged = previousBounds != document.bounds || previousMode != document.colorMode
            || previousFormat != document.pixelFormat
        let sameLayers = state == next
        let structureChanged = canvasChanged || (!sameLayers &&
            state.flatMap { $0.map { $0.signature.compositeStructure } } != next.flatMap { $0.map { $0.signature.compositeStructure } })
        if let frame, frame.target == target, frame.pending.isEmpty, !canvasChanged, sameLayers,
           previousActive == document.activeLayerID, dirty?.isEmpty != false, !transformChanged {
            return (frame.plane.texture, true)
        }
        let geometryChanged = styles.prepare(plan, canvas: document.bounds, light: document.globalLight,
                                             scopeChanged: false, grid: grid)
        let padding = styles.dirtyPadding * grid.factor
        // A change to opacity or blend parameters rebuilds the composite, but
        // it doesn't invalidate the per-tile version history used for later edits.
        let sameDamageScope = !canvasChanged && damagePadding == padding
        let samePixels = sameLayers || DisplayLayerState.sameDamageInputs(state, next)
        let changed: IntRect?
        if sameDamageScope && samePixels {
            changed = nil
        } else {
            if !sameDamageScope || structureChanged { damage = CompositeDamage() }
            changed = damage.update(document.layers, within: document.bounds.insetBy(dx: -padding, dy: -padding))
            damagePadding = padding
        }
        let damageRect = dirty.union(changed).union(transformDamage)
        let update = damageRect.flatMap { rect in
            rect.isEmpty ? nil : grid.covering(rect.insetBy(dx: -padding, dy: -padding))
        } ?? .zero

        if let edited = (0..<min(state.count, next.count)).first(where: { state[$0] != next[$0] }) {
            split = edited
        } else if structureChanged || previousActive != document.activeLayerID || transformChanged {
            let edited = transform?.source.layerID ?? document.activeLayerID
            split = plan.firstIndex { node in edited.map(node.contains) ?? false } ?? 0
        }
        if transform != nil, let index = plan.firstIndex(where: \.containsTransform) {
            split = min(split, index)
        }
        split = min(split, plan.count)
        while split > 0 && split < plan.count && plan[split].clipsToBase { split -= 1 }
        previousActive = document.activeLayerID
        previousBounds = document.bounds
        previousMode = document.colorMode
        previousFormat = document.pixelFormat
        state = next

        let previous = frame
        let sameTarget = previous?.target == target
        let reusable = !structureChanged && !geometryChanged && previous?.target.grid == grid
        let overlap = reusable ? previous.map { grid.covering($0.target.rect).intersection(region) } ?? .zero : .zero
        let exposed = Self.exposed(in: region, outside: overlap)
        let canvas = grid.covering(document.bounds)
        let sameCanvas = !canvasChanged && previous != nil
        // Publish the transformed layer as one coherent frame. A pending refinement
        // from before the drag must be resolved together with the transform damage.
        let progressive = !transformFrame && refinement != nil && (!sameTarget || previous?.pending.isEmpty == false)
        // Refinement bounds cold pyramid work in source pixels. Established viewports keep
        // the ordinary checkpoint size so a bulk adjustment can batch its rebuild.
        let refinementSide = max(32, 512 / grid.factor)
        let side = progressive ? refinementSide : 512
        var pending: [IntRect] = []
        var updates: [IntRect]
        if progressive {
            for exposedRect in exposed where !exposedRect.isEmpty {
                Self.forEachChunk(in: exposedRect, canvas: canvas, side: side) { _, slice in pending.append(slice) }
            }
            if !overlap.isEmpty, let previous {
                pending += previous.pending.map { $0.intersection(overlap) }.filter { !$0.isEmpty }
            }
            let edit = update.intersection(region)
            // A dab gets the current document's exact pixels on this frame, even if its chunk
            // is still provisional. Large invalidations are spread across subsequent frames.
            let immediate: IntRect
            if edit.isEmpty || structureChanged || geometryChanged {
                immediate = .zero
            } else if edit.area <= side * side {
                immediate = edit
            } else if let dirty, !dirty.isEmpty, dirty.area <= Tile.size * Tile.size {
                immediate = grid.covering(dirty.insetBy(dx: -padding, dy: -padding)).intersection(region)
            } else {
                immediate = .zero
            }
            updates = immediate.isEmpty ? [] : [immediate]
            if immediate != edit, !edit.isEmpty, !overlap.isEmpty {
                Self.forEachChunk(in: edit.intersection(overlap), canvas: canvas, side: side) { _, slice in
                    if !slice.isEmpty, !pending.contains(slice) { pending.append(slice) }
                }
            }
        } else {
            updates = exposed + [update.intersection(overlap)]
            if transformFrame, let previous { updates += previous.pending.map { $0.intersection(overlap) } }
        }
        if sameTarget, pending.isEmpty, updates.allSatisfy(\.isEmpty), let previous {
            return (previous.plane.texture, true)
        }

        let queue = context.metal4Frames
        let bootstrap = coarseBootstrap && previous == nil && queue != nil ? context.device.makeSharedEvent() : nil
        let command: FrameCommand
        if bootstrap != nil {
            command = .legacy(try compositor.makeCompositeCommand())
            command.label = "Chroma coarse viewport bootstrap"
        } else {
            command = try context.makeFrameCommand(label: "Chroma viewport composite ×\(grid.factor)",
                                                   measureResidency: compositor.benchmarkCapture?.profilesResidency == true)
        }
        let keepTexture = sameTarget && !immutable
        let texture = try (keepTexture ? previous?.plane.texture : nil)
            ?? context.makeCompositeTexture(region.size, storage: .private, forDisplay: command.usesMetal4)
        let residency = keepTexture ? previous?.residency : context.registerDisplayResource(texture)
        let output = CompositePlane(texture: texture, origin: region.origin, residency: residency)
        if !keepTexture {
            if progressive {
                let old = sameCanvas ? previous.map { DisplayPreviewSource(texture: $0.plane.texture, target: $0.target) } : nil
                let overview = (sameCanvas ? previous?.overview : nil) ?? refinement?.overview
                let provisional = !overlap.isEmpty ? exposed : [region]
                try Self.seed(provisional, output: output, grid: grid, previous: old, overview: overview,
                              context: context, command: command)
            }
            if !overlap.isEmpty, let previous {
                try Self.copy(overlap, from: previous.plane, to: output, command: command)
            }
        }
        let dependencies = Array(next.prefix(split).joined())
        let lower = Array(plan.prefix(split))
        let upper = Array(plan.dropFirst(split))
        let background = plan.first { $0.isExposed }
        // Reuse temporaries only within this submission. Each chunk keeps its own
        // source bindings, and ending its encoders orders the next use of scratch.
        var compositePass: CompositePass?
        func composite(_ update: IntRect, chunkSide: Int) throws {
            // A small paint update without a checkpoint uses one halo even when it crosses a chunk edge.
            if lower.isEmpty && upper.contains(where: { styles.usesPaintRegion(for: $0.layer.id, region: update) }) {
                try encode(upper, into: output, region: update, command: command, context: context,
                           grid: grid, pyramid: pyramid, transformRenderer: compositor.transformRenderer,
                           capture: compositor.benchmarkCapture, reusing: &compositePass,
                           background: background, outputMode: document.colorMode)
                return
            }
            try Self.forEachChunk(in: update, canvas: canvas, side: chunkSide) { chunk, damaged in
                var backdrop: CompositePlane?
                if !lower.isEmpty {
                    let key = CheckpointKey(canvas: document.bounds, format: document.pixelFormat,
                                            chunk: chunk, grid: grid, layerCount: split)
                    let cached = checkpoints.value(for: key)
                    if let cached, cached.dependencies == dependencies {
                        backdrop = cached.plane
                    } else {
                        let footprint = grid.documentRect(chunk).insetBy(dx: -padding, dy: -padding)
                        let local = LocalDependency.stack(lower, within: footprint, styles: styles, light: document.globalLight)
                        let plane: CompositePlane
                        if let cached, cached.localDependencies == local {
                            plane = cached.plane
                        } else {
                            let texture = try context.makeCompositeTexture(chunk.size, storage: .private,
                                                                          forDisplay: command.usesMetal4)
                            plane = CompositePlane(texture: texture, origin: chunk.origin,
                                                   residency: context.registerDisplayResource(texture))
                            let assembled = try sameTarget && !transformFrame && chunkSide > refinementSide
                                && assembleCheckpoint(key, dependencies: dependencies, canvas: canvas,
                                                      side: refinementSide, into: plane, command: command)
                            if !assembled {
                                compositor.benchmarkCapture?.checkpointRebuilds += 1
                                try encode(lower, into: plane, region: chunk, command: command, context: context,
                                           grid: grid, pyramid: pyramid, transformRenderer: compositor.transformRenderer,
                                           capture: compositor.benchmarkCapture, reusing: &compositePass,
                                           background: background)
                            }
                        }
                        checkpoints.store(Checkpoint(dependencies: dependencies, localDependencies: local, plane: plane),
                                          for: key, bytes: plane.texture.allocatedSize)
                        backdrop = plane
                    }
                }
                try encode(upper, into: output, region: damaged, command: command, context: context,
                           grid: grid, pyramid: pyramid, transformRenderer: compositor.transformRenderer,
                           capture: compositor.benchmarkCapture, reusing: &compositePass,
                           backdrop: backdrop, background: background, outputMode: document.colorMode)
            }
        }
        for update in updates where !update.isEmpty { try composite(update, chunkSide: side) }
        // A level switch presents the cached image before refining. Metal 4 can
        // also display a large cached overview before publishing cold tiles.
        let changingLevel = sameCanvas && previous?.target.grid != grid
        let openingFromOverview = command.usesMetal4 && previous == nil && refinement?.overview != nil
            && target.initialFrame != target
        let drawsRefinement = !changingLevel && !openingFromOverview && updates.isEmpty && !pending.isEmpty
        if let refinement, drawsRefinement {
            let visible = grid.covering(refinement.visible)
            pending.sort { Self.priority($0, in: visible) > Self.priority($1, in: visible) }
            let stationary = sameTarget && previous?.viewport == refinement.viewport
            // Fit covers many cold source tiles. Refine one quadrant of the first
            // chunk and measure its GPU cost before batching the rest of the image.
            let firstFitSlice = stationary && target.rect == document.bounds && grid.factor > 1
                && previous?.didRefine != true
            let previousGPUTime = previous?.command?.gpuSeconds
            let canBatch = stationary && !firstFitSlice && (previousGPUTime ?? .infinity) < 0.007
                && !refinement.reducedQuality
            let expensiveMovingSlice = !stationary && (previousGPUTime ?? 0) >= 0.004
            let slices = refinement.reducedQuality || firstFitSlice || expensiveMovingSlice ? 1 : (canBatch ? 4 : 2)
            let cpuBudget: UInt64 = canBatch ? 4_000_000 : 2_000_000
            let chunkSide = firstFitSlice ? max(32, side / 2) : side
            let start = DispatchTime.now().uptimeNanoseconds
            for _ in 0..<slices {
                guard var slice = pending.popLast() else { break }
                if chunkSide < side {
                    var parts: [IntRect] = []
                    Self.forEachChunk(in: slice, canvas: canvas, side: chunkSide) { _, part in parts.append(part) }
                    parts.sort { Self.priority($0, in: visible) > Self.priority($1, in: visible) }
                    if let part = parts.popLast() { slice = part }
                    pending.append(contentsOf: parts)
                }
                try composite(slice, chunkSide: chunkSide)
                // Keep CPU encoding bounded as well as the work sent to the GPU.
                if DispatchTime.now().uptimeNanoseconds - start >= cpuBudget { break }
            }
        }
        let overview: DisplayPreviewSource?
        if transform == nil, !immutable, pending.isEmpty, target.rect == document.bounds {
            let prior = sameTarget && previous?.pending.isEmpty == true ? previous?.overview : nil
            let dirty = prior == nil ? region : updates.reduce(IntRect.zero) { $0.union($1) }
            overview = try Self.encodeOverview(from: texture, target: target, dirty: dirty,
                previous: prior, context: context, command: command)
        } else {
            overview = nil
        }
        compositor.benchmarkCapture?.track(command)
        if let bootstrap, let queue, case .legacy(let first) = command {
            queue.commitBootstrap(first, signal: bootstrap)
        } else if drawsRefinement, let timings = refinement?.timings {
            command.commit { timings.recordRefinement($0) }
        } else {
            command.commit()
        }
        if let overview { context.displayOverview.publish(
            overview, state: .init(mode: document.colorMode, format: document.pixelFormat, layers: next)) }
        styles.trim()
        checkpoints.trim()
        pyramid.trim()
        frame = Frame(target: target, plane: output, command: command, residency: residency,
                      overview: overview ?? (sameCanvas ? previous?.overview : nil), pending: pending,
                      viewport: refinement?.viewport, didRefine: drawsRefinement)
        return (texture, pending.isEmpty)
    }

    /// A settled, zoomed-out canvas uses larger checkpoints than progressive refinement.
    /// Reuse the exact lower stack under a new dab only when every piece is still current.
    private func assembleCheckpoint(_ key: CheckpointKey, dependencies: [DisplayLayerState], canvas: IntRect,
                                    side: Int, into plane: CompositePlane, command: FrameCommand) throws -> Bool {
        var pieces: [CompositePlane] = []
        var complete = true
        Self.forEachChunk(in: key.chunk, canvas: canvas, side: side) { rect, slice in
            guard complete else { return }
            let part = CheckpointKey(canvas: key.canvas, format: key.format, chunk: rect,
                                     grid: key.grid, layerCount: key.layerCount)
            guard rect == slice, let cached = checkpoints.value(for: part), cached.dependencies == dependencies else {
                complete = false
                return
            }
            pieces.append(cached.plane)
        }
        guard complete else { return false }
        guard let blit = command.makeBlitCommandEncoder() else { throw RenderError.commandFailure(nil) }
        for piece in pieces {
            let offset = piece.origin - plane.origin
            blit.copy(from: piece.texture, origin: .init(),
                      size: MTLSize(width: piece.texture.width, height: piece.texture.height, depth: 1),
                      to: plane.texture, origin: MTLOrigin(x: offset.x, y: offset.y, z: 0))
        }
        blit.endEncoding()
        return true
    }

    private static func encodeOverview(from texture: any MTLTexture, target: CanvasTarget, dirty: IntRect,
                                       previous: DisplayPreviewSource?, context: MetalContext,
                                       command: FrameCommand) throws -> DisplayPreviewSource {
        let desired = CanvasTarget.overview(target.rect, maxSide: 512)
        let overview = desired.grid.factor >= target.grid.factor ? desired : target
        let output = try context.makeCompositeTexture(overview.size, storage: .private, forDisplay: command.usesMetal4)
        let full = IntRect(size: overview.size)
        let updated = overview.grid.covering(target.grid.documentRect(dirty)).intersection(full)
        let destination = CompositePlane(texture: output, origin: .zero)
        if let previous, updated != full {
            try copy(full, from: CompositePlane(texture: previous.texture, origin: .zero),
                     to: destination, command: command)
        }
        let rect = previous == nil ? full : updated
        if overview.grid == target.grid {
            try copy(rect, from: CompositePlane(texture: texture, origin: .zero), to: destination, command: command)
        } else {
            let pipeline = try context.computePipeline("chroma_display_snapshot")
            guard let encoder = command.makeComputeCommandEncoder() else { throw RenderError.commandFailure(nil) }
            defer { encoder.endEncoding() }
            var geometry = SIMD4(UInt32(overview.grid.factor / target.grid.factor), UInt32(rect.x), UInt32(rect.y), 0)
            encoder.setComputePipelineState(pipeline)
            encoder.setTexture(texture, index: 0)
            encoder.setTexture(output, index: 1)
            try encoder.setBytes(&geometry, length: MemoryLayout.size(ofValue: geometry), index: 0)
            dispatch(encoder, pipeline: pipeline, size: rect.size)
        }
        return DisplayPreviewSource(texture: output, target: overview,
                                    residency: context.registerDisplayResource(output))
    }

    private func encode(_ plan: [RenderLayer], into output: CompositePlane, region: IntRect,
                        command: FrameCommand, context: MetalContext, grid: DisplayGrid,
                        pyramid: LayerPyramid, transformRenderer: TransformPreviewRenderer,
                        capture: ViewportFrameCapture?, reusing compositePass: inout CompositePass?,
                        backdrop: CompositePlane? = nil, background: RenderLayer? = nil,
                        outputMode: ColorMode = .rgb) throws {
        let cache = LayerTextureCache(grid: grid)
        // The layers above a checkpoint can still expose the Background it holds.
        let sources = background.map { exposed in plan.first?.isExposed == true ? plan : [exposed] + plan } ?? plan
        if grid.factor > 1 {
            let reduction = try pyramid.begin(context: context, command: command)
            defer { reduction.finish() }
            try cache.prepare(sources, region: region, context: context, pyramid: reduction,
                              canvas: styles.documentBounds, styleBounds: styles)
        } else {
            try cache.prepare(sources, region: region, context: context, styleBounds: styles)
        }
        for request in cache.transformRequests {
            try transformRenderer.prepare(request.preview, layer: request.layer, content: request.content,
                                          region: request.region, cache: cache, context: context,
                                          command: command, pyramid: pyramid, wordCoverage: request.wordCoverage,
                                          maskShapesEffects: request.maskShapesEffects)
        }
        let pass = try compositePass ?? CompositePass(context: context, command: command, cache: cache,
                                                      styles: styles, capture: capture)
        compositePass = pass
        defer { pass.finish() }
        try pass.encode(plan, into: output, region: region, backdrop: backdrop, background: background,
                        outputMode: outputMode, regionCache: cache)
    }

    private static func priority(_ rect: IntRect, in visible: IntRect) -> (Int, Double) {
        let dx = Double(rect.minX + rect.maxX - visible.minX - visible.maxX)
        let dy = Double(rect.minY + rect.maxY - visible.minY - visible.maxY)
        // Invisible chunks sort last, even if the viewport is narrow or rotated.
        return (rect.intersects(visible) ? 0 : 1, dx * dx + dy * dy)
    }

    private static func seed(_ rects: [IntRect], output: CompositePlane, grid: DisplayGrid,
                             previous: DisplayPreviewSource?, overview: DisplayPreviewSource?,
                             context: MetalContext, command: FrameCommand) throws {
        guard rects.contains(where: { !$0.isEmpty }) else { return }
        let pipeline = try context.computePipeline("chroma_viewport_fallback")
        let dummy = try context.compositeDummy()
        guard let encoder = command.makeComputeCommandEncoder() else { throw RenderError.commandFailure(nil) }
        defer { encoder.endEncoding() }
        encoder.label = "Chroma provisional viewport"
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(previous?.texture ?? dummy, index: 0)
        encoder.setTexture(overview?.texture ?? dummy, index: 1)
        encoder.setTexture(output.texture, index: 2)
        func rect(_ source: DisplayPreviewSource?) -> SIMD4<Float> {
            guard let rect = source?.target.samplingRect else { return .zero }
            return SIMD4(Float(rect.x), Float(rect.y), Float(rect.width), Float(rect.height))
        }
        var sources = (rect(previous), rect(overview))
        try encoder.setBytes(&sources, length: MemoryLayout.size(ofValue: sources), index: 0)
        for rect in rects where !rect.isEmpty {
            let local = rect.origin - output.origin
            var geometry = SIMD4(Int32(rect.x), Int32(rect.y), Int32(local.x), Int32(local.y))
            var factor = UInt32(grid.factor)
            try encoder.setBytes(&geometry, length: MemoryLayout.size(ofValue: geometry), index: 1)
            try encoder.setBytes(&factor, length: MemoryLayout.size(ofValue: factor), index: 2)
            dispatch(encoder, pipeline: pipeline, size: rect.size)
        }
    }

    private static func forEachChunk(in update: IntRect, canvas: IntRect, side: Int,
                                     _ body: (IntRect, IntRect) throws -> Void) rethrows {
        guard !update.isEmpty else { return }
        for y in stride(from: floorDiv(update.y, side) * side, to: update.maxY, by: side) {
            for x in stride(from: floorDiv(update.x, side) * side, to: update.maxX, by: side) {
                let chunk = IntRect(x: x, y: y, width: side, height: side).intersection(canvas)
                try body(chunk, chunk.intersection(update))
            }
        }
    }

    private static func exposed(in rect: IntRect, outside overlap: IntRect) -> [IntRect] {
        guard !overlap.isEmpty else { return [rect] }
        return [
            IntRect(x: rect.x, y: rect.y, width: rect.width, height: overlap.y - rect.y),
            IntRect(x: rect.x, y: overlap.maxY, width: rect.width, height: rect.maxY - overlap.maxY),
            IntRect(x: rect.x, y: overlap.y, width: overlap.x - rect.x, height: overlap.height),
            IntRect(x: overlap.maxX, y: overlap.y, width: rect.maxX - overlap.maxX, height: overlap.height),
        ]
    }

    static func copy(_ rect: IntRect, from source: CompositePlane, to output: CompositePlane,
                     command: FrameCommand) throws {
        guard let blit = command.makeBlitCommandEncoder() else { throw RenderError.commandFailure(nil) }
        let sourceOrigin = rect.origin - source.origin
        let destinationOrigin = rect.origin - output.origin
        blit.copy(from: source.texture, origin: MTLOrigin(x: sourceOrigin.x, y: sourceOrigin.y, z: 0),
            size: MTLSize(width: rect.width, height: rect.height, depth: 1),
            to: output.texture, origin: MTLOrigin(x: destinationOrigin.x, y: destinationOrigin.y, z: 0))
        blit.endEncoding()
    }
}

struct DisplayLayerState: Equatable {
    let signature: LayerSignature
    var adjustmentRange: AdjustmentMath.Range = .bounded
    let tiles: UInt64?
    let mask: UInt64?
    let vectorMask: UInt64?

    static func sameDamageInputs(_ lhs: [[Self]], _ rhs: [[Self]]) -> Bool {
        lhs.count == rhs.count && zip(lhs, rhs).allSatisfy { a, b in
            a.count == b.count && zip(a, b).allSatisfy { old, new in
                old.signature.id == new.signature.id && old.tiles == new.tiles && old.mask == new.mask &&
                    old.vectorMask == new.vectorMask &&
                    old.signature.effectShapeMaskRevision == new.signature.effectShapeMaskRevision &&
                    old.signature.rasterOffset == new.signature.rasterOffset &&
                    old.signature.maskOrigin == new.signature.maskOrigin &&
                    old.signature.maskSize == new.signature.maskSize &&
                    old.signature.maskEnabled == new.signature.maskEnabled
            }
        }
    }

    static func stack(_ plan: [RenderLayer], light: GlobalLight) -> [[Self]] {
        plan.map { node in
            let layer = node.layer
            return [Self(signature: LayerSignature(layer, light: light, isExposed: node.isExposed),
                         adjustmentRange: layer.kind == .adjustment ? node.adjustmentRange : .bounded,
                         tiles: layer.raster?.surface.storageRevision, mask: layer.mask?.revision,
                         vectorMask: layer.vectorMask.flatMap { $0.affectsCoverage ? $0.revision : nil })]
                + stack(node.children, light: light).joined()
        }
    }
}

private extension RenderLayer {
    func contains(_ id: LayerID) -> Bool {
        layer.id == id || children.contains { $0.contains(id) }
    }
}
