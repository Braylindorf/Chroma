import Darwin
import Dispatch
import Foundation

/// Tile index in a `TiledSurface`. Tile (tx, ty) covers pixels tx*256 ..< (tx+1)*256 (and likewise y).
public struct TileCoord: Hashable, Codable, Sendable {
    public var x: Int
    public var y: Int
    public init(x: Int, y: Int) { self.x = x; self.y = y }
}

/// One 256×256 block of pixels in a `PixelFormat`, backed by page-aligned `TileStorage`.
/// Copy-on-write: copies share storage until one is mutated. `version` changes on every mutation;
/// GPU caches compare it to decide what to re-upload.
public struct Tile: Sendable {
    public static let size = 256
    /// Components (not bytes) in a tile's premultiplied Float16 working representation.
    public static let componentCount = size * size * 4

    public private(set) var storage: TileStorage
    public internal(set) var version: UInt64

    public var format: PixelFormat { storage.format }

    /// A transparent tile.
    public init(format: PixelFormat = .rgba16f) {
        storage = TileStorage.clear(format)
        version = Revision.next()
    }

    /// A tile from premultiplied Float16 components (`componentCount` values), stored as `format`.
    public init(pixels: [Float16], format: PixelFormat = .rgba16f) {
        precondition(pixels.count == Tile.componentCount)
        let s = TileStorage(format: format, zeroed: false)
        pixels.withUnsafeBufferPointer { PixelConversion.fromFloat16($0.baseAddress!, s.baseAddress, format: format, count: Tile.size * Tile.size) }
        storage = TileStorage.interned(s)
        version = Revision.next()
    }

    /// A tile from raw bytes already in `format` (deserializers). `bytes.count` must equal the tile byte size.
    public init(format: PixelFormat, bytes: UnsafeRawBufferPointer) {
        let s = TileStorage(format: format, zeroed: false)
        precondition(bytes.count == s.byteCount, "tile byte count mismatch")
        memcpy(s.baseAddress, bytes.baseAddress!, s.byteCount)
        storage = TileStorage.interned(s)
        version = Revision.next()
    }

    /// Premultiplied Float16 components. **Slow path** (allocates and converts) kept for compatibility;
    /// hot code should use `withUnsafeBytes` and `format`.
    public var pixels: [Float16] {
        [Float16](unsafeUninitializedCapacity: Tile.componentCount) { buf, n in
            PixelConversion.toFloat16(storage.baseAddress, format: format, buf.baseAddress!, count: Tile.size * Tile.size)
            n = Tile.componentCount
        }
    }

    /// Raw bytes in `format` (row-major, `storage.bytesPerRow` per row).
    public func withUnsafeBytes<R>(_ body: (UnsafeRawBufferPointer) throws -> R) rethrows -> R {
        try body(UnsafeRawBufferPointer(start: storage.baseAddress, count: storage.byteCount))
    }

    /// Bit pattern shared by every pixel (tagged by format), or nil. Uniform tiles share storage.
    public var uniformPixelBits: UInt64? { storage.uniformBits }

    public var isFullyTransparent: Bool {
        if let bits = storage.uniformBits { return bits == TileStorage.clear(format).uniformBits! || isAlphaZero(bits) }
        let p = storage.baseAddress
        switch format {
        case .rgba8:
            let b = p.assumingMemoryBound(to: UInt8.self)
            var i = 3
            while i < storage.byteCount { if b[i] != 0 { return false }; i += 4 }
            return true
        case .rgba32f:
            let floats = p.assumingMemoryBound(to: Float.self)
            for i in stride(from: 3, to: Tile.componentCount, by: 4) where floats[i] != 0 { return false }
            return true
        case .rgba16u:
            let words = p.assumingMemoryBound(to: UInt16.self)
            for i in stride(from: 3, to: Tile.componentCount, by: 4) where words[i] != 0 { return false }
            return true
        case .rgba16f:
            let h = p.assumingMemoryBound(to: Float16.self)
            var i = 3
            let n = storage.byteCount / 2
            while i < n { if h[i] != 0 { return false }; i += 4 }
            return true
        }
    }

