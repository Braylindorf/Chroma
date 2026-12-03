import Accelerate
import ChromaCore
import CoreGraphics
import Dispatch
import Synchronization

/// Keeps one edge search in flight and replaces its waiting request with the newest pointer location.
final class MagneticTraceWorker: Sendable {
    enum Samples {
        case image(CGImage, IntRect)
        case exact(RasterContent, IntRect, maxDimension: Int)
    }
    typealias Source = @Sendable (IntRect, Int) throws -> Samples

    struct Request: Sendable {
        let generation: Int
        let anchor: CGPoint
        let pointer: CGPoint
        let canvas: IntRect
        let width: Double
        let contrast: Float
        let source: Source
        let publish: @MainActor @Sendable ([CGPoint]) -> Void
    }

    private struct State {
        var next: Request?
        var running = false
    }

    private static let queue = DispatchQueue(label: "Chroma magnetic lasso", qos: .userInitiated)
    private let state = Mutex(State())

    func submit(_ request: Request) {
        let start = state.withLock { state in
            state.next = request
            if state.running { return false }
            state.running = true
            return true
        }
        if start { Self.queue.async { [self] in run() } }
    }

    func discardWaiting() { state.withLock { $0.next = nil } }

    private func run() {
        var edges: MagneticEdges?
        var generation: Int?
        while let request = state.withLock({ state -> Request? in
            defer { state.next = nil }
            if state.next == nil { state.running = false }
            return state.next
        }) {
            let radius = request.width
            let needed = IntRect(enclosing: boundingRect([request.anchor, request.pointer]).insetBy(dx: -radius, dy: -radius))
                .intersection(request.canvas)
            if generation != request.generation || edges?.region.contains(needed) != true {
                generation = request.generation
                let side = max(radius * 2, 88)
                let window = CGRect(x: request.pointer.x - side, y: request.pointer.y - side,
                                    width: side * 2, height: side * 2)
                let rect = IntRect(enclosing: window).intersection(request.canvas)
                switch try? request.source(rect, 112) {
                case .image(let image, let region): edges = MagneticEdges(image: image, region: region)
                case .exact(let raster, let region, let maxDimension):
                    edges = MagneticEdges(raster: raster, region: region, maxDimension: maxDimension)
                case nil: edges = nil
                }
            }
            let path = edges?.trace(from: request.anchor, to: request.pointer, radius: radius, contrast: request.contrast)
                ?? [request.anchor, request.pointer]
            DispatchQueue.main.async { request.publish(path) }
        }
    }
}

struct MagneticEdges {
    let region: IntRect
    let width: Int
    let height: Int
    let magnitude: [Float]

    init?(image: CGImage, region: IntRect) {
        let width = image.width, height = image.height
        guard width > 0, height > 0, !region.isEmpty,
              let gray = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                   space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let data = gray.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        gray.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let count = width * height
        var luma = [Float](repeating: 0, count: count)
        for y in 0..<height {
            for x in 0..<width { luma[y * width + x] = Float(data[y * gray.bytesPerRow + x]) / 255 }
        }
        self.init(luma: luma, size: IntSize(width: width, height: height), region: region)
    }

    init?(raster: RasterContent, region: IntRect, maxDimension: Int) {
        guard !region.isEmpty, maxDimension > 0 else { return nil }
        let factor = min(1, Double(maxDimension) / Double(max(region.width, region.height)))
        let width = max(1, Int((Double(region.width) * factor).rounded()))
        let height = max(1, Int((Double(region.height) * factor).rounded()))
        let luma = (0..<(width * height)).map { i -> Float in
            let x = i % width, y = i / width
            let loX = x * region.width / width, hiX = (x + 1) * region.width / width
            let loY = y * region.height / height, hiY = (y + 1) * region.height / height
            var weighted = 0.0
            for row in loY..<hiY {
                for col in loX..<hiX {
                    let p = region.origin + IntPoint(x: col, y: row)
                    let code = SIMD4<Double>(raster.exact16Pixel(at: p) ?? .zero)
                    weighted += (code.x * 299 + code.y * 587 + code.z * 114) * code.w
                }
            }
            return Float(weighted / (Double((hiX - loX) * (hiY - loY)) * 4_294_836_225_000))
        }
        self.init(luma: luma, size: IntSize(width: width, height: height), region: region)
    }

