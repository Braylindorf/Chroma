import ChromaCore
import CoreGraphics
import Darwin

/// An integer, orthogonal mapping of pixel boundaries. Pixel samples are addressed at their centers.
struct PixelPermutation {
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
        let side = Tile.size
        let tx = a < 0 || c < 0 ? side - 1 : 0
        let ty = b < 0 || d < 0 ? side - 1 : 0
        for y in 0..<side {
            for x in 0..<side {
                let index = (b * x + d * y + ty) * side + a * x + c * y + tx
                output.advanced(by: index * bytesPerPixel)
                    .copyMemory(from: source.advanced(by: (y * side + x) * bytesPerPixel), byteCount: bytesPerPixel)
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

    private func copyCoverage<Sample>(_ input: [Sample], from source: IntRect, into output: IntRect,
                                      limitedTo region: IntRect, outside: Sample) -> [Sample] {
        var result = [Sample](repeating: outside, count: output.area)
        guard !region.isEmpty else { return result }
        for y in region.minY..<region.maxY {
            for x in region.minX..<region.maxX {
                let p = self.source(of: IntPoint(x: x, y: y))
                let from = (p.y - source.y) * source.width + p.x - source.x
                let to = (y - output.y) * output.width + x - output.x
                result[to] = input[from]
            }
        }
        return result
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
        if surface.format == .rgba16u { return permutingExact16(mapping) }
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
        for (coord, tile) in surface.tiles {
            let target = permutation.tile(coord)
            if tile.uniformPixelBits != nil {
                result.surface.setTile(tile, at: target)
                continue
            }
            tile.withUnsafeBytes { bytes in
                guard let source = bytes.baseAddress else { return }
                _ = result.surface.editTileBytes(at: target) { output in
                    permutation.copyPlane(source, to: output, bytesPerPixel: bytesPerPixel)
                    return true
                }
            }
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
        for coord in permutation.affectedTiles(tiles.keys, offset: offset, from: bounds) {
            let rect = TiledSurface.tileRect(coord).offset(by: offset)
            _ = result.surface.editTileBytes(at: coord) { output in
                var changed = false
                for y in rect.minY..<rect.maxY {
                    for x in rect.minX..<rect.maxX {
                        let input = permutation.source(of: IntPoint(x: x, y: y))
                        let outgoing = selection.mask[x, y] == 255
                        let dest = output.advanced(by: ((y - rect.y) * Tile.size + x - rect.x) * bytesPerPixel)
                        if selection.mask[input.x, input.y] == 255 {
                            let local = input - offset
                            let sourceCoord = TileCoord(x: floorDiv(local.x, Tile.size), y: floorDiv(local.y, Tile.size))
                            if let tile = tiles[sourceCoord] {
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
        var result = CMYKRaster(format: format, at: origin)
        for (coord, tile) in tiles {
            var moved = CMYKTile(format: format)
            tile.storage.withBytes { source in
                moved.editPlanes { inks, alpha in
                    guard let source = source.baseAddress, let inkOutput = inks.baseAddress,
                          let alphaOutput = alpha.baseAddress else { return }
                    permutation.copyPlane(source, to: inkOutput, bytesPerPixel: 4 * format.sampleBytes)
                    permutation.copyPlane(source + format.alphaOffset, to: alphaOutput, bytesPerPixel: format.sampleBytes)
                }
            }
            result.setTile(moved, at: permutation.tile(coord))
        }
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
