import Darwin
import simd

extension RasterContent {
    /// Reads the straight device codes, including color below zero coverage.
    public func exact16Pixel(at point: IntPoint) -> SIMD4<UInt16>? {
        guard surface.format == .rgba16u else { return nil }
        let local = point - offset
        let coord = TileCoord(x: floorDiv(local.x, Tile.size), y: floorDiv(local.y, Tile.size))
        guard let tile = surface.tiles[coord] else { return .zero }
        let origin = TiledSurface.tileRect(coord).origin
        let index = (local.y - origin.y) * Tile.size + local.x - origin.x
        return tile.withUnsafeBytes { $0.load(fromByteOffset: index * 8, as: SIMD4<UInt16>.self) }
    }

    /// Averages straight device codes in a rectangle, giving hidden color the same weight as visible color.
    package func meanExact16Pixel(in area: IntRect) -> SIMD4<Double>? {
        guard surface.format == .rgba16u, !area.isEmpty else { return nil }
        let local = area.offset(by: .zero - offset)
        var sum = SIMD4<UInt64>.zero
        for coord in TiledSurface.tileCoords(covering: local) {
            guard let tile = surface.tiles[coord] else { continue }
            let tileRect = TiledSurface.tileRect(coord)
            let overlap = tileRect.intersection(local)
            tile.withUnsafeBytes { bytes in
                let codes = bytes.bindMemory(to: SIMD4<UInt16>.self)
                for y in overlap.minY..<overlap.maxY {
                    var index = (y - tileRect.y) * Tile.size + overlap.x - tileRect.x
                    for _ in overlap.minX..<overlap.maxX {
                        sum &+= SIMD4<UInt64>(clamping: codes[index])
                        index += 1
                    }
                }
            }
        }
        return SIMD4<Double>(sum) / Double(area.area)
    }

    /// Edits the covered native words in a rectangle, comparing before touching tile ownership or version.
    package mutating func editExact16(in area: IntRect, allocatedOnly: Bool = false,
                                      _ edit: (IntPoint, SIMD4<UInt16>) -> SIMD4<UInt16>) {
        guard surface.format == .rgba16u, !area.isEmpty else { return }
        let local = area.offset(by: .zero - offset)
        let coordinates = allocatedOnly ? Array(surface.tiles.keys) : TiledSurface.tileCoords(covering: local)
        for coord in coordinates {
            let tile = TiledSurface.tileRect(coord)
            let overlap = local.intersection(tile)
            guard !overlap.isEmpty else { continue }
            let offset = self.offset
            _ = surface.editTileBytes(at: coord) { bytes in
                let codes = bytes.assumingMemoryBound(to: SIMD4<UInt16>.self)
                var changed = false
                for y in overlap.minY..<overlap.maxY {
                    var index = (y - tile.y) * Tile.size + overlap.x - tile.x
                    for x in overlap.minX..<overlap.maxX {
                        defer { index += 1 }
                        let previous = codes[index]
                        let result = edit(IntPoint(x: x + offset.x, y: y + offset.y), previous)
                        if result != previous {
                            codes[index] = result
                            changed = true
                        }
                    }
                }
                return changed
            }
        }
    }

    /// Copies native words to a document-space region, optionally checking for visible samples.
    package func copyExact16Words(in area: IntRect, to destination: UnsafeMutableRawPointer,
                                  pixelsPerRow: Int? = nil, detectVisibility: Bool = true) -> Bool {
        precondition(surface.format == .rgba16u)
        let local = area.offset(by: .zero - offset)
        let bytesPerPixel = MemoryLayout<SIMD4<UInt16>>.stride
        let stride = (pixelsPerRow ?? local.width) * bytesPerPixel
        var visible = false
        for coord in TiledSurface.tileCoords(covering: local) {
            let tileRect = TiledSurface.tileRect(coord)
            let hit = tileRect.intersection(local)
            let count = hit.width * bytesPerPixel
            let target = destination + (hit.y - local.y) * stride + (hit.x - local.x) * bytesPerPixel
            guard let tile = surface.tiles[coord] else {
                for row in 0..<hit.height { memset(target + row * stride, 0, count) }
                continue
            }
            tile.withUnsafeBytes { bytes in
                let start = (hit.y - tileRect.y) * Tile.size + hit.x - tileRect.x
                let source = bytes.bindMemory(to: SIMD4<UInt16>.self)
                for row in 0..<hit.height {
                    let index = start + row * Tile.size
                    (target + row * stride).copyMemory(from: source.baseAddress! + index, byteCount: count)
                    if detectVisibility && !visible {
                        visible = source[index..<(index + hit.width)].contains { $0.w != 0 }
                    }
                }
            }
        }
        return visible
    }