    private func isAlphaZero(_ bits: UInt64) -> Bool {
        switch format {
        case .rgba8: (bits >> 24) & 0xFF == 0
        case .rgba16u: bits >> 48 == 0
        case .rgba16f: Float16(bitPattern: UInt16((bits >> 48) & 0xFFFF)) == 0
        case .rgba32f: Float(bitPattern: UInt32(bits >> 32)) == 0
        }
    }

    /// Premultiplied pixel at tile-local coordinates.
    @inline(__always) func pixel(_ x: Int, _ y: Int) -> SIMD4<Float> {
        PixelConversion.read(storage.baseAddress, at: y * Tile.size + x, format: format)
    }

    /// Tight bounds of non-transparent pixels in tile-local coordinates.
    package func opaqueBounds() -> IntRect? { bounds(includingHiddenColor: false) }

    func bounds(includingHiddenColor: Bool) -> IntRect? {
        if let bits = storage.uniformBits {
            let clear = includingHiddenColor ? bits == 0 : isFullyTransparent
            return clear ? nil : IntRect(size: IntSize(width: Tile.size, height: Tile.size))
        }
        let base = storage.baseAddress
        switch format {
        case .rgba8:
            let pixels = base.assumingMemoryBound(to: UInt32.self)
            return Self.bounds { pixels[$0] & 0xFF00_0000 != 0 }
        case .rgba16u:
            let mask = includingHiddenColor ? UInt64.max : 0xFFFF_0000_0000_0000
            let pixels = base.assumingMemoryBound(to: UInt64.self)
            return Self.bounds { pixels[$0] & mask != 0 }
        case .rgba16f:
            let samples = base.assumingMemoryBound(to: Float16.self)
            return Self.bounds { samples[$0 * 4 + 3] != 0 }
        case .rgba32f:
            let samples = base.assumingMemoryBound(to: Float.self)
            return Self.bounds { samples[$0 * 4 + 3] != 0 }
        }
    }

