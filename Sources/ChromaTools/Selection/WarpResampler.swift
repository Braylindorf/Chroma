import ChromaCore
import CoreGraphics
import Foundation
import simd

/// Resamples native pixels and masks through a bent surface, a tile at a time. Positions are worked out in Double and colors
/// blended as premultiplied Float32. A pixel inside takes one sample, as it does in the other transforms, and one on the
/// surface's outline or a fold takes sixteen, except with Nearest Neighbor.
struct WarpResampler: Sendable {
    /// What lies under the surface where it covers itself.
    enum Covering { case alpha, mask }

    let source: IntRect
    let interpolation: Interpolation
    let output: IntRect
    private let mesh: WarpMesh
    private let boxes: [Box]
    private let rows: [(low: Double, high: Double)]

    private struct Box {
        let low, high: SIMD2<Double>
    }

    /// Source pixels one block may read at a time. A block that needs more is split.
    private static let windowLimit = 524_288

    /// Nil when `rect` has nothing on the surface.
    init?(_ surface: WarpSurface, of rect: IntRect, interpolation: Interpolation) {
        source = surface.part(of: rect)
        guard !source.isEmpty else { return nil }
        self.interpolation = interpolation
        let part = surface.restricted(to: source.cgRect)
        let mesh = WarpMesh(part)
        self.mesh = mesh
        output = part.bounds
        let stride = mesh.columns + 1
        boxes = (0..<(mesh.columns * mesh.rows)).map { index in
            let i = index / mesh.columns * stride + index % mesh.columns
            let p = (mesh.points[i], mesh.points[i + 1], mesh.points[i + stride], mesh.points[i + stride + 1])
            return Box(low: simd_min(simd_min(p.0, p.1), simd_min(p.2, p.3)), high: simd_max(simd_max(p.0, p.1), simd_max(p.2, p.3)))
        }
        let boxes = boxes
        rows = (0..<mesh.rows).map { row in
            boxes[(row * mesh.columns)..<((row + 1) * mesh.columns)].reduce((Double.infinity, -Double.infinity)) {
                (min($0.0, $1.low.y), max($0.1, $1.high.y))
            }
        }
    }

    // MARK: Whole rasters

    static func raster(_ raster: RasterContent, source: IntRect, surface: WarpSurface, interpolation: Interpolation,
                       format: PixelFormat, shouldContinue: () -> Bool = { true }) -> RasterContent? {
        guard (raster.surface.format == .rgba16u) == (format == .rgba16u) else { return nil }
        if raster.surface.format == .rgba32f, format != .rgba32f {
            return Self.raster(raster, source: source, surface: surface, interpolation: interpolation, format: .rgba32f,
                               shouldContinue: shouldContinue).map {
                RasterContent(surface: $0.surface.converted(to: format), offset: $0.offset)
            }
        }
        // 16-bit layers stay on their tiles and keep what they declare to hold.
        let origin = format == .rgba16u ? raster.offset : nil
        guard let content = format == .rgba16u ? raster.planeBounds() : raster.contentBounds(),
              let resampler = WarpResampler(surface, of: source, interpolation: interpolation), !content.intersection(source).isEmpty
        else {
            var empty = RasterContent(format: format)
            if let origin { empty.offset = origin }
            return empty
        }
        var result = RasterContent(format: format, at: origin ?? resampler.output.origin)
        if format == .rgba16u, let extent = raster.declaredExtent?.offset(by: raster.offset).intersection(source), !extent.isEmpty,
           let moved = WarpResampler(surface, of: extent, interpolation: interpolation)?.output {
            result.declaredExtent = moved.offset(by: .zero - result.offset)
        }
        let tiles = TiledSurface.tileCoords(covering: resampler.output.offset(by: .zero - result.offset))
        let reader = NativeReader(raster)
        let offset = result.offset
        // Sixteen tiles of Float32 pixels are 16 MiB.
        for first in stride(from: 0, to: tiles.count, by: 16) {
            guard shouldContinue() else { return nil }
            let batch = Array(tiles[first..<min(first + 16, tiles.count)])
            let blocks = batch.map { TiledSurface.tileRect($0).offset(by: offset).intersection(resampler.output) }
            let done = resampler.samples(in: blocks, read: reader.pixels)
            for (block, pixels) in zip(blocks, done) {
                guard let pixels else { continue }
                switch format {
                case .rgba32f: result.writeFloatPixels(pixels, in: block, selection: nil)
                case .rgba16u:
                    let words = pixels.map(Exact16.encodeAssociated)
                    words.withUnsafeBytes { bytes in
                        if let base = bytes.baseAddress { result.writeExact16Words(in: block, from: base) }
                    }
                case .rgba8, .rgba16f:
                    var buffer = PixelBuffer(size: block.size)
                    buffer.data.withUnsafeMutableBytes { bytes in
                        let out = bytes.bindMemory(to: SIMD4<Float16>.self)
                        for index in out.indices { out[index] = SIMD4<Float16>(pixels[index]) }
                    }
                    result.write(buffer, atDocument: block.origin)
                }
            }
        }
        return result
    }

