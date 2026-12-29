import ChromaCore
import Foundation
import Metal

/// An immutable set of layer textures for one composite region. Each pass holds its own
/// snapshot so another compositor can render an older or newer document at the same time.
final class LayerTextureCache {
    struct Raster {
        var tiles: [TileCoord: CompositePlane] = [:]
    }

    struct Mask {
        let revision: UInt64
        let rect: IntRect
        let texture: (any MTLTexture)?
        let defaultValue: Float
        let is16Bit: Bool
        let residency: Metal4Residency.Lease?
    }

    struct TransformedRaster {
        let plane: CompositePlane
        let bounds: IntRect
    }

    struct TransformRequest {
        let preview: TransformPreview
        let layer: Layer
        let content: IntRect
        let region: IntRect
        let wordCoverage: Bool
        let maskShapesEffects: Bool
    }

    private(set) var transformRequests: [TransformRequest] = []
    private(set) var transformedRasters: [LayerID: TransformedRaster] = [:]

    func setTransformedRaster(_ plane: CompositePlane, bounds: IntRect, for layer: LayerID) {
        transformedRasters[layer] = TransformedRaster(plane: plane, bounds: bounds)
    }

    func setMask(_ mask: Mask?, for layer: LayerID, shapesEffects: Bool) {
        if shapesEffects { shapeMasks[layer] = mask }
        else { masks[layer] = mask }
    }

    func mask(for layer: LayerID, shapesEffects: Bool) -> Mask? {
        shapesEffects ? shapeMasks[layer] : masks[layer]
    }

    func effectShapeMask(for layer: LayerID) -> Mask? { effectShapeMasks[layer] }

    private func coverageBinding(_ coverage: LayerCoverage, in region: IntRect, word: Bool,
                               context: MetalContext, needsLinkedMask: Bool) throws -> Mask? {
        guard let revision = coverage.vector?.revision ?? coverage.pixel?.revision else { return nil }
        let rect = needsLinkedMask && coverage.outside > 0 ? region : grid.covering(coverage.vectorCrop).intersection(region)
        let binding = try context.layerTextures.binding(for: coverage, rect: rect, factor: grid.factor,
                                                        word: word, context: context)
        return Mask(revision: revision, rect: rect, texture: binding?.texture,
                    defaultValue: coverage.outside, is16Bit: word, residency: binding?.residency)
    }

    private(set) var rasters: [LayerID: Raster] = [:]
    private(set) var masks: [LayerID: Mask] = [:]
    private var shapeMasks: [LayerID: Mask] = [:]
    private var effectShapeMasks: [LayerID: Mask] = [:]
    let grid: DisplayGrid

    init(grid: DisplayGrid = .full) { self.grid = grid }

