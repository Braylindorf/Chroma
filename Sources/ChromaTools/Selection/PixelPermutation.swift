import ChromaCore
import CoreGraphics
import Darwin
import Foundation

/// An integer, orthogonal mapping of pixel boundaries. Pixel samples are addressed at their centers.
struct PixelPermutation: Sendable {
    /// The side of the blocks a quarter turn goes in.
    static let block = 16
    let mapping: ImageMapping
    private let a: Int
    private let b: Int
    private let c: Int
    private let d: Int
    private let x: Int
    private let y: Int

    init?(_ mapping: ImageMapping) {
        guard mapping.isPixelPermutation, let affine = mapping.affine,
              abs(affine.tx) < 1e12, abs(affine.ty) < 1e12 else { return nil }
        a = Int(affine.a.rounded())
        b = Int(affine.b.rounded())
        c = Int(affine.c.rounded())
        d = Int(affine.d.rounded())
        let tx = affine.tx.rounded(), ty = affine.ty.rounded()
        x = Int(tx) - (a < 0 || c < 0 ? 1 : 0)
        y = Int(ty) - (b < 0 || d < 0 ? 1 : 0)
        // Solving a quad can introduce roundoff even for exact turns. Use the same integral
        // transform for editable geometry as for the native pixel coordinates.
        self.mapping = ImageMapping(CGAffineTransform(a: Double(a), b: Double(b), c: Double(c), d: Double(d), tx: tx, ty: ty))
    }

    func source(of point: IntPoint) -> IntPoint {
        let dx = point.x - x, dy = point.y - y
        return IntPoint(x: a * dx + b * dy, y: c * dx + d * dy)
    }

    func tile(_ coord: TileCoord) -> TileCoord {
        TileCoord(x: a * coord.x + c * coord.y, y: b * coord.x + d * coord.y)
    }

    func tileOrigin(at offset: IntPoint) -> IntPoint? {
        mapping.bounds(of: TiledSurface.tileRect(TileCoord(x: 0, y: 0)).offset(by: offset))?.origin
    }

    /// Copies an interleaved tile or one of a native ink tile's planes without decoding any samples.
    func copyPlane(_ source: UnsafeRawPointer, to output: UnsafeMutableRawPointer, bytesPerPixel: Int) {
        let side = Tile.size, last = side - 1
        let tx = a < 0 || c < 0 ? last : 0
        let ty = b < 0 || d < 0 ? last : 0
        copyBlock(source, first: (c * -tx + d * -ty) * side + a * -tx + b * -ty, to: output, stride: side, width: side, height: side,
                  bytesPerPixel: bytesPerPixel)
    }

    /// Fills `output` row by row from pixels that lie `right` and `down` apart in the input: 1 along a row, −1 along
    /// a mirrored one, and whole rows apart for a quarter turn, which goes in blocks that stay in the cache.
    @inline(__always)
    private static func gather<Pixel>(_ input: UnsafePointer<Pixel>, right: Int, down: Int,
                                      to output: UnsafeMutablePointer<Pixel>, stride rowLength: Int, width: Int, height: Int) {
        if right == 1 {
            for y in 0..<height { (output + y * rowLength).update(from: input + y * down, count: width) }
        } else if right == -1 {
            for y in 0..<height {
                let from = input + y * down - (width - 1), to = output + y * rowLength
                for x in 0..<width { to[x] = from[width - 1 - x] }
            }
        } else {
            for top in stride(from: 0, to: height, by: block) {
                for left in stride(from: 0, to: width, by: block) {
                    for y in top..<min(top + block, height) {
                        let from = input + y * down, to = output + y * rowLength
                        for x in left..<min(left + block, width) { to[x] = from[x * right] }
                    }
                }
            }
        }
    }