    private init?(luma: [Float], size: IntSize, region: IntRect) {
        width = size.width
        height = size.height
        self.region = region
        let stride = width * MemoryLayout<Float>.stride
        var luma = luma
        var dx = [Float](repeating: 0, count: luma.count), dy = dx
        let rows = vImagePixelCount(height), columns = vImagePixelCount(width)
        let sobelX: [Float] = [-1, 0, 1, -2, 0, 2, -1, 0, 1]
        let sobelY: [Float] = [-1, -2, -1, 0, 0, 0, 1, 2, 1]
        let error = luma.withUnsafeMutableBufferPointer { input in
            var source = vImage_Buffer(data: input.baseAddress, height: rows, width: columns, rowBytes: stride)
            func gradient(_ kernel: [Float], into output: inout [Float]) -> vImage_Error {
                output.withUnsafeMutableBufferPointer { data in
                    var result = vImage_Buffer(data: data.baseAddress, height: rows, width: columns, rowBytes: stride)
                    return vImageConvolve_PlanarF(&source, &result, nil, 0, 0, kernel, 3, 3, 0,
                                                   vImage_Flags(kvImageEdgeExtend))
                }
            }
            return gradient(sobelX, into: &dx) | gradient(sobelY, into: &dy)
        }
        guard error == kvImageNoError else { return nil }
        magnitude = dx.indices.map { min(1, hypotf(dx[$0], dy[$0]) / 4) }
    }

    private var stepX: Double { Double(region.width) / Double(width) }
    private var stepY: Double { Double(region.height) / Double(height) }

    private func point(_ index: Int) -> CGPoint {
        CGPoint(x: Double(region.x) + (Double(index % width) + 0.5) * stepX,
                y: Double(region.y) + (Double(index / width) + 0.5) * stepY)
    }

    private func cell(_ p: CGPoint) -> Int {
        let x = clamp(Int(((p.x - Double(region.x)) / stepX).rounded(.down)), 0, width - 1)
        let y = clamp(Int(((p.y - Double(region.y)) / stepY).rounded(.down)), 0, height - 1)
        return y * width + x
    }

    func trace(from anchor: CGPoint, to pointer: CGPoint, radius: Double, contrast: Float) -> [CGPoint] {
        guard region.cgRect.insetBy(dx: -1, dy: -1).contains(anchor) else { return [anchor, pointer] }
        let start = cell(anchor), target = cell(pointer)
        let reach = max(radius, max(stepX, stepY) * 0.75)
        let search = IntRect(enclosing: CGRect(x: pointer.x - reach, y: pointer.y - reach, width: reach * 2, height: reach * 2))
            .intersection(region)
        guard !search.isEmpty else { return [anchor, pointer] }
        let first = cell(search.origin.cgPoint), last = cell(CGPoint(x: search.maxX, y: search.maxY))
        var end = target
        var best: Float = 0
        for y in (first / width)...(last / width) {
            for x in (first % width)...(last % width) {
                let index = y * width + x
                guard index != start, magnitude[index] > contrast else { continue }
                let distance = point(index).distance(to: pointer)
                guard distance <= reach else { continue }
                let score = magnitude[index] - 0.25 * Float(distance / reach)
                if score > best { best = score; end = index }
            }
        }
        guard best > 0, start != end else { return [anchor, pointer] }

        // Eight neighbors give diagonal edges equal treatment. A strictly positive floor
        // keeps the search from wandering arbitrarily far along strong edges.
        var distance = [Float](repeating: .infinity, count: magnitude.count)
        var previous = [Int](repeating: -1, count: magnitude.count)
        var waiting = EdgeHeap()
        let costs = magnitude.map { 0.15 + 5 * (1 - $0) * (1 - $0) }
        distance[start] = 0
        waiting.push((start, 0))
        while let node = waiting.pop() {
            if node.cost != distance[node.index] { continue }
            if node.index == end { break }
            let x = node.index % width, y = node.index / width
            for v in max(0, y - 1)...min(height - 1, y + 1) {
                for u in max(0, x - 1)...min(width - 1, x + 1) where u != x || v != y {
                    let next = v * width + u
                    let step: Float = u != x && v != y ? 1.41421356 : 1
                    let cost = node.cost + step * (costs[node.index] + costs[next]) * 0.5
                    if cost < distance[next] {
                        distance[next] = cost
                        previous[next] = node.index
                        waiting.push((next, cost))
                    }
                }
            }
        }
        var points: [CGPoint] = []
        var index = end
        while index != start, index >= 0 {
            points.append(point(index))
            index = previous[index]
        }
        points.append(anchor)
        return points.reversed()
    }
}

private struct EdgeHeap {
    typealias Node = (index: Int, cost: Float)
    private var entries: [Node] = []

    mutating func push(_ node: Node) {
        entries.append(node)
        var child = entries.count - 1
        while child > 0 {
            let parent = (child - 1) / 2
            guard entries[parent].cost > entries[child].cost else { break }
            entries.swapAt(parent, child)
            child = parent
        }
    }

    mutating func pop() -> Node? {
        guard let first = entries.first else { return nil }
        let last = entries.removeLast()
        guard !entries.isEmpty else { return first }
        entries[0] = last
        var parent = 0
        while 2 * parent + 1 < entries.count {
            let left = 2 * parent + 1, right = left + 1
            let child = right < entries.count && entries[right].cost < entries[left].cost ? right : left
            guard entries[child].cost < entries[parent].cost else { break }
            entries.swapAt(child, parent)
            parent = child
        }
        return first
    }
}