    /// A mask bent into its own new bounds. Outside them it has its default value.
    static func mask(_ mask: LayerMask, surface: WarpSurface, interpolation: Interpolation) -> LayerMask {
        var result = mask
        let rect = mask.bounds.offset(by: mask.origin)
        let resampler = WarpResampler(surface, of: rect, interpolation: interpolation)
        let output = resampler?.output ?? IntRect(origin: mask.origin, size: IntSize(width: 1, height: 1))
        let outside = Float(mask.defaultValue) / 255
        if let words = mask.wordBuffer {
            let bent = resampler?.values(in: output, outside: outside, read: { x, y in
                Float(words.data[(y - rect.y) * rect.width + x - rect.x]) / 65535
            }, encode: Exact16.quantize) ?? [UInt16(mask.defaultValue) * 257]
            result.setWordBuffer(GrayMask16(size: output.size, data: bent))
        } else {
            let bytes = mask.buffer
            let bent = resampler?.values(in: output, outside: outside, read: { x, y in
                Float(bytes.data[(y - rect.y) * rect.width + x - rect.x]) / 255
            }, encode: coverageByte) ?? [mask.defaultValue]
            result.buffer = GrayBuffer(width: output.width, height: output.height, data: bent)
        }
        result.origin = output.origin
        result.adjustments = mask.adjustments.scaled(by: surface.featherScale(at: rect))
        result.touch()
        return result
    }

    /// A selection bent within the canvas, or nil when none of it is left there.
    static func selection(_ selection: Selection, in rect: IntRect, canvas: IntRect, surface: WarpSurface,
                          interpolation: Interpolation) -> Selection? {
        guard let resampler = WarpResampler(surface, of: rect, interpolation: interpolation) else { return nil }
        let output = resampler.output.intersection(canvas)
        guard !output.isEmpty else { return nil }
        let mask = selection.mask
        let bent = resampler.values(in: output, outside: 0, covering: .alpha, read: { x, y in Float(mask[x, y]) / 255 },
                                    encode: coverageByte)
        var result = GrayBuffer(size: canvas.size)
        result.placeCoverage(GrayBuffer(width: output.width, height: output.height, data: bent), at: output.origin - canvas.origin)
        let moved = Selection(mask: result)
        return moved.isEmpty ? nil : moved
    }