    func mask(_ mask: LayerMask) -> LayerMask? {
        let source = mask.bounds.offset(by: mask.origin)
        guard let output = mapping.bounds(of: source),
              Double(output.width) * Double(output.height) <= 67_108_864 else { return nil }
        var result = mask
        if let delta = mapping.integerTranslation {
            result.origin = result.origin + delta
        } else {
            if let words = mask.wordBuffer {
                let data = copyCoverage(words.data, from: source, into: output, limitedTo: output,
                                        outside: UInt16(mask.defaultValue) * 257)
                result.setWordBuffer(GrayMask16(size: output.size, data: data))
            } else {
                let data = copyCoverage(mask.buffer.data, from: source, into: output, limitedTo: output,
                                        outside: mask.defaultValue)
                result.buffer = GrayBuffer(width: output.width, height: output.height, data: data)
            }
            result.origin = output.origin
        }
        result.touch()
        return result
    }

    func selection(_ selection: Selection, in canvas: IntRect) -> Selection? {
        guard let bounds = selection.bounds, let moved = mapping.bounds(of: bounds) else { return nil }
        let region = moved.intersection(canvas)
        guard !region.isEmpty else { return nil }
        let data = copyCoverage(selection.mask.data, from: canvas, into: canvas, limitedTo: region, outside: 0)
        let result = Selection(mask: GrayBuffer(width: canvas.width, height: canvas.height, data: data), nonZeroWithin: region)
        return result.isEmpty ? nil : result
    }

    private func copyCoverage<Sample: BitwiseCopyable & Sendable>(_ input: [Sample], from source: IntRect, into output: IntRect,
                                                                  limitedTo region: IntRect, outside: Sample) -> [Sample] {
        [Sample](unsafeUninitializedCapacity: output.area) { result, count in
            count = output.area
            if region != output { result.initialize(repeating: outside) }
            guard !region.isEmpty else { return }
            input.withUnsafeBufferPointer { input in
                nonisolated(unsafe) let from = input.baseAddress!
                nonisolated(unsafe) let to = result.baseAddress!
                let start = self.source(of: region.origin)
                let first = (start.y - source.y) * source.width + start.x - source.x
                let right = c * source.width + a, down = d * source.width + b
                let target = (region.y - output.y) * output.width + region.x - output.x
                // Bands of whole blocks, each written by one worker.
                let rows = Tile.size
                let copy: @Sendable (Int) -> Void = { band in
                    let y = band * rows
                    Self.gather(from + (first + y * down), right: right, down: down, to: to + (target + y * output.width),
                                stride: output.width, width: region.width, height: min(rows, region.height - y))
                }
                let bands = (region.height + rows - 1) / rows
                if bands > 1 { DispatchQueue.concurrentPerform(iterations: bands, execute: copy) } else { copy(0) }
            }
        }
    }

    /// How far apart the pixels of a source tile lie for one step right and one step down in the output.
    var step: (right: Int, down: Int) { (c * Tile.size + a, d * Tile.size + b) }

    /// Covers `rect`, a tile at `offset`, with blocks small enough to stay in the cache while a quarter turn walks down
    /// their columns. Every block comes from one tile: `source` says which, and `first` is the index in it of the pixel
    /// that lands in the block's top left corner.
    func forEachBlock(in rect: IntRect, offset: IntPoint, _ body: (_ block: IntRect, _ source: TileCoord, _ first: Int) -> Void) {
        let side = Tile.size
        func position(_ value: Int) -> Int { value - floorDiv(value, side) * side }
        /// Pixels up to the source tile's edge, going up or down one coordinate.
        func run(_ value: Int, up: Bool) -> Int { up ? side - position(value) : position(value) + 1 }
        var y = rect.minY
        while y < rect.maxY {
            let row = source(of: IntPoint(x: rect.minX, y: y)) - offset
            let height = min(Self.block, rect.maxY - y, d != 0 ? run(row.y, up: d > 0) : run(row.x, up: b > 0))
            var x = rect.minX
            while x < rect.maxX {
                let from = source(of: IntPoint(x: x, y: y)) - offset
                let width = min(Self.block, rect.maxX - x, a != 0 ? run(from.x, up: a > 0) : run(from.y, up: c > 0))
                body(IntRect(x: x, y: y, width: width, height: height),
                     TileCoord(x: floorDiv(from.x, side), y: floorDiv(from.y, side)), position(from.y) * side + position(from.x))
                x += width
            }
            y += height
        }
    }