    /// Tight bounds of the pixels that `isSet` accepts, given their index in the tile.
    @inline(__always)
    private static func bounds(_ isSet: (Int) -> Bool) -> IntRect? {
        let side = Tile.size
        func hasSamples(in y: Int) -> Bool {
            for x in 0..<side where isSet(y * side + x) { return true }
            return false
        }
        guard let top = (0..<side).first(where: { hasSamples(in: $0) }),
              let bottom = (top..<side).last(where: { hasSamples(in: $0) }) else { return nil }
        // Only visit columns that could expand the bounds found by the previous rows.
        var left = side
        var right = -1
        for y in top...bottom {
            let row = y * side
            for x in 0..<left where isSet(row + x) {
                left = x
                break
            }
            for x in ((right + 1)..<side).reversed() where isSet(row + x) {
                right = x
                break
            }
            if left == 0 && right == side - 1 { break }
        }
        return IntRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1)
    }

    /// In-place mutation of the raw bytes. Copies first unless the storage is uniquely owned and not
    /// interned, then re-interns uniform results and bumps `version`.
    mutating func withMutableBytes(_ body: (UnsafeMutableRawPointer) throws -> Void) rethrows {
        if !isKnownUniquelyReferenced(&storage) || storage.uniformBits != nil {
            storage = storage.copy()
        }
        defer {
            storage = TileStorage.interned(storage)
            version = Revision.next()
        }
        try body(storage.baseAddress)
    }

    /// Mutates an existing tile without invalidating its texture when the encoded pixels agree.
    mutating func editBytes(_ edit: (UnsafeMutableRawPointer) -> Bool) -> Bool {
        if !isKnownUniquelyReferenced(&storage) || storage.uniformBits != nil {
            let copy = storage.copy()
            guard edit(copy.baseAddress) else { return false }
            storage = copy
        } else if !edit(storage.baseAddress) {
            return false
        }
        storage = TileStorage.interned(storage)
        version = Revision.next()
        return true
    }

    /// The same pixels in other places, written by `copy` from these bytes to new ones.
    fileprivate func rearranged(by copy: (UnsafeRawPointer, UnsafeMutableRawPointer) -> Void) -> Tile {
        guard storage.uniformBits == nil else { return self }
        let output = TileStorage(format: format, zeroed: false)
        copy(storage.baseAddress, output.baseAddress)
        guard memcmp(output.baseAddress, storage.baseAddress, storage.byteCount) != 0 else { return self }
        var result = self
        result.storage = output
        result.version = Revision.next()
        return result
    }

    /// This tile converted to `format` (same pixels, modulo quantization).
    public func converted(to format: PixelFormat) -> Tile {
        if format == self.format { return self }
        if storage === TileStorage.clear(self.format) { return Tile(format: format) }
        var result = Tile(format: format)
        let output = TileStorage(format: format, zeroed: false)
        if (self.format == .rgba8 && format == .rgba16u) || (self.format == .rgba16u && format == .rgba8) {
            PixelConversion.convertStraightIntegers(storage.baseAddress, to: output.baseAddress, from: self.format,
                                                    count: Tile.size * Tile.size)
        } else if self.format == .rgba16f {
            PixelConversion.fromFloat16(storage.baseAddress.assumingMemoryBound(to: Float16.self),
                                        output.baseAddress, format: format, count: Tile.size * Tile.size)
        } else if format == .rgba16f {
            PixelConversion.toFloat16(storage.baseAddress, format: self.format,
                                      output.baseAddress.assumingMemoryBound(to: Float16.self), count: Tile.size * Tile.size)
        } else {
            for i in 0..<(Tile.size * Tile.size) {
                PixelConversion.write(PixelConversion.read(storage.baseAddress, at: i, format: self.format),
                                      to: output.baseAddress, at: i, format: format)
            }
        }
        result.storage = TileStorage.interned(output)
        return result
    }
}

/// Sparse, unbounded raster storage made of copy-on-write tiles. Missing tiles are transparent.
///
/// Value semantics: copying a surface is O(tile count) pointer copies, and mutating one tile
/// copies only that tile. History snapshots therefore share untouched tiles for free.
///
/// Coordinates are surface-local pixels; a layer places its surface in the document with
/// `RasterContent.offset`. Negative coordinates are allowed (pixels hanging off the canvas are kept).
/// `read`/`write`/`modify` always use premultiplied Float16 `PixelBuffer`s; tiles convert to `format`.
public struct TiledSurface: Sendable {
    public static let tileSize = Tile.size
    public private(set) var tiles: [TileCoord: Tile] = [:]
    /// Storage format of every tile in this surface.
    public private(set) var format: PixelFormat
    package private(set) var storageRevision: UInt64 = 0

    public init(format: PixelFormat = .rgba16f) { self.format = format }

    /// Surface containing `buffer` with its top-left at `origin`.
    public init(buffer: PixelBuffer, origin: IntPoint = .zero, format: PixelFormat = .rgba16f) {
        self.format = format
        write(buffer, at: origin)
        prune()
    }

    public var isEmpty: Bool { tiles.isEmpty }

    public static func tileRect(_ c: TileCoord) -> IntRect {
        IntRect(x: c.x * tileSize, y: c.y * tileSize, width: tileSize, height: tileSize)
    }
    public static func tileCoords(covering rect: IntRect) -> [TileCoord] {
        guard !rect.isEmpty else { return [] }
        let tx0 = floorDiv(rect.minX, tileSize), ty0 = floorDiv(rect.minY, tileSize)
        let tx1 = floorDiv(rect.maxX - 1, tileSize), ty1 = floorDiv(rect.maxY - 1, tileSize)
        var out: [TileCoord] = []
        out.reserveCapacity((tx1 - tx0 + 1) * (ty1 - ty0 + 1))
        for ty in ty0...ty1 { for tx in tx0...tx1 { out.append(TileCoord(x: tx, y: ty)) } }
        return out
    }

