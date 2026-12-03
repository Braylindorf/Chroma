import ChromaCore
import CoreGraphics
import CoreVideo
import Foundation
import Vision

/// Vision owns the request on the worker. Its cancellation API is called from the task's cancellation handler.
final class ForegroundMaskRequest: @unchecked Sendable {
    private let request = VNGenerateForegroundInstanceMaskRequest()

    func cancel() { request.cancel() }

    func coverage(in image: CGImage) throws -> GrayBuffer? {
        try Task.checkCancellation()
        let handler = VNImageRequestHandler(cgImage: image, orientation: .up)
        try handler.perform([request])
        try Task.checkCancellation()
        guard let observation = request.results?.first, !observation.allInstances.isEmpty else { return nil }
        let buffer = try observation.generateScaledMaskForImage(forInstances: observation.allInstances, from: handler)
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_OneComponent32Float else {
            throw ForegroundMaskError.invalidMask
        }
        let flags = CVPixelBufferLockFlags.readOnly
        guard CVPixelBufferLockBaseAddress(buffer, flags) == kCVReturnSuccess else { throw ForegroundMaskError.invalidMask }
        defer { CVPixelBufferUnlockBaseAddress(buffer, flags) }
        guard let address = CVPixelBufferGetBaseAddress(buffer) else { throw ForegroundMaskError.invalidMask }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        var mask = GrayBuffer(width: width, height: height)
        mask.data.withUnsafeMutableBufferPointer { output in
            for y in 0..<height {
                let row = address.advanced(by: y * stride).assumingMemoryBound(to: Float.self)
                for x in 0..<width {
                    let value = row[x]
                    output[y * width + x] = value.isFinite ? UInt8((clamp(value, 0, 1) * 255).rounded()) : 0
                }
            }
        }
        return mask
    }
}

private enum ForegroundMaskError: LocalizedError {
    case invalidMask
    var errorDescription: String? { "Vision returned an unreadable foreground mask." }
}

enum ForegroundSelectionRegion: Sendable {
    case rectangle(CGRect)
    case lasso([CGPoint])

    func bounds(in canvas: IntRect) -> IntRect? {
        let rect: CGRect
        switch self {
        case .rectangle(let box): rect = box
        case .lasso(let points):
            guard points.count >= 3 else { return nil }
            rect = closedPath(points).boundingBoxOfPath
        }
        let clipped = rect.intersection(canvas.cgRect)
        return clipped.isNull || clipped.isEmpty ? nil : IntRect(enclosing: clipped)
    }

    func selection(from coverage: GrayBuffer, represented image: IntRect, clipped region: IntRect,
                   canvas: IntSize) throws -> Selection {
        var mask = GrayBuffer(size: canvas)
        guard !coverage.size.isEmpty, !image.isEmpty else { return Selection(mask: mask, nonZeroWithin: .zero) }
        let clip: GrayBuffer?
        switch self {
        case .rectangle: clip = nil  // A marquee aligns to whole document pixels.
        case .lasso(let points):
            let origin = region.origin.cgPoint
            clip = SelectionOps.polygon(points.map { $0 - origin }, canvas: region.size).mask
        }
        let xSamples = (region.minX..<region.maxX).map {
            Self.sampleAxis($0, origin: image.x, length: image.width, samples: coverage.width)
        }
        try mask.data.withUnsafeMutableBufferPointer { output in
            try coverage.data.withUnsafeBufferPointer { source in
                try (clip?.data ?? []).withUnsafeBufferPointer { polygon in
                    for y in region.minY..<region.maxY {
                        try Task.checkCancellation()
                        let sy = Self.sampleAxis(y, origin: image.y, length: image.height, samples: coverage.height)
                        let top = sy.lower * coverage.width, bottom = sy.upper * coverage.width
                        for (x, sx) in xSamples.enumerated() {
                            let clip = polygon.isEmpty ? 255 : Int(polygon[(y - region.y) * region.width + x])
                            guard clip > 0 else { continue }
                            let a = Self.mix(source[top + sx.lower], source[top + sx.upper], sx.weight)
                            let b = Self.mix(source[bottom + sx.lower], source[bottom + sx.upper], sx.weight)
                            let value = (a + (b - a) * sy.weight) * Float(clip) / 255
                            output[y * canvas.width + region.x + x] = UInt8(value.rounded())
                        }
                    }
                }
            }
        }
        return Selection(mask: mask, nonZeroWithin: region)
    }

    private static func sampleAxis(_ pixel: Int, origin: Int, length: Int, samples: Int)
        -> (lower: Int, upper: Int, weight: Float) {
        let coordinate = clamp(((Double(pixel - origin) + 0.5) * Double(samples) / Double(length)) - 0.5,
                               0, Double(samples - 1))
        let lower = Int(coordinate)
        return (lower, min(lower + 1, samples - 1), Float(coordinate - Double(lower)))
    }

    private static func mix(_ a: UInt8, _ b: UInt8, _ t: Float) -> Float { Float(a) + (Float(b) - Float(a)) * t }
}