    /// Copies a block found by `forEachBlock` from its tile to `output`, whose rows are `stride` pixels long.
    func copyBlock(_ source: UnsafeRawPointer, first: Int, to output: UnsafeMutableRawPointer, stride: Int,
                   width: Int, height: Int, bytesPerPixel: Int) {
        func copy<Pixel: BitwiseCopyable>(_: Pixel.Type) {
            Self.gather(source.assumingMemoryBound(to: Pixel.self) + first, right: step.right, down: step.down,
                        to: output.assumingMemoryBound(to: Pixel.self), stride: stride, width: width, height: height)
        }
        switch bytesPerPixel {
        case 1: copy(UInt8.self)
        case 2: copy(UInt16.self)
        case 4: copy(UInt32.self)
        case 8: copy(UInt64.self)
        default:
            precondition(bytesPerPixel == 16)
            copy(SIMD2<UInt64>.self)
        }
    }

    /// The part of the document that lands on `block`.
    func source(of block: IntRect) -> IntRect {
        let p = source(of: block.origin), q = source(of: IntPoint(x: block.maxX - 1, y: block.maxY - 1))
        return IntRect(x: min(p.x, q.x), y: min(p.y, q.y), width: abs(p.x - q.x) + 1, height: abs(p.y - q.y) + 1)
    }

    /// Visits allocated tiles intersecting the selection or its destination, including new destination tiles.
    func affectedTiles(_ tiles: some Sequence<TileCoord>, offset: IntPoint, from source: IntRect) -> Set<TileCoord> {
        guard let destination = mapping.bounds(of: source) else { return [] }
        var result: Set<TileCoord> = []
        for coord in tiles {
            let rect = TiledSurface.tileRect(coord).offset(by: offset)
            let outgoing = rect.intersection(source)
            if !outgoing.isEmpty, let moved = mapping.bounds(of: outgoing) {
                result.insert(coord)
                result.formUnion(TiledSurface.tileCoords(covering: moved.offset(by: .zero - offset)))
            }
            if rect.intersects(destination) { result.insert(coord) }
        }
        return result
    }
}

extension RasterContent {
    /// Moves the entire tile grid so each destination tile is backed by one original native tile.
    func permuting(_ mapping: ImageMapping) -> RasterContent? {
        guard let permutation = PixelPermutation(mapping) else { return nil }
        if let delta = mapping.integerTranslation {
            var result = self
            result.offset = offset + delta
            return result
        }
        guard let origin = permutation.tileOrigin(at: offset) else { return nil }
        var result = RasterContent(format: surface.format, at: origin)
        result.declaredExtent = declaredExtent.flatMap {
            mapping.bounds(of: $0.offset(by: offset))?.offset(by: .zero - origin)
        }
        let bytesPerPixel = surface.format.bytesPerPixel
        result.surface = surface.rearrangingTiles(to: permutation.tile) { source, output in
            permutation.copyPlane(source, to: output, bytesPerPixel: bytesPerPixel)
        }
        return result
    }

