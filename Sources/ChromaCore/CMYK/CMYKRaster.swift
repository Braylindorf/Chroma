import Foundation
import simd

/// Sparse process raster with independent opacity and integer document placement.
public struct CMYKRaster: Sendable {
    public let format: CMYKFormat
    public var offset: IntPoint
    public private(set) var revision: UInt64 = 0
    public private(set) var tiles: [TileCoord: CMYKTile] = [:]

    public init(format: CMYKFormat, at offset: IntPoint = .zero) {
        self.format = format
        self.offset = offset
    }

    public func sample(at point: IntPoint) -> CMYKSample {
        let local = point - offset
        let coord = TileCoord(x: floorDiv(local.x, Tile.size), y: floorDiv(local.y, Tile.size))
        guard let tile = tiles[coord] else { return .clear }
        let origin = TiledSurface.tileRect(coord).origin
        return tile.sample(at: (local.y-origin.y)*Tile.size + local.x-origin.x)
    }

    public mutating func setTile(_ tile: CMYKTile, at coordinate: TileCoord) {
        precondition(tile.format == format)
        tiles[coordinate] = tile
        revision = Revision.next()
    }

    /// The tile grid with every tile at `coord` moved to `target`, and the samples of each plane rearranged by `copy`.
    package func rearrangingTiles(to target: (TileCoord) -> TileCoord,
                                  _ copy: @escaping @Sendable (UnsafeRawPointer, UnsafeMutableRawPointer, Int) -> Void) -> CMYKRaster {
        let moved = tiles.mappingEachStorage({ $0.storage }) { $0.rearranged(by: copy) }
        var out = self
        out.tiles = Dictionary(uniqueKeysWithValues: moved.map { (target($0.key), $0.value) })
        out.revision = Revision.next()
        return out
    }

    /// Edits only intersecting tiles. The callback receives document coordinates and exact native codes.
    public mutating func edit(_ rect: IntRect, _ body: (IntPoint, CMYKSample) -> CMYKSample) {
        guard !rect.isEmpty else { return }
        revision = Revision.next()
        let local = rect.offsetBy(dx: -offset.x, dy: -offset.y)
        for coord in TiledSurface.tileCoords(covering: local) {
            let tileRect = TiledSurface.tileRect(coord).offset(by: offset)
            let overlap = rect.intersection(tileRect)
            var tile = tiles.removeValue(forKey: coord) ?? CMYKTile(format: format)
            tile.editPlanes { inks, alphas in
                switch format {
                case .cmyk8: Self.editRows(UInt8.self, inks, alphas, tileRect, overlap, body)
                case .cmyk16: Self.editRows(UInt16.self, inks, alphas, tileRect, overlap, body)
                }
            }
            tiles[coord] = tile
        }
    }

    private static func editRows<T: FixedWidthInteger & UnsignedInteger & SIMDScalar>(
        _ type: T.Type, _ inks: UnsafeMutableRawBufferPointer, _ alphas: UnsafeMutableRawBufferPointer,
        _ tile: IntRect, _ rect: IntRect, _ body: (IntPoint, CMYKSample) -> CMYKSample
    ) {
        let ink = inks.bindMemory(to: SIMD4<T>.self)
        let alpha = alphas.bindMemory(to: T.self)
        for y in rect.minY..<rect.maxY {
            var i = (y-tile.y)*Tile.size + rect.x-tile.x
            for x in rect.minX..<rect.maxX {
                let sample = body(IntPoint(x: x, y: y), CMYKSample(ink: SIMD4(truncatingIfNeeded: ink[i]), alpha: UInt16(alpha[i])))
                ink[i] = SIMD4(clamping: sample.ink)
                alpha[i] = T(clamping: sample.alpha)
                i += 1
            }
        }
    }

    public var allocatedBounds: IntRect? {
        tiles.keys.reduce(nil as IntRect?) { $0.union(TiledSurface.tileRect($1).offset(by: offset)) }
    }

    /// Reuses a constant tile for all aligned interior tiles, including during new-document creation.
    public mutating func fill(_ rect: IntRect, with sample: CMYKSample) {
        guard !rect.isEmpty else { return }
        revision = Revision.next()
        let local = rect.offsetBy(dx: -offset.x, dy: -offset.y)
        let uniform = CMYKTile(format: format, filledWith: sample)
        for coord in TiledSurface.tileCoords(covering: local) {
            let tile = TiledSurface.tileRect(coord).offset(by: offset)
            if rect.contains(tile) { tiles[coord] = sample == .clear ? nil : uniform }
            else { edit(tile.intersection(rect)) { _, _ in sample } }
        }
    }
}

public extension Layer {
    /// Native CMYK raster for process-color tools, file writers and the compositor.
    var inkRaster: CMYKRaster? {
        if case .inks(let raster) = content { return raster }
        return nil
    }

    @discardableResult
    mutating func withInks<T>(_ body: (inout CMYKRaster) throws -> T) rethrows -> T? {
        guard case .inks(var raster) = content else { return nil }
        content = .solidColor(.clear)
        defer { content = .inks(raster) }
        return try body(&raster)
    }
}

public extension Document {
    /// Creates native process layers and records the ICC interpretation of their ink numbers.
    init(size: IntSize, resolution: Double = 72, inkFormat: CMYKFormat, profile: CMYKProfile,
         background: CMYKSample? = nil) {
        var raster = CMYKRaster(format: inkFormat)
        if let background { raster.fill(IntRect(size: size), with: background) }
        var layer = Layer(name: background == nil ? "Layer 1" : "Background", content: .inks(raster))
        if background != nil { layer.locks = [.position] }
        self.init(size: size, resolution: resolution, pixelFormat: ColorMode.cmyk.pixelFormat(for: inkFormat.depth), layers: [layer])
        colorMode = .cmyk
        cmykProfile = profile
        foregroundInk = .black(inkFormat)
        backgroundInk = .paper(inkFormat)
    }

