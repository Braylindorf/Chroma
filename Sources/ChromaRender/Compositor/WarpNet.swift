import ChromaCore
import Metal
import simd

/// A `WarpMesh` on the GPU, with the cells that reach each small square of a region. The net is as fine as the pixels on
/// screen need, whatever the size of the layer.
final class WarpNet {
    /// Display pixels along the side of a square.
    static let binSize = 8

    let revision: UInt64
    let domain: IntRect
    let grid: DisplayGrid
    let mesh: WarpMesh
    /// Points are relative to it, so far-off layers keep their precision.
    let origin: IntPoint
    let points: any MTLBuffer
    /// The surface's own numbers, relative to `origin`.
    let x, y, w: simd_float4x4
    private let boxes: [SIMD4<Float>]
    private let rows: [SIMD2<Float>]

    init(_ surface: WarpSurface, revision: UInt64, domain: IntRect, grid: DisplayGrid, context: MetalContext) throws {
        self.revision = revision
        self.domain = domain
        self.grid = grid
        let part = surface.restricted(to: domain.cgRect)
        let mesh = WarpMesh(part, pixel: Double(grid.factor))
        self.mesh = mesh
        let bounds = part.bounds
        origin = bounds.origin
        let offset = SIMD2(Double(origin.x), Double(origin.y))
        let local = mesh.points.map { SIMD2<Float>($0 - offset) }
        guard let points = local.withUnsafeBytes({ bytes in
            bytes.baseAddress.flatMap { context.device.makeBuffer(bytes: $0, length: bytes.count, options: .storageModeShared) }
        }) else { throw RenderError.textureAllocation(bounds.size) }
        self.points = points
        func narrow(_ m: simd_double4x4) -> simd_float4x4 {
            let (a, b, c, d) = m.columns
            return simd_float4x4(SIMD4<Float>(a), SIMD4<Float>(b), SIMD4<Float>(c), SIMD4<Float>(d))
        }
        x = narrow(part.x - part.w * offset.x)
        y = narrow(part.y - part.w * offset.y)
        w = narrow(part.w)
        // A pixel on the outline takes samples from all of its square, so a cell reaches half a pixel further.
        let reach = Float(grid.factor) * 0.5 + 0.01, stride = mesh.columns + 1
        boxes = [SIMD4<Float>](unsafeUninitializedCapacity: mesh.columns * mesh.rows) { out, count in
            local.withUnsafeBufferPointer { p in
                for row in 0..<mesh.rows {
                    for column in 0..<mesh.columns {
                        let i = row * stride + column
                        let low = simd_min(simd_min(p[i], p[i + 1]), simd_min(p[i + stride], p[i + stride + 1])) - reach
                        let high = simd_max(simd_max(p[i], p[i + 1]), simd_max(p[i + stride], p[i + stride + 1])) + reach
                        out.initializeElement(at: row * mesh.columns + column, to: SIMD4(low.x, low.y, high.x, high.y))
                    }
                }
            }
            count = mesh.columns * mesh.rows
        }
        let cells = boxes
        rows = (0..<mesh.rows).map { row in
            cells[(row * mesh.columns)..<((row + 1) * mesh.columns)].reduce(SIMD2(Float.infinity, -Float.infinity)) {
                SIMD2(min($0.x, $1.y), max($0.y, $1.w))
            }
        }
    }

    /// The cells that reach each square of `region`, in the order they are drawn, after the place each square's begin. The
    /// top bit of that place says that one of them has an outline. Nil when no cell is near.
    func bins(in region: IntRect, context: MetalContext) throws -> (buffer: any MTLBuffer, columns: Int, cells: Int)? {
        let side = Float(Self.binSize * grid.factor)
        let columns = (region.width + Self.binSize - 1) / Self.binSize, lines = (region.height + Self.binSize - 1) / Self.binSize
        let corner = grid.documentRect(region).origin - origin
        let shift = SIMD2(Float(corner.x), Float(corner.y)), last = SIMD2(Float(columns - 1), Float(lines - 1))
        var found: [(cell: UInt32, low: SIMD2<Int32>, high: SIMD2<Int32>)] = []
        var starts = [UInt32](repeating: 0, count: columns * lines + 1)
        let bottom = shift.y + Float(lines) * side
        for row in 0..<mesh.rows where rows[row].y >= shift.y && rows[row].x <= bottom {
            for index in (row * mesh.columns)..<((row + 1) * mesh.columns) {
                let box = boxes[index]
                let low = ((box.lowHalf - shift) / side).rounded(.down), high = ((box.highHalf - shift) / side).rounded(.down)
                guard high.x >= 0, high.y >= 0, low.x <= last.x, low.y <= last.y else { continue }
                let from = SIMD2<Int32>(simd_max(low, .zero)), to = SIMD2<Int32>(simd_min(high, last))
                found.append((UInt32(index) | UInt32(mesh.outlines[index]) << 24, from, to))
                for y in from.y...to.y {
                    for x in from.x...to.x { starts[Int(y) * columns + Int(x) + 1] += 1 }
                }
            }
        }
        guard !found.isEmpty else { return nil }
        for index in 1..<starts.count { starts[index] += starts[index - 1] }
        let total = Int(starts[starts.count - 1])
        guard let buffer = context.device.makeBuffer(length: (starts.count + total) * MemoryLayout<UInt32>.stride,
                                                     options: .storageModeShared) else {
            throw RenderError.textureAllocation(region.size)
        }
        let out = buffer.contents().bindMemory(to: UInt32.self, capacity: starts.count + total)
        for index in starts.indices { out[index] = starts[index] }
        let cells = out + starts.count
        var next = starts
        next.withUnsafeMutableBufferPointer { next in
            for (cell, from, to) in found {
                for y in from.y...to.y {
                    for x in from.x...to.x {
                        let bin = Int(y) * columns + Int(x)
                        if cell >> 24 != 0 { out[bin] |= 1 << 31 }
                        cells[Int(next[bin])] = cell
                        next[bin] += 1
                    }
                }
            }
        }
        return (buffer, columns, starts.count * MemoryLayout<UInt32>.stride)
    }
}