    func permuting(_ selection: Selection, with permutation: PixelPermutation) -> RasterContent {
        guard let bounds = selection.bounds else { return self }
        let format = surface.format
        let bytesPerPixel = format.bytesPerPixel
        // Exact 16-bit hard selections replace samples, including hidden color. Other formats
        // composite lifted content when it lands on a pixel outside the selection.
        let replaces = format == .rgba16u
        let tiles = surface.tiles
        var result = self
        let affected = Array(permutation.affectedTiles(tiles.keys, offset: offset, from: bounds))
        _ = result.surface.editIndependentTiles(at: affected, lanes: ProcessInfo.processInfo.activeProcessorCount) { coord, output in
            let rect = TiledSurface.tileRect(coord).offset(by: offset)
            let rowBytes = Tile.size * bytesPerPixel, block = PixelPermutation.block, step = permutation.step
            var changed = false
            // Neighbors come from the same tile until the run crosses its edge.
            var found: (coord: TileCoord, tile: Tile?)?
            withUnsafeTemporaryAllocation(byteCount: block * block * bytesPerPixel, alignment: 16) { memory in
                let landing = memory.baseAddress!
                permutation.forEachBlock(in: rect, offset: offset) { area, sourceCoord, first in
                    let incoming = selection.coverage(of: permutation.source(of: area)), outgoing = selection.coverage(of: area)
                    if incoming == .none, outgoing == .none { return }
                    let dest = output + (area.y - rect.y) * rowBytes + (area.x - rect.x) * bytesPerPixel
                    let width = area.width * bytesPerPixel
                    func rows(_ test: (UnsafeMutableRawPointer, UnsafeMutableRawPointer) -> Bool) -> Bool {
                        (0..<area.height).allSatisfy { test(dest + $0 * rowBytes, landing + $0 * width) }
                    }
                    if found?.coord != sourceCoord { found = (sourceCoord, tiles[sourceCoord]) }
                    let source = (found?.tile).map { UnsafeRawPointer($0.storage.baseAddress) }
                    if incoming == .all, let source {
                        permutation.copyBlock(source, first: first, to: landing, stride: area.width, width: area.width,
                                              height: area.height, bytesPerPixel: bytesPerPixel)
                        if replaces || outgoing == .all || rows({ dest, _ in Self.isZero(dest, width) })
                            || Self.isOpaque(landing, pixels: area.area, format: format) {
                            if rows({ memcmp($0, $1, width) == 0 }) { return }
                            for y in 0..<area.height { (dest + y * rowBytes).copyMemory(from: landing + y * width, byteCount: width) }
                            changed = true
                            return
                        }
                    } else if incoming == .none || source == nil, outgoing == .all {
                        if rows({ dest, _ in Self.isZero(dest, width) }) { return }
                        for y in 0..<area.height { memset(dest + y * rowBytes, 0, width) }
                        changed = true
                        return
                    }
                    for y in 0..<area.height {
                        for x in 0..<area.width {
                            let point = IntPoint(x: area.x + x, y: area.y + y), input = permutation.source(of: point)
                            let outgoing = selection.mask[point.x, point.y] == 255
                            let dest = dest + y * rowBytes + x * bytesPerPixel
                            if selection.mask[input.x, input.y] == 255 {
                                if let source {
                                    let source = source + (first + x * step.right + y * step.down) * bytesPerPixel
                                    if !replaces, !outgoing {
                                        let below = PixelConversion.read(dest, at: 0, format: format)
                                        if below.w > 0 {
                                            let above = PixelConversion.read(source, at: 0, format: format)
                                            if above.w <= 0 { continue }
                                            if above.w < 1 {
                                                PixelConversion.write(above + below * (1 - above.w), to: dest, at: 0, format: format)
                                                changed = true
                                                continue
                                            }
                                        }
                                    }
                                    if memcmp(dest, source, bytesPerPixel) != 0 {
                                        dest.copyMemory(from: source, byteCount: bytesPerPixel)
                                        changed = true
                                    }
                                    continue
                                }
                                if !replaces, !outgoing { continue }
                            } else if !outgoing {
                                continue
                            }
                            if !Self.isZero(dest, bytesPerPixel) {
                                memset(dest, 0, bytesPerPixel)
                                changed = true
                            }
                        }
                    }
                }
            }
            return changed
        }
        return result
    }

    private static func isZero(_ bytes: UnsafeRawPointer, _ count: Int) -> Bool {
        var bits: UInt32 = 0
        for i in stride(from: 0, to: count, by: 4) { bits |= bytes.load(fromByteOffset: i, as: UInt32.self) }
        return bits == 0
    }