    /// Union of allocated tile rects (cheap, conservative).
    public var allocatedBounds: IntRect? {
        var r: IntRect? = nil
        for c in tiles.keys { r = r.union(Self.tileRect(c)) }
        return r
    }

    /// Tight bounds of non-transparent pixels (scans allocated tiles).
    public func contentBounds() -> IntRect? {
        bounds(includingHiddenColor: false)
    }

    /// Bounds of retained samples. An exact 16-bit sample can carry color at zero alpha.
    public func losslessBounds() -> IntRect? {
        bounds(includingHiddenColor: format == .rgba16u)
    }

    private func bounds(includingHiddenColor: Bool) -> IntRect? {
        var r: IntRect? = nil
        for (c, t) in tiles {
            if let b = t.bounds(includingHiddenColor: includingHiddenColor) {
                r = r.union(b.offset(by: Self.tileRect(c).origin))
            }
        }
        return r
    }

    /// Premultiplied pixel at a surface coordinate.
    public func pixel(at p: IntPoint) -> SIMD4<Float> {
        let c = TileCoord(x: floorDiv(p.x, Self.tileSize), y: floorDiv(p.y, Self.tileSize))
        guard let t = tiles[c] else { return .zero }
        return t.pixel(p.x - c.x * Self.tileSize, p.y - c.y * Self.tileSize)
    }

    /// Copies a rectangle out into a premultiplied Float16 buffer (transparent where no tile exists).
    public func read(_ rect: IntRect) -> PixelBuffer {
        var out = PixelBuffer(width: max(0, rect.width), height: max(0, rect.height))
        guard !rect.isEmpty, !tiles.isEmpty else { return out }
        let outW = out.width
        let rows = TileRows(rect)
        out.data.withUnsafeMutableBufferPointer { d in
            // The synchronous workers write disjoint tile rows of this buffer.
            nonisolated(unsafe) let output = d.baseAddress!
            rows.forEach { row in
                for c in rows.coords(in: row) {
                    guard let t = tiles[c], t.storage !== TileStorage.clear(t.format) else { continue }
                    let tr = Self.tileRect(c)
                    let r = tr.intersection(rect)
                    let bpp = t.format.bytesPerPixel
                    let base = t.storage.baseAddress
                    for y in r.minY..<r.maxY {
                        let si = ((y - tr.y) * Tile.size + r.x - tr.x) * bpp
                        let di = ((y - rect.y) * outW + r.x - rect.x) * 4
                        PixelConversion.toFloat16(base + si, format: t.format, output + di, count: r.width)
                    }
                }
            }
        }
        return out
    }

    /// Replaces pixels in the area covered by `buffer` (placed at `origin`). Allocates tiles as needed.
    /// Tiles touched only by fully transparent pixels are not allocated.
    public mutating func write(_ buffer: PixelBuffer, at origin: IntPoint) {
        let rect = IntRect(origin: origin, size: buffer.size)
        guard !rect.isEmpty else { return }
        if let pixel = buffer.deferredFillPixel {
            writeFill(pixel, in: rect)
        } else {
            writePixels(buffer, comparedTo: nil, in: rect)
        }
    }

    /// Writes changed tiles directly from a working buffer, without extracting per-tile buffers.
    package mutating func writeChanges(_ buffer: PixelBuffer, comparedTo original: PixelBuffer, at origin: IntPoint) {
        precondition(buffer.size == original.size)
        guard !buffer.size.isEmpty else { return }
        writePixels(buffer, comparedTo: original, in: IntRect(origin: origin, size: buffer.size))
    }