    private func values<Value: FixedWidthInteger & Sendable>(in area: IntRect, outside: Float, covering: Covering = .mask,
                                                             read: @escaping @Sendable (Int, Int) -> Float,
                                                             encode: (Float) -> Value) -> [Value] {
        var result = [Value](repeating: encode(outside), count: area.area)
        let blocks = TiledSurface.tileCoords(covering: IntRect(size: area.size)).map {
            TiledSurface.tileRect($0).offset(by: area.origin).intersection(area)
        }
        for first in stride(from: 0, to: blocks.count, by: 16) {
            let batch = Array(blocks[first..<min(first + 16, blocks.count)])
            let done = samples(in: batch) { window in
                [SIMD4<Float>](unsafeUninitializedCapacity: window.area) { out, count in
                    for y in window.minY..<window.maxY {
                        for x in window.minX..<window.maxX {
                            let value = read(x, y)
                            out.initializeElement(at: (y - window.y) * window.width + x - window.x, to: SIMD4(value, 0, 0, covering == .mask ? 1 : value))
                        }
                    }
                    count = window.area
                }
            }
            for (block, pixels) in zip(batch, done) {
                guard let pixels else { continue }
                for y in 0..<block.height {
                    let row = (block.y + y - area.y) * area.width + block.x - area.x
                    for x in 0..<block.width {
                        let pixel = pixels[y * block.width + x]
                        result[row + x] = encode(pixel.x + outside * (1 - pixel.w))
                    }
                }
            }
        }
        return result
    }

    // MARK: Blocks

    /// The bent pixels of each block, or nil for a block the surface doesn't reach. `read` gives premultiplied source pixels.
    func samples(in blocks: [IntRect], read: @escaping @Sendable (IntRect) -> [SIMD4<Float>]) -> [[SIMD4<Float>]?] {
        var results = [[SIMD4<Float>]?](repeating: nil, count: blocks.count)
        results.withUnsafeMutableBufferPointer { buffer in
            // Each iteration owns one element.
            nonisolated(unsafe) let out = buffer
            DispatchQueue.concurrentPerform(iterations: blocks.count) { out[$0] = samples(in: blocks[$0], read: read) }
        }
        return results
    }

    private func samples(in block: IntRect, read: (IntRect) -> [SIMD4<Float>]) -> [SIMD4<Float>]? {
        guard !block.isEmpty else { return nil }
        let low = SIMD2(Double(block.minX), Double(block.minY)), high = SIMD2(Double(block.maxX), Double(block.maxY))
        var cells: [Int] = []
        var window = Box(low: SIMD2(repeating: .infinity), high: SIMD2(repeating: -.infinity))
        for row in 0..<mesh.rows where rows[row].high >= low.y && rows[row].low <= high.y {
            for column in 0..<mesh.columns {
                let index = row * mesh.columns + column, box = boxes[index]
                guard box.high.x >= low.x, box.high.y >= low.y, box.low.x <= high.x, box.low.y <= high.y else { continue }
                cells.append(index)
                let at = SIMD2(Double(column), Double(row)), size = SIMD2(Double(mesh.columns), Double(mesh.rows))
                window = Box(low: simd_min(window.low, (at - 0.25) / size), high: simd_max(window.high, (at + 1.25) / size))
            }
        }
        guard !cells.isEmpty else { return nil }
        var needed = sourceRect(window)
        if cells.count == 1 || needed.area > Self.windowLimit { needed = sourceRect(exactWindow(of: cells, in: block) ?? window) }
        if needed.area > Self.windowLimit, block.width > 1 || block.height > 1 { return split(block, read: read) }
        let pixels = read(needed)
        return pixels.withUnsafeBufferPointer { draw(cells, in: block, from: $0, window: needed) }
    }

    private func sourceRect(_ window: Box) -> IntRect {
        let size = SIMD2(Double(source.width), Double(source.height))
        let low = simd_clamp(window.low, .zero, .one) * size, high = simd_clamp(window.high, .zero, .one) * size
        // Cubic samples reach two pixels on.
        return IntRect(x: source.x + Int(low.x.rounded(.down)) - 3, y: source.y + Int(low.y.rounded(.down)) - 3,
                       width: Int((high.x - low.x).rounded(.up)) + 7, height: Int((high.y - low.y).rounded(.up)) + 7).intersection(source)
    }