    private static func isOpaque(_ pixels: UnsafeRawPointer, pixels count: Int, format: PixelFormat) -> Bool {
        func all<Sample: FixedWidthInteger>(_ opaque: Sample) -> Bool {
            let samples = pixels.assumingMemoryBound(to: Sample.self)
            var difference: Sample = 0
            for i in 0..<count { difference |= samples[i * 4 + 3] ^ opaque }
            return difference == 0
        }
        return switch format {
        case .rgba8: all(UInt8.max)
        case .rgba16u: all(UInt16.max)
        case .rgba16f: all(Float16(1).bitPattern)
        case .rgba32f: all(Float(1).bitPattern)
        }
    }
}

private extension Selection {
    enum BlockCoverage { case none, some, all }

    /// Whether all, some or none of a block's pixels are fully selected. Softer ones count as not selected.
    func coverage(of block: IntRect) -> BlockCoverage {
        let part = block.intersection(IntRect(size: mask.size))
        guard !part.isEmpty else { return .none }
        return mask.data.withUnsafeBufferPointer { samples in
            var least = UInt8.max, most = UInt8.min
            for y in part.minY..<part.maxY {
                let row = samples.baseAddress! + y * mask.width + part.x
                for x in 0..<part.width {
                    least = min(least, row[x])
                    most = max(most, row[x])
                }
            }
            return most < 255 ? .none : least == 255 && part == block ? .all : .some
        }
    }
}

extension CMYKRaster {
    func permuting(_ permutation: PixelPermutation) -> CMYKRaster? {
        if let delta = permutation.mapping.integerTranslation {
            var result = self
            result.offset = offset + delta
            return result
        }
        guard let origin = permutation.tileOrigin(at: offset) else { return nil }
        var result = rearrangingTiles(to: permutation.tile) { permutation.copyPlane($0, to: $1, bytesPerPixel: $2) }
        result.offset = origin
        return result
    }

    func permuting(_ selection: Selection, with permutation: PixelPermutation) -> CMYKRaster {
        guard let bounds = selection.bounds else { return self }
        let format = format, offset = offset, tiles = tiles, bytes = format.sampleBytes, step = permutation.step
        var result = self
        result.editIndependentTiles(at: Array(permutation.affectedTiles(tiles.keys, offset: offset, from: bounds))) { _, rect, tile in
            var edited = tile ?? CMYKTile(format: format)
            tile = nil
            edited.editPlanes { inks, alphas in
                let planes = [(output: inks.baseAddress!, start: 0, size: 4 * bytes),
                              (output: alphas.baseAddress!, start: format.alphaOffset, size: bytes)]
                permutation.forEachBlock(in: rect, offset: offset) { area, sourceCoord, first in
                    let incoming = selection.coverage(of: permutation.source(of: area)), outgoing = selection.coverage(of: area)
                    if incoming == .none, outgoing == .none { return }
                    let source = tiles[sourceCoord].map { UnsafeRawPointer($0.storage.address) }
                    let index = (area.y - rect.y) * Tile.size + area.x - rect.x
                    for (output, start, size) in planes {
                        if incoming == .all, let source {
                            permutation.copyBlock(source + start, first: first, to: output + index * size, stride: Tile.size,
                                                  width: area.width, height: area.height, bytesPerPixel: size)
                            continue
                        }
                        for y in 0..<area.height {
                            let row = output + (index + y * Tile.size) * size
                            if incoming == .all || incoming == .none && outgoing == .all { memset(row, 0, area.width * size); continue }
                            for x in 0..<area.width {
                                let point = IntPoint(x: area.x + x, y: area.y + y), input = permutation.source(of: point)
                                if selection.mask[input.x, input.y] == 255, let source {
                                    let from = first + x * step.right + y * step.down
                                    (row + x * size).copyMemory(from: source + start + from * size, byteCount: size)
                                } else if selection.mask[input.x, input.y] == 255 || selection.mask[point.x, point.y] == 255 {
                                    memset(row + x * size, 0, size)
                                }
                            }
                        }
                    }
                }
            }
            tile = edited
            return true
        }
        return result
    }
}
