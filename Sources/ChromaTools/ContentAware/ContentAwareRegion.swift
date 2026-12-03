import ChromaCore
import CoreGraphics
import Foundation

/// A dense scratch window in document coordinates. Only the windows involved in the edit are read.
struct ContentAwarePixels: Sendable {
    let rect: IntRect
    var values: [SIMD4<Float>]

    init(rect: IntRect, values: [SIMD4<Float>]) {
        self.rect = rect
        self.values = values
    }

    init(rect: IntRect, image: PaintImage) {
        self.rect = rect
        if case .raster(let raster) = image, raster.surface.format == .rgba32f {
            values = raster.readFloatPixels(in: rect)
            return
        }
        var values = [SIMD4<Float>](repeating: .zero, count: rect.area)
        values.withUnsafeMutableBufferPointer { output in
            if case .raster(let raster) = image {
                let region = rect.offset(by: .zero - raster.offset)
                for coord in TiledSurface.tileCoords(covering: region) {
                    guard let tile = raster.surface.tiles[coord] else { continue }
                    let tileRect = TiledSurface.tileRect(coord)
                    let hit = tileRect.intersection(region)
                    tile.withUnsafeBytes { bytes in
                        guard let source = bytes.baseAddress else { return }
                        if tile.format == .rgba16u {
                            let words = source.assumingMemoryBound(to: SIMD4<UInt16>.self)
                            for y in hit.minY..<hit.maxY {
                                let inputRow = (y - tileRect.y) * Tile.size - tileRect.x
                                let outputRow = (y - region.y) * region.width - region.x
                                for x in hit.minX..<hit.maxX {
                                    output[outputRow + x] = PixelConversion.unpackRGBA16(words[inputRow + x])
                                }
                            }
                            return
                        }
                        for y in hit.minY..<hit.maxY {
                            let inputRow = (y - tileRect.y) * Tile.size - tileRect.x
                            let outputRow = (y - region.y) * region.width - region.x
                            for x in hit.minX..<hit.maxX {
                                output[outputRow + x] = PixelConversion.read(source, at: inputRow + x, format: tile.format)
                            }
                        }
                    }
                }
            } else {
                for y in rect.minY..<rect.maxY {
                    for x in rect.minX..<rect.maxX { output[(y - rect.y) * rect.width + x - rect.x] = image.pixel(x, y) }
                }
            }
        }
        self.values = values
    }

    @inline(__always)
    subscript(_ x: Int, _ y: Int) -> SIMD4<Float> {
        guard x >= rect.minX, x < rect.maxX, y >= rect.minY, y < rect.maxY else { return .zero }
        return values[(y - rect.y) * rect.width + x - rect.x]
    }
}

struct ContentAwareMask: Sendable {
    let rect: IntRect
    let coverage: GrayBuffer

    init(rect: IntRect, coverage: GrayBuffer) {
        self.rect = rect
        self.coverage = coverage
    }

    init?(_ selection: Selection, canvas: IntRect) throws {
        guard let rect = selection.bounds?.intersection(canvas), !rect.isEmpty else { return nil }
        try Self.checkSize(rect)
        self.init(rect: rect, coverage: selection.mask.coverage(in: rect))
    }

    static func checkSize(_ rect: IntRect) throws {
        guard max(rect.width, rect.height) <= 4096, rect.area <= 2_250_000 else {
            throw ContentAwareError.areaTooLarge
        }
    }

    @inline(__always)
    subscript(_ x: Int, _ y: Int) -> UInt8 { coverage[x - rect.x, y - rect.y] }

    func selection(canvas: IntSize) -> Selection {
        var mask = GrayBuffer(size: canvas)
        mask.placeCoverage(coverage, at: rect.origin)
        return Selection(mask: mask, nonZeroWithin: rect)
    }
}

enum ContentAwareError: LocalizedError, Equatable {
    case areaTooLarge, maskExpansionTooLarge, noDonor, empty, unavailable, samplingFailed

    case dropTooSmall, dropOutsideCanvas

    var errorDescription: String? {
        switch self {
        case .dropTooSmall: "The drop must be at least one pixel wide and high."
        case .dropOutsideCanvas: "Move some of the drop inside the canvas."
        case .areaTooLarge: "This area is too large. Work on smaller regions."
        case .maskExpansionTooLarge: "Move the layer mask closer to the canvas before painting."
        case .noDonor: "There isn't enough opaque source texture near the area."
        case .empty: "Mark an area with pixels to edit."
        case .unavailable: "Content-aware edits require a non-CMYK document."
        case .samplingFailed: "Couldn't sample the visible layers for this edit."
        }
    }
}
