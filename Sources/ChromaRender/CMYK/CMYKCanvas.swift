import ChromaCore
import CoreGraphics
import Metal
import PrismColorCore

/// A display tile is a finished, associated linear-P3 composite. Its lower levels never see raw inks.
final class CMYKCanvas {
    private struct Dependency: Hashable {
        let layer: LayerID
        let depth: Int
        let clippingBase: LayerID?
        let opacity, fill: Float
        let offset: IntPoint
        let maskVersion: UInt64?
        let maskAdjustments: MaskAdjustments?
        let vectorMaskVersion: UInt64?
        let vectorCropOrigin: IntPoint?
        let maskOrigin: IntPoint?
        let outside: UInt8?
        let versions: [UInt64]
    }
    private struct MaskState {
        let revision: UInt64
        let bounds: IntRect
    }

    private struct Key: Hashable {
        let size: IntSize
        let layers: [Dependency]
        let width, height, level: Int
    }
    private var cache = RenderTextureLRU<Key, any MTLTexture>(budget: 64*1024*1024)
    private var bindings = RenderTextureLRU<UInt64, CMYKTileBinding>(budget: 32*1024*1024)
    private var profile: CMYKProfile?
    private var transform: ProfileDisplayKernel?
    private var fallback: InkColorTransform?
    private var linearReference: ICCConversion?
    private var pending: FrameCommand?
    private var lastTarget: CanvasTarget?
    private var lastTexture: (any MTLTexture)?
    private var lastLayout: [Dependency] = []
    private var lastMasks: [LayerID: MaskState] = [:]
    private var lastRasters: [CMYKRaster] = []
    private var lastSize = IntSize.zero
    private var lastKeys: [TileCoord: Key] = [:]

