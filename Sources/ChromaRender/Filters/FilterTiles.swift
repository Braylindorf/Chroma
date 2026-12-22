import ChromaCore
import Foundation

/// A tile reads from the same immutable rectangle as a whole render. Coordinates at
/// the source edge clamp there, and the origin of the Gaussian/box grid never moves.
struct FilterTiles {
    static let textureLimit = 16_384
    static let workingArea = 16 * 1024 * 1024

    let limit: Int
    let areaLimit: Int

    init(limit: Int, areaLimit: Int = Self.workingArea) {
        self.limit = limit
        self.areaLimit = areaLimit
    }

    var gathered: Self { Self(limit: min(limit, 512), areaLimit: 512 * 512) }

    /// For edits that read only the pixel they change. Tiling them costs no halo, so they split well under the texture
    /// limit, which also bounds their scratch memory.
    var pointwise: Self { Self(limit: min(limit, 4096), areaLimit: areaLimit) }

    func fits(_ size: IntSize) -> Bool {
        size.width <= limit && size.height <= limit
    }

    func forEach(in affected: IntRect, source: IntRect, halo: IntPoint = .zero,
                 grid: Int = 1, origin: IntPoint? = nil,
                 _ render: (IntRect, IntRect) throws -> Void) throws {
        guard !affected.isEmpty else { return }
        if fits(source.size) {
            try render(source, affected)
            return
        }

        // Leave room for a full halo before choosing how much output to render.
        // A large radius can require a window bigger than the preferred tile size.
        let xHalo = min(source.width - 1, halo.x)
        let yHalo = min(source.height - 1, halo.y)
        let edge = min(2048, limit)
        func outputLength(_ length: Int, halo: Int) -> Int {
            let available = edge - 2 * halo - grid + 1
            return min(length, available > 0 ? available : max(1, min(512, edge / 2)))
        }
        var width = outputLength(affected.width, halo: xHalo)
        var height = outputLength(affected.height, halo: yHalo)
        let anchor = origin ?? source.origin
        func footprint(_ length: Int, halo: Int, source: Int) -> Int {
            min(source, length + 2 * halo + grid - 1)
        }
        // Limit tile scratch when one output pixel and its halo fit the area budget.
        let minimumArea = footprint(1, halo: xHalo, source: source.width) *
            footprint(1, halo: yHalo, source: source.height)
        while minimumArea <= areaLimit &&
            footprint(width, halo: xHalo, source: source.width) *
            footprint(height, halo: yHalo, source: source.height) > areaLimit && (width > 1 || height > 1) {
            if width >= height { width = max(1, width / 2) }
            else { height = max(1, height / 2) }
        }
        // The internal test limit may be smaller than the halo. Enforce the hardware
        // limit independently before any tile can be published.
        let maxWidth = footprint(width, halo: xHalo, source: source.width)
        let maxHeight = footprint(height, halo: yHalo, source: source.height)
        guard maxWidth <= Self.textureLimit, maxHeight <= Self.textureLimit else {
            throw FilterError.notEditable("The filter's sampling window exceeds Metal’s 16,384-pixel texture limit.")
        }

        for y in stride(from: affected.minY, to: affected.maxY, by: height) {
            for x in stride(from: affected.minX, to: affected.maxX, by: width) {
                try Task.checkCancellation()
                let output = IntRect(x: x, y: y, width: min(width, affected.maxX - x),
                                     height: min(height, affected.maxY - y))
                let left = max(source.minX, anchor.x + floorDiv(x - xHalo - anchor.x, grid) * grid)
                let top = max(source.minY, anchor.y + floorDiv(y - yHalo - anchor.y, grid) * grid)
                let right = min(source.maxX, output.maxX + xHalo)
                let bottom = min(source.maxY, output.maxY + yHalo)
                let input = IntRect(x: left, y: top, width: right - left, height: bottom - top)
                try render(input, output)
            }
        }
    }
}

extension Filter {
    var textureGrid: Int {
        if case .boxBlur = self { return 64 }
        return gaussianScale
    }

    /// The read halo for a subdivided source. The outer edge remains the edge of sourceRect.
    var tileHalo: IntPoint {
        let reach: Int
        switch self {
        case .boxBlur(let radius), .minimum(let radius), .maximum(let radius):
            reach = Int(radius.rounded())
        case .median(let radius):
            reach = Int(radius.rounded(.down))
        case .gaussianBlur, .unsharpMask, .highPass:
            reach = sampleRadius + gaussianScale
        case .wave(_, let amplitude):
            return IntPoint(x: 0, y: Self.displacementHalo(amplitude))
        case .ripple(let amount, _):
            reach = Self.displacementHalo(amount * 0.03)
        default:
            reach = max(0, sampleRadius)
        }
        return IntPoint(x: reach, y: reach)
    }

    private static func displacementHalo(_ reach: Float) -> Int {
        guard reach.isFinite else { return 0 }
        return Int(min(ceil(abs(Double(reach))) + 1, Double(FilterTiles.textureLimit)))
    }

    /// These effects can read from distant parts of the raster. Displacement usually
    /// fits a halo and only needs gathers when its amplitude is too large for a tile.
    func needsGather(in source: IntRect, windowLimit: Int = 4096) -> Bool {
        switch self {
        case .radialBlur, .twirl, .pinch, .spherize, .offset:
            return true
        case .wave, .ripple:
            let halo = tileHalo
            return min(source.width, 2 * halo.x + 1) > windowLimit || min(source.height, 2 * halo.y + 1) > windowLimit
        default:
            return false
        }
    }
}

extension AdjustmentMath.Range {
    init(filterFormat: PixelFormat, mode: ColorMode) {
        self = mode == .rgb ? Self(pixelFormat: filterFormat) : .bounded
    }
}

@inline(__always)
func finiteFilterPixel(_ pixel: SIMD4<Float>) -> SIMD4<Float> {
    guard pixel.w.isFinite, pixel.w > 0 else { return .zero }
    return SIMD4(pixel.x.isFinite ? pixel.x : 0, pixel.y.isFinite ? pixel.y : 0,
                 pixel.z.isFinite ? pixel.z : 0, min(1, pixel.w))
}

/// Workers use disjoint contiguous rows and return before the borrowed storage leaves scope.
func forFilterRows(in rect: IntRect, minimumPixelsPerLane: Int = 32 * 1024,
                   _ work: @Sendable (Range<Int>) -> Void) {
    let lanes = min(ProcessInfo.processInfo.activeProcessorCount, rect.height, max(1, rect.area / minimumPixelsPerLane))
    if lanes <= 1 { work(rect.minY..<rect.maxY); return }
    DispatchQueue.concurrentPerform(iterations: lanes) { lane in
        let start = rect.y + rect.height * lane / lanes
        let end = rect.y + rect.height * (lane + 1) / lanes
        work(start..<end)
    }
}