    func prepare(_ plan: [RenderLayer], region: IntRect, context: MetalContext,
                 pyramid: LayerPyramid.Pass? = nil, canvas: IntRect = .zero,
                 styleBounds: LayerStyleCache? = nil) throws {
        for node in plan where node.isDrawn {
            let layer = node.layer
            let content = styleBounds?.contentRegion(for: layer.id, drawnIn: region) ?? region
            if node.includesLayer {
                let styled = styleBounds?.parameters[layer.id]?.effects.isEmpty == false
                let pixelShapes = styled && !layer.layerMaskHidesEffects
                let vectorShapes = styled && !layer.vectorMaskHidesEffects
                if let preview = node.transform {
                    transformRequests.append(TransformRequest(preview: preview, layer: layer, content: content, region: region,
                                                              wordCoverage: node.vectorMaskWords,
                                                              maskShapesEffects: pixelShapes))
                } else if let raster = layer.raster {
                    let local = grid.documentRect(content).offsetBy(dx: -raster.offset.x, dy: -raster.offset.y)
                    let source = raster.surface.tiles
                    let coords = TiledSurface.tileCoords(covering: local)
                    var items = Raster()
                    for coord in coords {
                        let rect = grid.tileRect(coord, offset: raster.offset)
                        guard rect.intersects(content) else { continue }
                        if let pyramid {
                            items.tiles[coord] = try pyramid.tile(raster, coord: coord, region: rect, grid: grid, canvas: canvas)
                        } else if let tile = source[coord] {
                            let binding = try context.layerTextures.binding(for: tile, context: context)
                            items.tiles[coord] = CompositePlane(texture: binding.texture, origin: rect.origin,
                                                               tileFormat: binding.tileFormat,
                                                               residency: binding.residency)
                        }
                    }
                    rasters[layer.id] = items
                }
                let linkedPreview = node.transform?.linkedMaskBounds != nil
                let pixel = layer.mask.flatMap { $0.isEnabled && !linkedPreview ? $0 : nil }
                let effectShape = styled && layer.vectorMask == nil && !layer.vectorMaskHidesEffects
                    ? (node.transformedEffectShapeMask ?? layer.effectShapeMask).flatMap { $0.affectsCoverage ? $0 : nil }
                    : nil
                let vector = (node.transformedVectorMask ?? layer.vectorMask ?? effectShape).flatMap { $0.affectsCoverage ? $0 : nil }

                func bind(_ pixel: LayerMask?, _ vector: VectorMask?, shapesEffects: Bool) throws {
                    let sample = shapesEffects ? content : region
                    let coverage = LayerCoverage(pixel: pixel, vector: vector)
                    let mask: Mask?
                    if coverage.vector != nil || coverage.isAdjusted {
                        mask = try coverageBinding(coverage, in: sample, word: node.vectorMaskWords,
                            context: context, needsLinkedMask: linkedPreview && shapesEffects == pixelShapes)
                    } else if let pixel {
                        let rect = grid.covering(pixel.bounds.offset(by: pixel.origin)).intersection(sample)
                        let binding: LayerTextureStore.Binding?
                        if let pyramid {
                            binding = try pyramid.mask(pixel, region: rect, grid: grid, canvas: shapesEffects ? .zero : canvas)
                        } else {
                            binding = try context.layerTextures.binding(for: pixel,
                                crop: rect.offsetBy(dx: -pixel.origin.x, dy: -pixel.origin.y), context: context)
                        }
                        mask = Mask(revision: pixel.revision, rect: rect, texture: binding?.texture,
                                    defaultValue: Float(pixel.defaultValue) / 255, is16Bit: pixel.is16Bit,
                                    residency: binding?.residency)
                    } else { mask = nil }
                    setMask(mask, for: layer.id, shapesEffects: shapesEffects)
                }

                if pixelShapes == vectorShapes {
                    try bind(pixel, vector, shapesEffects: pixelShapes)
                } else {
                    try bind(pixel, nil, shapesEffects: pixelShapes)
                    try bind(nil, vector, shapesEffects: vectorShapes)
                }
                if let effectShape {
                    if pixel == nil || pixelShapes != vectorShapes {
                        effectShapeMasks[layer.id] = mask(for: layer.id, shapesEffects: vectorShapes)
                    } else {
                        effectShapeMasks[layer.id] = try coverageBinding(
                            LayerCoverage(pixel: nil, vector: effectShape), in: content,
                            word: node.vectorMaskWords, context: context, needsLinkedMask: false)
                    }
                }
            }
            if !node.children.isEmpty {
                let childRegion: IntRect
                if let styleBounds, let board = layer.artboard {
                    childRegion = content.intersection(grid.covering(board.rect.intersection(styleBounds.documentBounds)))
                    if childRegion.isEmpty { continue }
                } else {
                    childRegion = content
                }
                try prepare(node.children, region: childRegion, context: context, pyramid: pyramid, canvas: canvas,
                            styleBounds: styleBounds)
            }
        }
    }
}

/// A bounded device-wide store. Tile versions and mask revision/crop keys identify immutable
/// uploads even across documents, history states and independent command producers.
// NSCache synchronizes lookup and publication. Keys and entries are immutable after creation.
final class LayerTextureStore: @unchecked Sendable {
    private static let fullyRevealingWords = [UInt16](repeating: .max, count: 8192)

    private enum Key: Hashable {
        case tile(PixelFormat, UInt64)
        case uniform(PixelFormat, UInt64, UInt64)
        case mask(UInt64, IntRect)
        case coverage(UInt64?, UInt64?, IntPoint?, UInt8?, IntRect, Int, Bool)
    }

    private final class CacheKey: NSObject {
        let value: Key
        init(_ value: Key) { self.value = value }
        override var hash: Int { value.hashValue }
        override func isEqual(_ object: Any?) -> Bool { (object as? CacheKey)?.value == value }
    }

    final class Binding {
        let texture: any MTLTexture
        let tileFormat: PixelFormat?
        let residency: Metal4Residency.Lease?

        init(_ texture: any MTLTexture, context: MetalContext, backing: (any MTLBuffer)? = nil,
             tileFormat: PixelFormat? = nil) {
            self.texture = texture
            self.tileFormat = tileFormat
            residency = context.registerDisplayResource(texture, backing: backing ?? (texture as any MTLResource),
                                                        deferUntilUsed: true)
        }
    }

    private let cache: NSCache<CacheKey, Binding> = {
        let cache = NSCache<CacheKey, Binding>()
        cache.name = "Chroma layer textures"
        cache.totalCostLimit = 40 * 1024 * 1024
        cache.countLimit = 8192
        return cache
    }()

    private let opaqueWordMasks: NSCache<NSNumber, NSNumber> = {
        let cache = NSCache<NSNumber, NSNumber>()
        cache.countLimit = 512
        return cache
    }()

    func texture(for tile: Tile, context: MetalContext) throws -> any MTLTexture {
        try binding(for: tile, context: context).texture
    }