    func render(_ doc: Document, target: CanvasTarget, context: MetalContext, forCanvas: Bool,
                checkCancellation: () throws -> Void = { try Task.checkCancellation() }) throws -> any MTLTexture {
        try doc.validateInkStack()
        guard let profile = doc.cmykProfile else { throw CMYKDocumentError.missingProfile }
        if self.profile?.digest != profile.digest || pending?.failed == true {
            let next = try ProfileDisplayKernel(profile: profile, device: context.device)
            let cpu = next == nil ? try ProfileDisplayKernel.preview(profile) : nil
            linearReference = try cpu?.ownedReference()
            transform = next
            fallback = cpu
            self.profile = profile
            cache.removeAll()
            lastTexture = nil
            lastKeys.removeAll()
        }
        let rect = target.grid.covering(target.rect)
        let level = target.grid.factor.trailingZeroBitCount
        func command() throws -> FrameCommand {
            if forCanvas { return try context.makeFrameCommand(label: "CMYK display composite") }
            guard let cb = context.queue.makeCommandBuffer() else { throw RenderError.commandFailure(nil) }
            return .legacy(cb)
        }
        var batch: FrameCommand?
        var batchSize = 0
        let scratch = CMYKScratch(context: context)
        // Entries in the current command cannot be reused by another render until its GPU writes finish.
        var staged: [Key: any MTLTexture] = [:]
        func finishBatch() throws {
            guard let command = batch else { return }
            command.commit()
            pending = command
            try command.waitUntilCompleted()
            for (key, texture) in staged {
                cache.store(texture, for: key, bytes: texture.width * texture.height * 8)
            }
            staged.removeAll(keepingCapacity: true)
            batch = nil
            batchSize = 0
            cache.trim()
            bindings.trim()
        }
        let compatible = lastTarget == target && lastSize == doc.size && lastTexture != nil
        let layout = dependencies(doc.layers, in: .zero, depth: 0)
        // Placement is part of the visible layout. A move rechecks the viewport, and hidden rasters
        // never participate in damage detection, even when they move with selected layers.
        let visible = Set(layout.map(\.layer))
        let layers = doc.allLayers.filter { visible.contains($0.id) }
        let rasters = layers.compactMap(\.inkRaster)
        let masks = Dictionary(uniqueKeysWithValues: layers.compactMap { layer -> (LayerID, MaskState)? in
            guard let mask = layer.mask, mask.isEnabled else { return nil }
            return (layer.id, MaskState(revision: mask.revision, bounds: mask.effectiveBounds))
        })
        var keys = compatible ? lastKeys : [:]
        let coords: [TileCoord]
        if compatible, lastLayout == layout, rasters.count == lastRasters.count {
            var dirty = Set<TileCoord>()
            for (old, new) in zip(lastRasters, rasters) where old.revision != new.revision {
                func include(_ c: TileCoord, offset: IntPoint) {
                    let changed = TiledSurface.tileRect(c).offset(by: offset).intersection(target.rect)
                    if !changed.isEmpty { dirty.formUnion(TiledSurface.tileCoords(covering: changed)) }
                }
                for (c, t) in old.tiles where new.tiles[c]?.version != t.version {
                    include(c, offset: old.offset)
                }
                for (c, t) in new.tiles where old.tiles[c]?.version != t.version {
                    include(c, offset: new.offset)
                }
            }
            for layer in layers {
                guard let mask = layer.mask, let current = masks[layer.id], let previous = lastMasks[layer.id],
                      previous.revision != current.revision || previous.bounds != current.bounds else { continue }
                let painted = current.bounds.contains(previous.bounds) ? mask.paintDamage(since: previous.revision) : nil
                let bounds = painted ?? previous.bounds.union(current.bounds)
                let affected = bounds.intersection(target.rect)
                if !affected.isEmpty { dirty.formUnion(TiledSurface.tileCoords(covering: affected)) }
            }
            coords = Array(dirty)
        } else {
            coords = Array(TiledSurface.tileCoords(covering: target.rect))
        }
        var changed: [(IntRect, IntRect, Key)] = []
        for coord in coords {
            let region = TiledSurface.tileRect(coord)
            let clipped = region.intersection(doc.bounds)
            let key = Key(size: clipped.size, layers: dependencies(doc.layers, in: clipped, depth: 0),
                          width: doc.size.width, height: doc.size.height, level: level)
            keys[coord] = key
            if !compatible || lastKeys[coord] != key { changed.append((region, clipped, key)) }
        }
        if changed.isEmpty, compatible, let lastTexture {
            lastRasters = rasters
            lastMasks = masks
            lastLayout = layout
            return lastTexture
        }
        let output = try context.makeCompositeTexture(rect.size, storage: .shared)
        if compatible, changed.count < keys.count, let previous = lastTexture {
            let cmd = try command()
            guard let blit = cmd.makeBlitCommandEncoder() else { throw RenderError.commandFailure(nil) }
            blit.copy(from: previous, origin: MTLOrigin(), size: MTLSize(width: rect.width, height: rect.height, depth: 1),
                      to: output, origin: MTLOrigin())
            blit.endEncoding()
            batch = cmd
        }
        // Publish immutable viewport textures. Only damaged tiles need a new display conversion.
        for (region, clipped, key) in changed {
            try autoreleasepool {
                try checkCancellation()
                if batch == nil { batch = try command() }
                guard let cmd = batch else { throw RenderError.commandFailure(nil) }
                let display: any MTLTexture
                if let existing = staged[key] ?? cache.value(for: key) { display = existing }
                else {
                    let side = IntSize(width: Tile.size, height: Tile.size)
                    let full = try context.makeCompositeTexture(side, storage: .shared, mipmapped: level > 0)
                    if let transform {
                        try scratch.withPlane(command: cmd) { plane in
                            try draw(doc.layers, into: plane, region: clipped, context: context, command: cmd,
                                     word: doc.bitDepth == .sixteen, scratch: scratch)
                            try transform.encode(ink: plane.ink, alpha: plane.alpha, into: full, command: cmd)
                        }
                    } else if let fallback {
                        try cpuTile(doc, rect: clipped, into: full, conversion: fallback)
                    }
                    if level == 0 { display = full }
                    else {
                        let length = Tile.size >> level
                        display = try context.makeCompositeTexture(IntSize(width: length, height: length), storage: .shared)
                        guard let mip = full.makeTextureView(pixelFormat: .rgba16Float, textureType: .type2D,
                                  levels: level..<level+1, slices: 0..<1),
                              let blit = cmd.makeBlitCommandEncoder() else { throw RenderError.commandFailure(nil) }
                        blit.generateMipmaps(for: full)
                        blit.copy(from: mip, origin: MTLOrigin(), size: MTLSize(width: length, height: length, depth: 1),
                                  to: display, origin: MTLOrigin())
                        blit.endEncoding()
                        if clipped.size != side {
                            let state = try context.computePipeline("normalizeCMYKEdge")
                            guard let encoder = cmd.makeComputeCommandEncoder() else { throw RenderError.commandFailure(nil) }
                            encoder.setComputePipelineState(state)
                            encoder.setTexture(display, index: 0)
                            encoder.setTexture(full, index: 1)
                            var valid = SIMD4<UInt32>(UInt32(clipped.width), UInt32(clipped.height), UInt32(target.grid.factor), 0)
                            try encoder.setBytes(&valid, length: MemoryLayout.size(ofValue: valid), index: 0)
                            dispatch(encoder, pipeline: state, size: IntSize(width: length, height: length))
                            encoder.textureBarrier()
                            encoder.endEncoding()
                        }
                    }
                    staged[key] = display
                }
                let tile = target.grid.covering(region), overlap = rect.intersection(tile)
                guard let blit = cmd.makeBlitCommandEncoder()
                else { throw RenderError.commandFailure(nil) }
                blit.copy(from: display, origin: MTLOrigin(x: overlap.x-tile.x, y: overlap.y-tile.y, z: 0),
                          size: MTLSize(width: overlap.width, height: overlap.height, depth: 1), to: output,
                          origin: MTLOrigin(x: overlap.x-rect.x,y: overlap.y-rect.y,z: 0))
                blit.endEncoding()
                batchSize += 1
                if batchSize == 8 { try finishBatch() }
            }
        }
        // The caller consumes this texture on its own queue (canvas and panel readback may differ).
        try finishBatch()
        lastTexture = output
        lastLayout = layout
        lastRasters = rasters
        lastMasks = masks
        lastSize = doc.size
        lastKeys = keys
        lastTarget = target
        return output
    }