    private mutating func writePixels(_ buffer: PixelBuffer, comparedTo original: PixelBuffer?, in rect: IntRect) {
        let rows = TileRows(rect)
        let format = self.format
        buffer.data.withUnsafeBufferPointer { src in
            func write(comparedTo before: UnsafePointer<Float16>?) {
                let pixels = TileWrite(rect: rect, format: format, src: src.baseAddress!, before: before)
                if rows.isParallel {
                    let existing = tiles
                    // Workers only read existing tiles and each publishes one independent row.
                    let changes = [[(TileCoord, Tile)]](unsafeUninitializedCapacity: rows.count) { result, initialized in
                        nonisolated(unsafe) let output = result.baseAddress!
                        rows.forEach { row in
                            let edits = rows.coords(in: row).compactMap { coord -> (TileCoord, Tile)? in
                                guard pixels.needsWrite(at: coord, existing: existing[coord] != nil) else { return nil }
                                var tile = existing[coord] ?? Tile(format: format)
                                pixels.write(at: coord, to: &tile)
                                if existing[coord] == nil && tile.storage === TileStorage.clear(format) { return nil }
                                return (coord, tile)
                            }
                            (output + row).initialize(to: Array(edits))
                        }
                        initialized = rows.count
                    }
                    for row in changes { for (coord, tile) in row { tiles[coord] = tile } }
                    if changes.contains(where: { !$0.isEmpty }) { storageRevision = Revision.next() }
                } else {
                    for row in 0..<rows.count {
                        for coord in rows.coords(in: row) {
                            guard pixels.needsWrite(at: coord, existing: tiles[coord] != nil) else { continue }
                            let existed = tiles[coord] != nil
                            pixels.write(at: coord, to: &tiles[coord, default: Tile(format: format)])
                            if !existed && tiles[coord]?.storage === TileStorage.clear(format) { tiles[coord] = nil }
                            else { storageRevision = tiles[coord]?.version ?? storageRevision }
                        }
                    }
                }
            }
            if let original { original.data.withUnsafeBufferPointer { write(comparedTo: $0.baseAddress) } }
            else { write(comparedTo: nil) }
        }
    }

    /// Edits a tile in its native format. Return true only when bytes were changed.
    /// An untouched, previously missing tile remains unallocated.
    package mutating func editTileBytes(at coord: TileCoord, _ edit: (UnsafeMutableRawPointer) -> Bool) -> Bool {
        let existed = tiles[coord] != nil
        let changed = tiles[coord, default: Tile(format: format)].editBytes(edit)
        if !existed && tiles[coord]?.storage === TileStorage.clear(format) { tiles[coord] = nil }
        if changed { storageRevision = tiles[coord]?.version ?? Revision.next() }
        return changed
    }

    /// Edits independent native-format tiles in parallel. Callers supply distinct coordinates;
    /// each callback may borrow only its tile's bytes.
    package mutating func editIndependentTiles(at coordinates: [TileCoord], lanes: Int,
                                               _ edit: @Sendable (TileCoord, UnsafeMutableRawPointer) -> Bool) -> [TileCoord] {
        guard !coordinates.isEmpty else { return [] }
        let format = self.format
        var jobs = coordinates.map { coord in
            TileByteEdit(coord: coord, existing: tiles.removeValue(forKey: coord), format: format)
        }
        jobs.withUnsafeMutableBufferPointer { buffer in
            // Each synchronous job exclusively owns a distinct element of this buffer.
            nonisolated(unsafe) let output = buffer
            let lanes = min(max(1, lanes), output.count)
            DispatchQueue.concurrentPerform(iterations: lanes) { lane in
                for index in stride(from: lane, to: output.count, by: lanes) { output[index].run(edit) }
            }
        }
        var changed: [TileCoord] = []
        for job in jobs {
            if job.existed || job.changed { tiles[job.coord] = job.tile }
            if job.changed { changed.append(job.coord) }
        }
        if !changed.isEmpty { storageRevision = Revision.next() }
        return changed
    }

    private mutating func writeFill(_ pixel: SIMD4<Float16>, in rect: IntRect) {
        fill(premultiplied: SIMD4<Float>(pixel), in: rect)
    }

