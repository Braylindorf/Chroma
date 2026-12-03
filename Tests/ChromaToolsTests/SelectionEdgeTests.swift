import ChromaCore
import CoreGraphics
import Foundation
@testable import ChromaTools
import Testing

@Suite struct SelectionEdgeTests {
    static let size = IntSize(width: 124, height: 96)

    static func coverage(_ x: Int, _ y: Int, edge: Int = 60) -> Float {
        if y >= 56 { return x < edge ? 1 : 0 }
        // Three soft tapered strands extend away from the solid edge.
        let strand = max(0, 1 - abs(Float(y % 12) - 5) / 3)
        return max(clamp(Float(edge - x + 4) / 9, 0, 1),
                   strand * clamp(Float(edge + 10 - x) / 13, 0, 1))
    }

    static func image(region: IntRect) throws -> CGImage {
        var bytes = [UInt8]()
        bytes.reserveCapacity(region.area * 4)
        for y in region.minY..<region.maxY {
            let background: Float = y < 31 ? 0.76 : 0.96
            for x in region.minX..<region.maxX {
                let alpha = coverage(x, y)
                let texture = Float((x ^ y) & 3) * 0.005
                let value = UInt8((255 * (0.12 * alpha + background * (1 - alpha) + texture)).rounded())
                bytes.append(contentsOf: [value, value, value, 255])
            }
        }
        let provider = try #require(CGDataProvider(data: Data(bytes) as CFData))
        let space = try #require(CGColorSpace(name: CGColorSpace.linearSRGB))
        return try #require(CGImage(width: region.width, height: region.height, bitsPerComponent: 8,
                                    bitsPerPixel: 32, bytesPerRow: region.width * 4, space: space,
                                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                    provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    }

    @Test func alphaSolveBeatsFeatherAndKeepsTheHardEdge() throws {
        let size = Self.size
        let source = Selection(rect: IntRect(x: 0, y: 0, width: 58, height: size.height), canvas: size)
        let feather = SelectionOps.refine(source, SelectionRefinement(feather: 4))
        for smart in [false, true] {
            let (result, detected) = try SelectionOps.refine(source, SelectionRefinement(radius: 14, smartRadius: smart),
                                                            guide: { (try Self.image(region: $0), $0) }, showEdge: true)
            let band = try #require(detected)
            func error(_ selection: Selection) -> Float {
                var difference: Float = 0
                for y in 0..<48 {
                    for x in 47..<72 { difference += abs(selection.coverage(x, y) - Self.coverage(x, y)) }
                }
                return difference / (48 * 25)
            }
            #expect(error(result) < 0.04)
            #expect(error(result) < error(source) * 0.5)
            #expect(error(result) < error(feather) * 0.65)
            #expect(result.mask[58, 76] == 255)
            #expect(result.mask[60, 76] == 0)
            #expect(band[10, 5] == 0 && band[100, 30] == 0)
            #expect(band[69, 18] == 255)
            #expect(band[69, 76] == (smart ? 0 : 255))
            for y in 0..<size.height { #expect(result.mask[70, y] == 0) }
            #expect(band.data.indices.allSatisfy { band.data[$0] != 0 || result.mask.data[$0] == source.mask.data[$0] })
        }
    }

    /// Dark hair on a dark wall, as an ordinary sRGB picture. Eight bits of linear light would leave only a few steps
    /// between the two.
    @Test func aDarkEdgeKeepsItsSteps() throws {
        let size = IntSize(width: 160, height: 24)
        func truth(_ x: Int) -> Double { clamp(Double(100 - x) / 40, 0, 1) }
        var bytes = [UInt8]()
        for _ in 0..<size.height {
            for x in 0..<size.width {
                let linear = 0.003 * truth(x) + 0.024 * (1 - truth(x))
                let code = UInt8((255 * (1.055 * pow(linear, 1 / 2.4) - 0.055)).rounded())
                bytes.append(contentsOf: [code, code, code, 255])
            }
        }
        let provider = try #require(CGDataProvider(data: Data(bytes) as CFData))
        let sRGB = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let picture = try #require(CGImage(width: size.width, height: size.height, bitsPerComponent: 8, bitsPerPixel: 32,
                                           bytesPerRow: size.width * 4, space: sRGB,
                                           bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                           provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let start = Selection(rect: IntRect(x: 0, y: 0, width: 80, height: size.height), canvas: size)
        let canvas = IntRect(size: size)
        let result = try SelectionOps.refine(start, SelectionRefinement(radius: 30), guide: { _ in (picture, canvas) }).selection
        let worst = (62..<98).map { abs(Double(result.coverage($0, 12)) - truth($0)) }.max() ?? 1
        #expect(worst < 0.06, "off by \(worst)")
    }

    @Test func zeroRadiusDoesNotReadThePictureOrChangeBytes() throws {
        let selection = Selection(rect: IntRect(x: 3, y: 0, width: 80, height: 79), canvas: Self.size)
        let settings = SelectionRefinement(feather: 2.5, smartRadius: true)
        let result = try SelectionOps.refine(selection, settings, guide: { region in
            Issue.record("Radius zero read the image in \(region).")
            throw SelectionEdgeError.unreadableGuide
        }, showEdge: true)
        #expect(result.selection.mask == SelectionOps.refine(selection, settings).mask)
        #expect(result.band?.nonZeroBounds() == nil)
        #expect(throws: SelectionEdgeError.missingGuide) {
            try SelectionOps.refine(selection, SelectionRefinement(radius: 1), guide: nil)
        }
        let scaled = SelectionRefinement(radius: 250, smartRadius: true).scaled(by: 0.125)
        #expect(scaled.radius == 31.25 && scaled.smartRadius)
    }
}