    private func dependencies(_ layers: [Layer], in rect: IntRect, depth: Int) -> [Dependency] {
        var result: [Dependency] = []
        var index = 0
        while index < layers.count {
            let run = Layer.clippingRun(in: layers, startingAt: index)
            index = run.upperBound
            let base = layers[run.lowerBound]
            guard append(base, clippingBase: nil) else { continue }
            for clip in layers[run.dropFirst()] { append(clip, clippingBase: base.id) }
        }
        return result

        @discardableResult
        func append(_ l: Layer, clippingBase: LayerID?) -> Bool {
            guard l.contributesInks else { return false }
            let raster = l.inkRaster, offset = raster?.offset ?? .zero
            let local = rect.offsetBy(dx: -offset.x, dy: -offset.y)
            let versions = raster.map { r in TiledSurface.tileCoords(covering: local).map { r.tiles[$0]?.version ?? 0 } } ?? []
            // Aligned document cells may share the very same COW tiles. Key display pixels
            // by their source phase, coverage and versions, including the mask's local origin.
            // The empty rectangle requests stack layout only, independently of any viewport.
            let layoutOnly = rect.isEmpty
            if !layoutOnly, raster != nil, !versions.contains(where: { $0 != 0 }) { return false }
            let children = l.children.map { dependencies($0, in: rect, depth: depth+1) }
            if !layoutOnly, children?.isEmpty == true { return false }
            let mask = l.mask.flatMap { $0.isEnabled ? $0 : nil }
            let phase = layoutOnly ? offset : IntPoint(x: offset.x & (Tile.size-1), y: offset.y & (Tile.size-1))
            result.append(Dependency(layer: l.id, depth: depth, clippingBase: clippingBase, opacity: l.opacity, fill: l.fillOpacity, offset: phase,
                                     maskVersion: layoutOnly ? mask?.identity : mask?.revision, maskAdjustments: mask?.adjustments,
                                     vectorMaskVersion: l.vectorMask?.revision,
                                     vectorCropOrigin: l.vectorMask?.affectsCoverage == true ? rect.origin : nil, maskOrigin: layoutOnly ? nil : mask.map { $0.origin - rect.origin },
                                     outside: mask?.defaultValue, versions: versions))
            if let children { result += children }
            return true
        }
    }