    /// Fills a rectangle directly in the surface's native representation.
    package mutating func fill(premultiplied pixel: SIMD4<Float>, in rect: IntRect) {
        guard !rect.isEmpty else { return }
        let format = self.format
        let bpp = format.bytesPerPixel
        var pattern = SIMD2<UInt64>.zero
        withUnsafeMutableBytes(of: &pattern) { bytes in
            PixelConversion.write(pixel, to: bytes.baseAddress!, at: 0, format: format)
        }
        func fill(_ dst: UnsafeMutableRawPointer, pixels: Int) {
            Self.repeatPixel(&pattern, to: dst, pixels: pixels, bytesPerPixel: bpp)
        }
        var full: TileStorage?
        for coord in Self.tileCoords(covering: rect) {
            let tile = Self.tileRect(coord)
            let hit = tile.intersection(rect)
            if tiles[coord] == nil && pattern == .zero { continue }
            if hit == tile {
                if full == nil {
                    let s = TileStorage(format: format, zeroed: false)
                    fill(s.baseAddress, pixels: Tile.size * Tile.size)
                    full = TileStorage.interned(s)
                }
                tiles[coord, default: Tile(format: format)].replaceStorage(full!)
            } else {
                tiles[coord, default: Tile(format: format)].withMutableBytes { d in
                    for y in hit.minY..<hit.maxY {
                        fill(d + ((y - tile.y) * Tile.size + hit.x - tile.x) * bpp, pixels: hit.width)
                    }
                }
            }
            storageRevision = tiles[coord]?.version ?? storageRevision
        }
    }

    /// Read-modify-write through a half-float working buffer. Use native word edits for exact UInt16 tiles.
    public mutating func modify(_ rect: IntRect, _ body: (inout PixelBuffer) throws -> Void) rethrows {
        guard format != .rgba16u else {
            assertionFailure("TiledSurface.modify cannot edit exact UInt16 tiles.")
            return
        }
        guard !rect.isEmpty else { return }
        var buf = read(rect)
        try body(&buf)
        precondition(buf.width == rect.width && buf.height == rect.height, "modify() must not resize the buffer")
        write(buf, at: rect.origin)
    }

    /// Makes `rect` transparent.
    public mutating func clear(_ rect: IntRect) {
        for c in Self.tileCoords(covering: rect) where tiles[c] != nil {
            let tr = Self.tileRect(c)
            if rect.contains(tr) { setTile(nil, at: c); continue }
            write(PixelBuffer(width: rect.intersection(tr).width, height: rect.intersection(tr).height),
                  at: rect.intersection(tr).origin)
        }
    }

    /// Drops transparent tiles, retaining exact 16-bit tiles that carry hidden color.
    public mutating func prune() {
        let oldCount = tiles.count
        if format == .rgba16u {
            for (c, tile) in tiles where tile.storage === TileStorage.clear(format) { tiles[c] = nil }
        } else {
            for (c, tile) in tiles where tile.isFullyTransparent { tiles[c] = nil }
        }
        if tiles.count != oldCount { storageRevision = Revision.next() }
    }

    /// Replaces a whole tile (deserializers, GPU readback). A tile in another format is converted.
    public mutating func setTile(_ tile: Tile?, at c: TileCoord) {
        tiles[c] = tile.map { $0.format == format ? $0 : $0.converted(to: format) }
        storageRevision = Revision.next()
    }

    /// The same pixels stored as `format` (Image ▸ Mode). Uniform tiles stay shared.
    public func converted(to format: PixelFormat) -> TiledSurface {
        guard format != self.format else { return self }
        return mapTiles(to: format) { $0.converted(to: format) }
    }