    var inkFormat: CMYKFormat? {
        guard colorMode == .cmyk else { return nil }
        switch bitDepth {
        case .eight: return .cmyk8
        case .sixteen: return .cmyk16
        default: return nil
        }
    }
}

public extension CMYKRaster {
    /// PSD layer extents include hidden inks. Skip only pixels with all five samples zero.
    func losslessBounds() -> IntRect? {
        tiles.reduce(nil as IntRect?) { bounds, entry in
            let (coord, tile) = entry
            guard let local = tile.losslessBounds() else { return bounds }
            return bounds.union(local.offset(by: TiledSurface.tileRect(coord).origin + offset))
        }
    }
}

extension CMYKRaster {
    /// Each lane owns a disjoint tile value during the edit. Tile plane access still performs
    /// COW against history, the original stroke backdrop and any Metal texture views.
    package mutating func editIndependentTiles(in rect: IntRect,
        _ edit: @escaping @Sendable (TileCoord, IntRect, inout CMYKTile?) -> Bool) {
        let origin = offset
        let coords = TiledSurface.tileCoords(covering: rect.offset(by: .zero - origin))
        editIndependentTiles(at: coords, parallel: rect.area >= Tile.size * Tile.size, edit)
    }

    package mutating func editIndependentTiles(at coords: [TileCoord], parallel: Bool = true,
        _ edit: @escaping @Sendable (TileCoord, IntRect, inout CMYKTile?) -> Bool) {
        let origin = offset
        struct Job {
            var coord: TileCoord
            var tile: CMYKTile?
            var changed = false
        }
        var jobs = coords.map { Job(coord: $0, tile: tiles.removeValue(forKey: $0)) }
        jobs.withUnsafeMutableBufferPointer { buffer in
            nonisolated(unsafe) let output = buffer
            let run: @Sendable (Int) -> Void = { index in
                let coord = output[index].coord
                let tileRect = TiledSurface.tileRect(coord).offset(by: origin)
                output[index].changed = edit(coord, tileRect, &output[index].tile)
            }
            if parallel && output.count > 1 {
                DispatchQueue.concurrentPerform(iterations: output.count, execute: run)
            } else {
                for index in output.indices { run(index) }
            }
        }
        for job in jobs {
            if let tile = job.tile { tiles[job.coord] = tile }
        }
        if jobs.contains(where: { $0.changed }) { revision = Revision.next() }
    }
}

extension CMYKRaster {
    /// Discards samples outside the document rectangle while retaining fully enclosed tile allocations.
    package mutating func clip(to bounds: IntRect) {
        let offset = offset
        let edges = tiles.keys.filter { !bounds.contains(TiledSurface.tileRect($0).offset(by: offset)) }
        editIndependentTiles(at: edges) { _, tileRect, tile in
            let kept = tileRect.intersection(bounds)
            if kept.isEmpty {
                tile = nil
                return true
            }
            guard var edge = tile else { return false }
            tile = nil
            let bytes = edge.format.sampleBytes
            let column = kept.x - tileRect.x
            let row = kept.y - tileRect.y
            edge.editPlanes { inks, alphas in
                func clear(_ start: Int, _ count: Int) {
                    memset(inks.baseAddress! + start * 4 * bytes, 0, count * 4 * bytes)
                    memset(alphas.baseAddress! + start * bytes, 0, count * bytes)
                }
                clear(0, row * Tile.size)
                for y in row..<(row + kept.height) {
                    let start = y * Tile.size
                    let right = column + kept.width
                    clear(start, column)
                    clear(start + right, Tile.size - right)
                }
                let end = (row + kept.height) * Tile.size
                clear(end, Tile.size * Tile.size - end)
            }
            tile = edge
            return true
        }
    }

    /// Places the extension color beneath any retained off-canvas samples on the Background layer.
    package mutating func fillUnder(_ rect: IntRect, with sample: CMYKSample) {
        let format = format
        let fill = AssociatedInks(sample, format: format)
        let uniform = CMYKTile(format: format, filledWith: sample)
        editIndependentTiles(in: rect) { _, tileRect, tile in
            let area = tileRect.intersection(rect)
            if tile == nil && area == tileRect {
                tile = uniform
                return true
            }
            var edge = tile ?? CMYKTile(format: format)
            tile = nil
            edge.editPlanes { inks, alphas in
                Self.editRows(format, inks, alphas, tileRect, area) { original in
                    if original.alpha == format.maximum { return original }
                    if original.alpha == 0 { return sample }
                    var composite = fill
                    composite.composite(AssociatedInks(original, format: format), opacity: 1)
                    return composite.quantized(to: format)
                }
            }
            tile = edge
            return true
        }
    }

    private static func editRows(_ format: CMYKFormat, _ inks: UnsafeMutableRawBufferPointer,
                                 _ alphas: UnsafeMutableRawBufferPointer, _ tile: IntRect, _ rect: IntRect,
                                 _ body: (CMYKSample) -> CMYKSample) {
        switch format {
        case .cmyk8: editRows(UInt8.self, inks, alphas, tile, rect) { _, sample in body(sample) }
        case .cmyk16: editRows(UInt16.self, inks, alphas, tile, rect) { _, sample in body(sample) }
        }
    }
}