    /// A few large cells may reach far past the block, so this looks at where the block's own pixels come from.
    private func exactWindow(of cells: [Int], in block: IntRect) -> Box? {
        var low = SIMD2(repeating: Double.infinity), high = -low
        let size = SIMD2(Double(mesh.columns), Double(mesh.rows))
        forEachTriangle(of: cells) { index, triangle in
            let from = simd_max(triangle.low, SIMD2(Double(block.minX), Double(block.minY)))
            let to = simd_min(triangle.high, SIMD2(Double(block.maxX), Double(block.maxY)))
            guard from.x <= to.x, from.y <= to.y else { return }
            let at = SIMD2(Double(index % mesh.columns), Double(index / mesh.columns))
            for corner in [from, to, SIMD2(from.x, to.y), SIMD2(to.x, from.y)] {
                // The place is linear in the triangle, so a corner outside it only widens the window.
                let place = (at + simd_clamp(triangle.place(corner), .zero, .one)) / size
                low = simd_min(low, place)
                high = simd_max(high, place)
            }
        }
        guard low.x.isFinite else { return nil }
        // The exact place can be a little past the triangle's.
        return Box(low: low - 0.25 / size, high: high + 0.25 / size)
    }

    private func split(_ block: IntRect, read: (IntRect) -> [SIMD4<Float>]) -> [SIMD4<Float>]? {
        let wide = block.width >= block.height
        let half = wide ? block.width / 2 : block.height / 2
        let parts = [IntRect(x: block.x, y: block.y, width: wide ? half : block.width, height: wide ? block.height : half),
                     IntRect(x: wide ? block.x + half : block.x, y: wide ? block.y : block.y + half,
                             width: wide ? block.width - half : block.width, height: wide ? block.height : block.height - half)]
        var result: [SIMD4<Float>]?
        for part in parts {
            guard let pixels = samples(in: part, read: read) else { continue }
            if result == nil { result = Array(repeating: .zero, count: block.area) }
            for y in 0..<part.height {
                let row = (part.y - block.y + y) * block.width + part.x - block.x
                result?.replaceSubrange(row..<(row + part.width), with: pixels[(y * part.width)..<((y + 1) * part.width)])
            }
        }
        return result
    }

    private func forEachTriangle(of cells: [Int], _ body: (Int, WarpTriangle) -> Void) {
        for index in cells {
            let corner = index / mesh.columns * (mesh.columns + 1) + index % mesh.columns
            for second in [false, true] {
                if let triangle = WarpTriangle(mesh.points, corner: corner, stride: mesh.columns + 1, second: second) { body(index, triangle) }
            }
        }
    }

    /// Cells are drawn in order, each over what is there.
    private func draw(_ cells: [Int], in block: IntRect, from pixels: UnsafeBufferPointer<SIMD4<Float>>, window: IntRect) -> [SIMD4<Float>]? {
        // Pixels an outline goes through, numbered from 1.
        var outline = [Int32](repeating: 0, count: block.area)
        var outlined = 0
        // Nearest Neighbor keeps hard edges.
        for index in cells where interpolation != .nearestNeighbor && mesh.outlines[index] != 0 { mark(index, in: block, &outline, &outlined) }
        var parts = [SIMD4<Float>](repeating: .zero, count: outlined * 16)
        var result = [SIMD4<Float>](repeating: .zero, count: block.area)
        var touched = false
        let size = SIMD2(Double(mesh.columns), Double(mesh.rows)), reach = mesh.reach, surface = mesh.surface
        let method = interpolation, window = window, source = source
        func sample(_ target: SIMD2<Double>, _ place: SIMD2<Double>, _ at: SIMD2<Double>) -> SIMD4<Float> {
            let uv = simd_clamp(surface.solve(target, from: (at + place) / size, reach: reach), .zero, .one)
            return ImageResampler.sample(surface.sourcePoint(uv), source: source, method: method, exact: false) { x, y in
                let x = clamp(x, window.minX, window.maxX - 1), y = clamp(y, window.minY, window.maxY - 1)
                return pixels[(y - window.y) * window.width + x - window.x]
            }
        }
        result.withUnsafeMutableBufferPointer { result in
            parts.withUnsafeMutableBufferPointer { parts in
                outline.withUnsafeBufferPointer { outline in
                    forEachTriangle(of: cells) { index, triangle in
                        let at = SIMD2(Double(index % mesh.columns), Double(index / mesh.columns))
                        let minX = max(block.minX, Int((triangle.low.x - 0.5).rounded(.down))), maxX = min(block.maxX - 1, Int(triangle.high.x.rounded(.up)))
                        let minY = max(block.minY, Int((triangle.low.y - 0.5).rounded(.down))), maxY = min(block.maxY - 1, Int(triangle.high.y.rounded(.up)))
                        guard minX <= maxX, minY <= maxY else { return }
                        for y in minY...maxY {
                            for x in minX...maxX {
                                let i = (y - block.y) * block.width + x - block.x
                                let center = SIMD2(Double(x) + 0.5, Double(y) + 0.5)
                                if outline[i] == 0 {
                                    guard triangle.covers(center) else { continue }
                                    let color = sample(center, triangle.place(center), at)
                                    result[i] = color + result[i] * (1 - color.w)
                                    touched = true
                                    continue
                                }
                                for part in 0..<16 {
                                    let point = center + WarpMesh.parts[part]
                                    guard triangle.covers(point) else { continue }
                                    let color = sample(point, triangle.place(point), at), j = (Int(outline[i]) - 1) * 16 + part
                                    parts[j] = color + parts[j] * (1 - color.w)
                                    touched = true
                                }
                            }
                        }
                    }
                    guard outlined > 0 else { return }
                    for i in outline.indices where outline[i] > 0 {
                        let first = (Int(outline[i]) - 1) * 16
                        result[i] = parts[first..<(first + 16)].reduce(.zero, +) / 16
                    }
                }
            }
        }
        return touched ? result : nil
    }