    /// Transforms raster colors before quantizing to the destination format.
    package func mapPixels(to format: PixelFormat, _ transform: @escaping @Sendable (SIMD4<Float>) -> SIMD4<Float>) -> TiledSurface {
        mapTiles(to: format) { tile in
            if tile.storage === TileStorage.clear(tile.format) { return Tile(format: format) }
            let output = TileStorage(format: format, zeroed: false)
            let source = tile.storage.baseAddress
            if tile.uniformPixelBits != nil {
                var pattern = SIMD2<UInt64>.zero
                withUnsafeMutableBytes(of: &pattern) {
                    PixelConversion.write(transform(PixelConversion.read(source, at: 0, format: tile.format)),
                                          to: $0.baseAddress!, at: 0, format: format)
                }
                Self.repeatPixel(&pattern, to: output.baseAddress, pixels: Tile.size * Tile.size, bytesPerPixel: format.bytesPerPixel)
            } else {
                for i in 0..<(Tile.size * Tile.size) {
                    PixelConversion.write(transform(PixelConversion.read(source, at: i, format: tile.format)),
                                          to: output.baseAddress, at: i, format: format)
                }
            }
            var result = Tile(format: format)
            result.replaceStorage(TileStorage.interned(output))
            return result
        }
    }

    /// The tile grid with every tile at `coord` moved to `target`, and its pixels rearranged by `copy` into a tile of its own.
    /// Uniform tiles stay shared, and so does a tile whose pixels land where they were.
    package func rearrangingTiles(to target: (TileCoord) -> TileCoord,
                                  _ copy: @escaping @Sendable (UnsafeRawPointer, UnsafeMutableRawPointer) -> Void) -> TiledSurface {
        let moved = mapTiles(to: format) { $0.rearranged(by: copy) }
        var out = moved
        out.tiles = Dictionary(uniqueKeysWithValues: moved.tiles.map { (target($0.key), $0.value) })
        return out
    }

    private func mapTiles(to format: PixelFormat, _ transform: @escaping @Sendable (Tile) -> Tile) -> TiledSurface {
        var out = TiledSurface(format: format)
        out.tiles = tiles.mappingEachStorage({ $0.storage }, transform)
        if !out.tiles.isEmpty { out.storageRevision = Revision.next() }
        return out
    }

    private static func repeatPixel(_ pattern: inout SIMD2<UInt64>, to output: UnsafeMutableRawPointer,
                                    pixels: Int, bytesPerPixel: Int) {
        switch bytesPerPixel {
        case 4: memset_pattern4(output, &pattern, pixels * 4)
        case 8: memset_pattern8(output, &pattern, pixels * 8)
        default:
            precondition(bytesPerPixel == 16)
            memset_pattern16(output, &pattern, pixels * 16)
        }
    }

    /// Largest tile version, a cheap "has anything changed" fingerprint (0 when empty).
    public var maxVersion: UInt64 { tiles.values.reduce(0) { max($0, $1.version) } }

    /// Bytes of tile storage, counting shared (uniform/copy-on-write) storages once.
    public var storageBytes: Int {
        var seen = Set<ObjectIdentifier>()
        var total = 0
        for t in tiles.values where seen.insert(ObjectIdentifier(t.storage)).inserted { total += t.storage.byteCount }
        return total
    }
}

extension Tile {
    mutating func replaceStorage(_ s: TileStorage) {
        storage = s
        version = Revision.next()
    }
}

/// Split large rectangles along tile boundaries so threads never share write destinations.
private struct TileRows: Sendable {
    let x: ClosedRange<Int>
    let y: ClosedRange<Int>
    let isParallel: Bool
    var count: Int { y.count }

    init(_ rect: IntRect) {
        x = floorDiv(rect.minX, Tile.size)...floorDiv(rect.maxX - 1, Tile.size)
        y = floorDiv(rect.minY, Tile.size)...floorDiv(rect.maxY - 1, Tile.size)
        isParallel = y.count > 1 && rect.width * rect.height >= 512 * 512
    }

    func coords(in row: Int) -> LazyMapSequence<ClosedRange<Int>, TileCoord> {
        x.lazy.map { TileCoord(x: $0, y: y.lowerBound + row) }
    }

