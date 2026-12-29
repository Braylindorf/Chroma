import ChromaCore
import Darwin
import Foundation

enum PSDPixelRows {
    /// Sample a small RGB8 pattern once for all four layer channels. Keep at most
    /// 4 MiB for the current layer and stream larger fills one plane at a time.
    static func patternRows(_ pattern: PatternFillSampler, bounds: IntRect, layout: PSDColorLayout) -> PSDChannelWriter.FillRow? {
        guard layout.mode == .rgb, layout.depth == 8, !bounds.isEmpty, bounds.size.area <= 1 << 20 else { return nil }
        let width = bounds.width, rowsPerBand = 16
        let bands = ParallelIO.collect(count: (bounds.height + rowsPerBand - 1) / rowsPerBand) { band in
            let start = band * rowsPerBand
            let rows = min(rowsPerBand, bounds.height - start)
            var data = Data(count: rows * width * 4)
            data.withUnsafeMutableBytes { bytes in
                for row in 0..<rows {
                    for x in 0..<width {
                        let point = IntPoint(x: bounds.x + x, y: bounds.y + start + row)
                        let color = RGBA(premultiplied: pattern.pixel(at: point)).simd
                        for channel in 0..<4 {
                            PSDColorLayout.store(color[channel], depth: 8, into: bytes, offset: (row * 4 + channel) * width + x)
                        }
                    }
                }
            }
            return data
        }
        return { channel, row, output in
            let start = (row % rowsPerBand * 4 + channel) * width
            bands[row / rowsPerBand].copyBytes(to: output, from: start..<(start + width))
        }
    }

    static func bounds(_ raster: RasterContent) -> IntRect? {
        if raster.surface.format == .rgba16u { return raster.planeBounds() }
        let tiles = Array(raster.surface.tiles)
        let bounds = ParallelIO.collect(count: tiles.count) { i -> IntRect? in
            let (coordinate, tile) = tiles[i]
            let rect = TiledSurface.tileRect(coordinate)
            if tile.uniformPixelBits != nil {
                if tile.format == .rgba8 { return tile.hasZeroUniformColor ? nil : rect }
                return tile.isFullyTransparent ? nil : rect
            }
            return tile.withUnsafeBytes { bytes in
                let side = Tile.size
                let alpha = bytes.baseAddress! + tile.format.bytesPerPixel * 3 / 4
                @inline(__always) func hasSample(_ x: Int, _ y: Int) -> Bool {
                    let i = y * side + x
                    switch tile.format {
                    case .rgba8: return bytes.load(fromByteOffset: i * 4, as: UInt32.self) != 0
                    case .rgba16u: return alpha.load(fromByteOffset: i * 8, as: UInt16.self) != 0
                    case .rgba16f: return alpha.load(fromByteOffset: i * 8, as: UInt16.self) & 0x7fff != 0
                    case .rgba32f: return alpha.load(fromByteOffset: i * 16, as: Float.self) != 0
                    }
                }
                if hasSample(0, 0), hasSample(side - 1, side - 1) { return rect }
                var left = side, right = -1, top = side, bottom = -1
                for y in 0..<side {
                    var x = 0
                    while x < side, !hasSample(x, y) { x += 1 }
                    if x == side { continue }
                    left = min(left, x)
                    top = min(top, y)
                    bottom = y
                    var end = side - 1
                    while end > right, !hasSample(end, y) { end -= 1 }
                    right = max(right, end)
                }
                guard right >= left, bottom >= top else { return nil }
                return IntRect(x: rect.x + left, y: rect.y + top, width: right - left + 1, height: bottom - top + 1)
            }
        }
        return bounds.compactMap { $0 }.reduce(raster.declaredExtent) { $0.union($1) }?.offset(by: raster.offset)
    }

    static func raster(_ raster: RasterContent, bounds: IntRect, row: Int, component: Int, layout: PSDColorLayout,
                       into output: UnsafeMutableRawBufferPointer) {
        let depth = layout.depth
        let side = Tile.size
        let y = bounds.y - raster.offset.y + row
        let ty = floorDiv(y, side)
        let start = bounds.x - raster.offset.x
        let end = start + bounds.width
        let dest = output.bindMemory(to: UInt8.self).baseAddress!
        var x = start
        while x < end {
            let tx = floorDiv(x, side)
            let localX = x - tx * side
            let width = min(end - x, side - localX)
            let target = dest + (x - start) * (depth / 8)
            if let tile = raster.surface.tiles[TileCoord(x: tx, y: ty)] {
                let index = (y - ty * side) * side + localX
                tile.withUnsafeBytes { bytes in
                    let source = bytes.baseAddress!
                    if tile.format == .rgba8 {
                        let input = source.assumingMemoryBound(to: UInt8.self) + index * 4 + component
                        if depth == 8 {
                            for i in 0..<width { target[i] = input[i * 4] }
                        } else {
                            for i in 0..<width {
                                let sample = input[i * 4]
                                target[i * 2] = sample
                                target[i * 2 + 1] = sample
                            }
                        }
                    } else if tile.format == .rgba16u {
                        let words = source.assumingMemoryBound(to: UInt16.self) + index * 4 + component
                        for i in 0..<width {
                            let word = words[i * 4]
                            target[2 * i] = UInt8(word >> 8)
                            target[2 * i + 1] = UInt8(truncatingIfNeeded: word)
                        }
                    } else if tile.format == .rgba32f {
                        let input = source.assumingMemoryBound(to: SIMD4<Float>.self) + index
                        layout.row(width: width, component: component, matte: false, opaque: false,
                                   into: UnsafeMutableRawBufferPointer(start: target, count: width * 4)) { input[$0] }
                    } else {
                        let input = source.assumingMemoryBound(to: Float16.self) + index * 4
                        halfRow(input, width: width, component: component, depth: depth, matte: false,
                                opaque: false, into: target)
                    }
                }
            } else {
                memset(target, 0, width * (depth / 8))
            }
            x += width
        }
    }

    static func halfRow(_ input: UnsafePointer<Float16>, width: Int, component: Int, depth: Int,
                        matte: Bool, opaque: Bool, into output: UnsafeMutablePointer<UInt8>) {
        let wide = depth == 16
        let limit: Float = wide ? 65535 : 255
        for i in 0..<width {
            let base = i * 4
            let color = Float(input[base + component])
            let alpha = opaque ? 1 : RasterIO.unit(Float(input[base + 3]))
            let sample: Float
            if component == 3 { sample = alpha }
            else if opaque { sample = color }
            else if matte { sample = color + 1 - alpha }
            else { sample = alpha > 0 ? color / alpha : 0 }
            let quantized = UInt16((RasterIO.unit(sample) * limit).rounded())
            if wide {
                output[2 * i] = UInt8(quantized >> 8)
                output[2 * i + 1] = UInt8(truncatingIfNeeded: quantized)
            } else {
                output[i] = UInt8(truncatingIfNeeded: quantized)
            }
        }
    }
}