    private func mark(_ index: Int, in block: IntRect, _ outline: inout [Int32], _ count: inout Int) {
        let sides = mesh.outlines[index], stride = mesh.columns + 1
        let i = index / mesh.columns * stride + index % mesh.columns
        let a = mesh.points[i], b = mesh.points[i + 1], c = mesh.points[i + stride + 1], d = mesh.points[i + stride]
        for (side, from, to) in [(WarpMesh.top, a, b), (WarpMesh.right, b, c), (WarpMesh.bottom, d, c), (WarpMesh.left, a, d),
                                 (WarpMesh.diagonal, a, c)] where sides & side != 0 {
            let low = simd_min(from, to), high = simd_max(from, to), along = to - from
            let minY = max(block.minY, Int(low.y.rounded(.down)) - 1), maxY = min(block.maxY - 1, Int(high.y.rounded(.up)))
            guard minY <= maxY else { continue }
            for y in minY...maxY {
                // Only the part of the side that is in this row can be in its pixels.
                var left = low.x, right = high.x
                if abs(along.y) > 1e-9 {
                    let t0 = clamp((Double(y) - from.y) / along.y, 0, 1), t1 = clamp((Double(y + 1) - from.y) / along.y, 0, 1)
                    left = min(from.x + along.x * t0, from.x + along.x * t1)
                    right = max(from.x + along.x * t0, from.x + along.x * t1)
                }
                let minX = max(block.minX, Int(left.rounded(.down)) - 1), maxX = min(block.maxX - 1, Int(right.rounded(.up)))
                guard minX <= maxX else { continue }
                for x in minX...maxX {
                    let i = (y - block.y) * block.width + x - block.x
                    guard outline[i] == 0 else { continue }
                    let center = SIMD2(Double(x) + 0.5, Double(y) + 0.5)
                    guard WarpMesh.crosses(from, to, center) else { continue }
                    count += 1
                    outline[i] = Int32(count)
                }
            }
        }
    }
}

/// Premultiplied Float32 pixels from any raster's own tiles.
private struct NativeReader: Sendable {
    private let raster: RasterContent

    init(_ raster: RasterContent) { self.raster = raster }

    @Sendable func pixels(in rect: IntRect) -> [SIMD4<Float>] {
        switch raster.surface.format {
        case .rgba32f, .rgba16u: return raster.readFloatPixels(in: rect)
        case .rgba8, .rgba16f:
            return raster.read(documentRect: rect).data.withUnsafeBytes { $0.bindMemory(to: SIMD4<Float16>.self).map { SIMD4<Float>($0) } }
        }
    }
}