    private func draw(_ layers: [Layer], into target: CMYKComposite, region: IntRect, context: MetalContext,
                      command: FrameCommand, word: Bool, scratch: CMYKScratch) throws {
        var index = 0
        while index < layers.count {
            let run = Layer.clippingRun(in: layers, startingAt: index)
            index = run.upperBound
            let base = layers[run.lowerBound]
            guard base.contributesInks else { continue }
            let clips = layers[run.dropFirst()].filter(\.contributesInks)
            if clips.isEmpty {
                try drawLayer(base, into: target, clipped: false)
            } else {
                try scratch.withPlane(command: command) { chain in
                    try drawLayer(base, into: chain, clipped: false)
                    for clip in clips { try drawLayer(clip, into: chain, clipped: true) }
                    try target.draw(ink: chain.ink, alpha: chain.alpha, source: .zero, destination: .zero,
                                    size: region.size, opacity: 1, associated: true, mask: nil, maskOrigin: .zero,
                                    outside: 1, command: command)
                }
            }
        }

        func drawLayer(_ layer: Layer, into target: CMYKComposite, clipped: Bool) throws {
            let coverage = LayerCoverage(layer)
            let mask = coverage.pixel
            let maskRect: IntRect?
            let maskTex: (any MTLTexture)?
            let outside: Float
            if coverage.vector != nil || coverage.isAdjusted {
                let crop = coverage.vectorCrop.intersection(region)
                maskRect = crop
                let binding = try context.layerTextures.binding(for: coverage, rect: crop, factor: 1,
                                                                word: word, context: context)
                maskTex = binding?.texture
                outside = coverage.outside
            } else {
                maskRect = mask.map { $0.bounds.offset(by: $0.origin).intersection(region) }
                if let mask, let maskRect, !maskRect.isEmpty {
                    maskTex = try context.makeMaskTexture(mask, rect: maskRect.offsetBy(dx: -mask.origin.x, dy: -mask.origin.y))
                } else { maskTex = nil }
                outside = Float(mask?.defaultValue ?? 255) / 255
            }
            let opacity = layer.opacity*layer.fillOpacity*(maskTex == nil ? outside : 1)
            if let group = layer.children {
                try scratch.withPlane(command: command) { plane in
                    try draw(group, into: plane, region: region, context: context, command: command, word: word, scratch: scratch)
                    try target.draw(ink: plane.ink, alpha: plane.alpha, source: .zero, destination: .zero,
                                    size: region.size, opacity: opacity, associated: true, clipped: clipped, mask: maskTex,
                                    maskOrigin: region.origin - (maskRect?.origin ?? .zero), outside: outside, command: command)
                }
            } else if let r = layer.inkRaster {
                let local = region.offsetBy(dx: -r.offset.x, dy: -r.offset.y)
                for coord in TiledSurface.tileCoords(covering: local) {
                    guard let tile = r.tiles[coord] else { continue }
                    let binding: CMYKTileBinding
                    if let value = bindings.value(for: tile.version) { binding = value }
                    else {
                        binding = try CMYKTileBinding(tile, context: context)
                        bindings.store(binding, for: tile.version, bytes: tile.format.byteCount)
                    }
                    let tileRect = TiledSurface.tileRect(coord).offset(by: r.offset)
                    let part = region.intersection(tileRect)
                    try target.draw(ink: binding.ink.texture, alpha: binding.alpha.texture, source: part.origin-tileRect.origin,
                                    destination: part.origin-region.origin, size: part.size, opacity: opacity, associated: false, clipped: clipped,
                                    mask: maskTex, maskOrigin: part.origin - (maskRect?.origin ?? .zero), outside: outside,
                                    command: command, inkLease: binding.ink.residency, alphaLease: binding.alpha.residency)
                }
            }
        }
    }

    private func cpuTile(_ doc: Document, rect: IntRect, into texture: any MTLTexture, conversion: InkColorTransform) throws {
        var pixels = [SIMD4<Float16>](repeating: .zero, count: Tile.size*Tile.size)
        for y in 0..<rect.height {
            let samples = doc.mergedInkRow(at: IntPoint(x: rect.x, y: rect.y+y), width: rect.width)
            if let linearReference {
                for x in samples.indices {
                    let a = Double(samples[x].alpha)
                    let color = try linearReference.linearRGB(SIMD4<Double>(samples[x].straight)) * a
                    pixels[y*Tile.size+x] = SIMD4<Float16>(SIMD4(color, a))
                }
                continue
            }
            let rgb = try conversion.convert(samples.flatMap { s in [s.straight.x,s.straight.y,s.straight.z,s.straight.w] })
            for x in samples.indices {
                let a = samples[x].alpha
                func decode(_ encoded: Float) -> Float {
                    let v = abs(encoded)
                    return copysign(v <= 0.04045 ? v/12.92 : pow((v+0.055)/1.055, 2.4), encoded)
                }
                pixels[y*Tile.size+x] = SIMD4<Float16>(SIMD4(decode(rgb[x*3])*a, decode(rgb[x*3+1])*a, decode(rgb[x*3+2])*a, a))
            }
        }
        pixels.withUnsafeBytes {
            texture.replace(region: MTLRegionMake2D(0,0,Tile.size,Tile.size), mipmapLevel: 0,
                            withBytes: $0.baseAddress!, bytesPerRow: Tile.size*8)
        }
    }
}

/// Sequential tile passes reuse planes after their texture barriers. Only nested
/// groups and clipping runs need concurrent scratch.
private final class CMYKScratch {
    private let context: MetalContext
    private var available: [CMYKComposite] = []

    init(context: MetalContext) { self.context = context }

    func withPlane(command: FrameCommand, _ body: (CMYKComposite) throws -> Void) throws {
        let plane = try available.popLast() ?? CMYKComposite(size: IntSize(width: Tile.size, height: Tile.size), context: context)
        defer { available.append(plane) }
        try plane.clear(context: context, command: command)
        try body(plane)
    }
}