    func forEach(_ body: @Sendable (Int) -> Void) {
        if isParallel { DispatchQueue.concurrentPerform(iterations: count, execute: body) }
        else { for row in 0..<count { body(row) } }
    }
}

/// The source pointers are read-only and outlive the synchronous tile workers.
private struct TileWrite: @unchecked Sendable {
    let rect: IntRect
    let format: PixelFormat
    let src: UnsafePointer<Float16>
    let before: UnsafePointer<Float16>?

    private func sourceIndex(_ x: Int, _ y: Int) -> Int {
        ((y - rect.y) * rect.width + x - rect.x) * 4
    }

    func needsWrite(at coord: TileCoord, existing: Bool) -> Bool {
        let hit = rect.intersection(TiledSurface.tileRect(coord))
        if let before {
            let bytes = hit.width * PixelBuffer.bytesPerPixel
            let changed = (hit.minY..<hit.maxY).contains { y in
                let i = sourceIndex(hit.x, y)
                return memcmp(src + i, before + i, bytes) != 0
            }
            if !changed { return false }
        }
        if existing { return true }
        return (hit.minY..<hit.maxY).contains { y in
            let start = sourceIndex(hit.x, y) + 3
            return stride(from: start, to: start + hit.width * 4, by: 4).contains { src[$0] != 0 }
        }
    }

    func write(at coord: TileCoord, to tile: inout Tile) {
        let tr = TiledSurface.tileRect(coord)
        let hit = tr.intersection(rect)
        let bpp = format.bytesPerPixel
        func convert(_ dst: UnsafeMutableRawPointer) {
            for y in hit.minY..<hit.maxY {
                let si = sourceIndex(hit.x, y)
                let di = ((y - tr.y) * Tile.size + hit.x - tr.x) * bpp
                PixelConversion.fromFloat16(src + si, dst + di, format: format, count: hit.width)
            }
        }
        if hit == tr {
            let storage = TileStorage(format: format, zeroed: false)
            convert(storage.baseAddress)
            tile.replaceStorage(TileStorage.interned(storage))
        } else {
            tile.withMutableBytes(convert)
        }
    }
}

private struct TileByteEdit {
    let coord: TileCoord
    let existed: Bool
    var tile: Tile
    var changed = false

    init(coord: TileCoord, existing: Tile?, format: PixelFormat) {
        self.coord = coord
        existed = existing != nil
        tile = existing ?? Tile(format: format)
    }

    mutating func run(_ edit: (TileCoord, UnsafeMutableRawPointer) -> Bool) {
        let coord = self.coord
        changed = tile.editBytes { edit(coord, $0) }
    }
}

extension Dictionary where Key == TileCoord, Value: Sendable {
    /// Transforms each distinct storage once, across cores, so tiles that shared one still do.
    func mappingEachStorage(_ storage: (Value) -> AnyObject, _ transform: @escaping @Sendable (Value) -> Value) -> Self {
        var indices: [ObjectIdentifier: Int] = [:]
        var unique: [Value] = []
        for tile in values {
            let identity = ObjectIdentifier(storage(tile))
            if indices[identity] == nil {
                indices[identity] = unique.count
                unique.append(tile)
            }
        }
        let sources = unique
        let lanes = Swift.min(ProcessInfo.processInfo.activeProcessorCount, Swift.max(1, sources.count / 4))
        let transformed: [Value]
        if lanes == 1 {
            transformed = sources.map(transform)
        } else {
            transformed = [Value](unsafeUninitializedCapacity: sources.count) { buffer, initialized in
                nonisolated(unsafe) let output = buffer.baseAddress!
                DispatchQueue.concurrentPerform(iterations: lanes) { lane in
                    for i in stride(from: lane, to: sources.count, by: lanes) {
                        (output + i).initialize(to: transform(sources[i]))
                    }
                }
                initialized = sources.count
            }
        }
        return mapValues { transformed[indices[ObjectIdentifier(storage($0))]!] }
    }
}
