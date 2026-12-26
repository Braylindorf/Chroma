import ChromaCore
import CoreGraphics
import Darwin
import Foundation

/// An integer, orthogonal mapping of pixel boundaries. Pixel samples are addressed at their centers.
struct PixelPermutation: Sendable {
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
        func copy<Pixel: BitwiseCopyable>(_: Pixel.Type) {
            let side = Tile.size, last = side - 1
            let tx = a < 0 || c < 0 ? last : 0
            let ty = b < 0 || d < 0 ? last : 0
            let first = (c * -tx + d * -ty) * side + a * -tx + b * -ty
            Self.gather(source.assumingMemoryBound(to: Pixel.self) + first, right: c * side + a, down: d * side + b,
                        to: output.assumingMemoryBound(to: Pixel.self), stride: side, width: side, height: side)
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
            let block = 16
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
            var changed = false
            // Neighbors come from the same tile until the run crosses its edge.
            var found: (coord: TileCoord, tile: Tile?)?
            for y in rect.minY..<rect.maxY {
                for x in rect.minX..<rect.maxX {
                    let input = permutation.source(of: IntPoint(x: x, y: y))
                    let outgoing = selection.mask[x, y] == 255
                    let dest = output.advanced(by: ((y - rect.y) * Tile.size + x - rect.x) * bytesPerPixel)
                    if selection.mask[input.x, input.y] == 255 {
                        let local = input - offset
                        let sourceCoord = TileCoord(x: floorDiv(local.x, Tile.size), y: floorDiv(local.y, Tile.size))
                        if found?.coord != sourceCoord { found = (sourceCoord, tiles[sourceCoord]) }
                        if let tile = found?.tile {
                            let origin = TiledSurface.tileRect(sourceCoord).origin
                            let index = (local.y - origin.y) * Tile.size + local.x - origin.x
                            let source = tile.storage.baseAddress.advanced(by: index * bytesPerPixel)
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
                    if UnsafeRawBufferPointer(start: dest, count: bytesPerPixel).contains(where: { $0 != 0 }) {
                        memset(dest, 0, bytesPerPixel)
                        changed = true
                    }
                }
            }
            return changed
        }
        return result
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
        var result = self
        for coord in permutation.affectedTiles(tiles.keys, offset: offset, from: bounds) {
            result.edit(TiledSurface.tileRect(coord).offset(by: offset)) { point, original in
                let input = permutation.source(of: point)
                if selection.mask[input.x, input.y] == 255 { return sample(at: input) }
                return selection.mask[point.x, point.y] == 255 ? .clear : original
            }
        }
        return result
    }
}