    func binding(for tile: Tile, context: MetalContext) throws -> Binding {
        let storage = tile.storage
        let key: Key
        if let bits = tile.uniformPixelBits {
            let extra = tile.format == .rgba32f ? storage.baseAddress.load(as: UInt64.self) : 0
            key = .uniform(tile.format, bits, extra)
        } else {
            key = .tile(tile.format, tile.version)
        }
        return try lookup(key, cost: storage.byteCount, context: context, tileFormat: tile.format) {
            try makeTexture(for: tile, context: context)
        }
    }

    func makeTexture(for tile: Tile, context: MetalContext, aliasStorage: Bool = true) throws -> any MTLTexture {
        let storage = tile.storage
        let format = tile.format.metalFormat
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format,
            width: Tile.size, height: Tile.size, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = .shaderRead
        // The texture retains its buffer, which retains the original storage across writes and eviction.
        if aliasStorage, let buffer = context.device.makeBuffer(bytesNoCopy: storage.baseAddress,
            length: storage.byteCount, options: .storageModeShared, deallocator: { [storage] _, _ in
                withExtendedLifetime(storage) {}
            }),
           let texture = buffer.makeTexture(descriptor: descriptor, offset: 0, bytesPerRow: storage.bytesPerRow) {
            return texture
        }
        let texture = try context.makeTexture(width: Tile.size, height: Tile.size, format: format, usage: .shaderRead)
        texture.replace(region: MTLRegionMake2D(0, 0, Tile.size, Tile.size), mipmapLevel: 0,
                        withBytes: storage.baseAddress, bytesPerRow: storage.bytesPerRow)
        return texture
    }

    func binding(for mask: LayerMask, crop: IntRect, context: MetalContext) throws -> Binding? {
        guard !crop.isEmpty else { return nil }
        if mask.defaultValue == .max, !mask.hasPaintDamage, let words = mask.wordBuffer, revealsEntirePlane(words, revision: mask.revision) {
            return nil
        }
        let revision = mask.coverageRevision(in: crop.offset(by: mask.origin))
        return try lookup(.mask(revision, crop), context: context) {
            // Crop has already been intersected with the mask.
            try context.makeMaskTexture(mask, rect: crop)
        }
    }

    func binding(for coverage: LayerCoverage, rect: IntRect, factor: Int, word: Bool,
                 context: MetalContext) throws -> Binding? {
        guard !rect.isEmpty else { return nil }
        let footprint = DisplayGrid(factor: factor).documentRect(rect)
        let key = Key.coverage(coverage.vector?.revision, coverage.pixel?.coverageRevision(in: footprint), coverage.pixel?.origin,
                                 coverage.pixel?.defaultValue, rect, factor, word)
        return try lookup(key, context: context) {
            let mask = try coverage.rasterizedVector(in: rect, factor: factor, word: word)
            return try context.makeMaskTexture(mask, rect: IntRect(size: rect.size))
        }
    }

    func removeAll() {
        cache.removeAllObjects()
        opaqueWordMasks.removeAllObjects()
    }

    private func revealsEntirePlane(_ words: GrayMask16, revision: UInt64) -> Bool {
        let key = NSNumber(value: revision)
        if let cached = opaqueWordMasks.object(forKey: key) { return cached.boolValue }
        let opaque = words.data.withUnsafeBytes { samples in
            Self.fullyRevealingWords.withUnsafeBytes { full in
                guard let start = samples.baseAddress, let reference = full.baseAddress else { return true }
                for offset in stride(from: 0, to: samples.count, by: full.count) {
                    let bytes = min(full.count, samples.count - offset)
                    guard memcmp(start + offset, reference, bytes) == 0 else { return false }
                }
                return true
            }
        }
        opaqueWordMasks.setObject(NSNumber(value: opaque), forKey: key)
        return opaque
    }

    private func lookup(_ key: Key, cost: Int? = nil, context: MetalContext, tileFormat: PixelFormat? = nil,
                        make: () throws -> (any MTLTexture)?) throws -> Binding {
        // NSCache autoreleases its lookup results. Drain that reference here so the
        // cache and GPU submissions control the lifetime of a binding after eviction.
        try autoreleasepool {
            let key = CacheKey(key)
            if let cached = cache.object(forKey: key) { return cached }
            guard let texture = try make() else { throw RenderError.commandFailure(nil) }
            // Concurrent misses can upload the same immutable value. Neither encoder waits for
            // the other to upload and each keeps its chosen texture alive until its pass finishes.
            if let cached = cache.object(forKey: key) { return cached }
            let backing = texture.buffer
            let bytes = backing == nil ? texture.allocatedSize : cost ?? texture.allocatedSize
            let binding = Binding(texture, context: context, backing: backing, tileFormat: tileFormat)
            cache.setObject(binding, forKey: key, cost: bytes)
            return binding
        }
    }
}