    /// Applies already encoded candidates from a tightly packed region. Equal rows leave tile storage and version intact.
    package mutating func writeExact16Words(in area: IntRect, from source: UnsafeRawPointer, preservingHiddenColor: Bool = false) {
        precondition(surface.format == .rgba16u)
        let local = area.offset(by: .zero - offset)
        let coordinates = TiledSurface.tileCoords(covering: local)
        let lanes = min(8, max(1, coordinates.count / 4))
        let bytesPerPixel = MemoryLayout<SIMD4<UInt16>>.stride
        // The producer is complete and each tile worker reads the buffer only until this call returns.
        nonisolated(unsafe) let packed = source
        _ = surface.editIndependentTiles(at: coordinates, lanes: lanes) { coord, destination in
            let tile = TiledSurface.tileRect(coord)
            let hit = tile.intersection(local)
            let count = hit.width * bytesPerPixel
            var changed = false
            for y in hit.minY..<hit.maxY {
                let from = packed + ((y - local.y) * local.width + hit.x - local.x) * bytesPerPixel
                let to = destination + ((y - tile.y) * Tile.size + hit.x - tile.x) * bytesPerPixel
                guard memcmp(from, to, count) != 0 else { continue }
                if preservingHiddenColor {
                    let words = from.assumingMemoryBound(to: SIMD4<UInt16>.self)
                    let original = to.assumingMemoryBound(to: SIMD4<UInt16>.self)
                    for x in 0..<hit.width {
                        var candidate = words[x]
                        let before = original[x]
                        if candidate.w == 0 { candidate = SIMD4(before.x, before.y, before.z, 0) }
                        if candidate != before { original[x] = candidate; changed = true }
                    }
                } else {
                    to.copyMemory(from: from, byteCount: count)
                    changed = true
                }
            }
            return changed
        }
    }
}

package enum Exact16 {
    /// Encodes a computed associated pixel against its raw baseline. A visually clear
    /// final sample retains the baseline's unassociated color words.
    @inline(__always)
    package static func encodeEdit(_ pixel: SIMD4<Float>, over original: SIMD4<UInt16>,
                                   gray: GrayWorkingSpace? = nil) -> SIMD4<UInt16> {
        guard pixel != PixelConversion.unpackRGBA16(original) else { return original }
        let alpha = quantize(pixel.w)
        guard alpha != 0 else { return SIMD4(original.x, original.y, original.z, 0) }
        let straight = pixel / pixel.w
        let color = RGBA(r: straight.x, g: straight.y, b: straight.z)
        let result = gray?.constrain(color) ?? color
        return SIMD4(quantize(result.r), quantize(result.g), quantize(result.b), alpha)
    }

    /// Normalized values clamp to the device range, with ties rounding up.
    @inline(__always)
    package static func quantize(_ value: Float) -> UInt16 {
        guard !value.isNaN else { return 0 }
        return UInt16((clamp(value, 0, 1) * 65535).rounded())
    }

    @inlinable @inline(__always)
    package static func quantize(_ value: SIMD4<Float>) -> SIMD4<UInt16> {
        let clamped = simd_clamp(value, .zero, SIMD4(repeating: 1))
        return simd_ushort_sat((clamped * 65535).rounded(.toNearestOrAwayFromZero))
    }

    /// Encodes associated color with canonical clear samples for a new raster.
    @inlinable @inline(__always)
    package static func encodeAssociated(_ pixel: SIMD4<Float>) -> SIMD4<UInt16> {
        guard pixel.w > 0 else { return .zero }
        var straight = pixel / pixel.w
        straight.w = pixel.w
        let words = quantize(straight)
        return words.w == 0 ? .zero : words
    }

    @inline(__always)
    package static func reducingAlpha(_ pixel: SIMD4<UInt16>, by coverage: Float) -> SIMD4<UInt16> {
        var result = pixel
        result.w = UInt16((Float(pixel.w) * (1 - clamp(coverage, 0, 1))).rounded())
        return result
    }
}
