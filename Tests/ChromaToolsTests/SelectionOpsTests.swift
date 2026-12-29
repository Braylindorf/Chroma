import ChromaCore
@testable import ChromaTools
import CoreGraphics
import Testing

@Suite struct SelectionOpsTests {
    private let size = IntSize(width: 24, height: 20)

    @Test func ellipseHasPartialCoverageAndHonorsAA() {
        let rect = CGRect(x: 3, y: 4, width: 13, height: 9)
        let soft = SelectionOps.ellipse(rect, canvas: size)
        let hard = SelectionOps.ellipse(rect, canvas: size, antiAlias: false)
        #expect(soft.mask.data.contains { $0 > 0 && $0 < 255 })
        #expect(hard.mask.data.allSatisfy { $0 == 0 || $0 == 255 })
        #expect(soft.mask[9, 8] == 255)
        #expect(soft.mask[3, 4] == 0)
        #expect(soft.mask[9, 16] == 0)
    }

    @Test func polygonUsesEvenOddForRepeatedLoops() {
        let loop = [CGPoint(x: 2, y: 2), CGPoint(x: 15, y: 2),
                    CGPoint(x: 15, y: 13), CGPoint(x: 2, y: 13)]
        #expect(SelectionOps.polygon(loop, canvas: size).mask[7, 6] == 255)
        #expect(SelectionOps.polygon(loop + loop, canvas: size).isEmpty)
    }

    @Test func wandToleranceContiguityAndEdgeCoverage() {
        var image = PixelBuffer(width: 6, height: 1, fill: .white)
        for (x, gray) in [Float(0.2), 0.22, 0.26, 0.9, 0.2, 0.22].enumerated() {
            image.setPixel(x, 0, SIMD4(gray, gray, gray, 1))
        }
        let seed = IntPoint.zero
        let contiguous = SelectionOps.magicWand(image: image, seed: seed, tolerance: 8, contiguous: true, antiAlias: false)
        #expect(contiguous.mask.data == [255, 255, 0, 0, 0, 0])
        let global = SelectionOps.magicWand(image: image, seed: seed, tolerance: 8, contiguous: false, antiAlias: false)
        #expect(global.mask.data == [255, 255, 0, 0, 255, 255])
        let soft = SelectionOps.magicWand(image: image, seed: seed, tolerance: 8, contiguous: true, antiAlias: true)
        #expect(soft.mask[2, 0] > 0 && soft.mask[2, 0] < 128)
        #expect(soft.mask[4, 0] == 0)
    }

    @Test func featherExpandContractAndBorder() {
        let mask = Selection(rect: IntRect(x: 7, y: 6, width: 9, height: 7), canvas: size)
        let feathered = SelectionOps.feather(mask, radius: 4)
        #expect(feathered.mask[11, 9] > 220)
        #expect(feathered.mask[6, 9] > 0 && feathered.mask[6, 9] < 128)
        #expect(feathered.mask[7, 9] > feathered.mask[6, 9])
        #expect(feathered.mask[6, 9] == feathered.mask[16, 9])
        let expanded = SelectionOps.expand(mask, by: 2)
        #expect(expanded.mask[6, 5] == 255)
        #expect(expanded.mask[5, 4] == 0)
        #expect(expanded.bounds == IntRect(x: 5, y: 4, width: 13, height: 11))
        let contracted = SelectionOps.contract(mask, by: 2)
        #expect(contracted.bounds == IntRect(x: 9, y: 8, width: 5, height: 3))
        let border = SelectionOps.border(mask, width: 4)
        #expect(border.mask[6, 9] == 255)
        #expect(border.mask[11, 9] == 0)
    }

    @Test func outlineClosesOuterContourAndHole() {
        var ring = Selection(rect: IntRect(x: 0, y: 0, width: 10, height: 10), canvas: size)
        ring.combine(Selection(rect: IntRect(x: 3, y: 3, width: 4, height: 4), canvas: size), mode: .subtract)
        let path = SelectionOps.outline(ring)
        var closed = 0
        path.applyWithBlock { if $0.pointee.type == .closeSubpath { closed += 1 } }
        #expect(!path.isEmpty)
        #expect(closed == 2)
        #expect(path.boundingBoxOfPath == CGRect(x: 0, y: 0, width: 10, height: 10))
        #expect(!path.contains(CGPoint(x: 5, y: 5), using: .evenOdd))
    }

    @Test func growSimilarAndColorRangeMeasureColorAndConnectivity() {
        var image = PixelBuffer(width: 6, height: 1, fill: selectionRed)
        image.setPixel(2, 0, selectionBlue.premultiplied)
        image.setPixel(5, 0, SIMD4(0.96, 0, 0, 1))
        let seed = Selection(rect: IntRect(x: 0, y: 0, width: 1, height: 1), canvas: image.size)
        #expect(SelectionOps.grow(seed, image: image, tolerance: 12).mask.data == [255, 255, 0, 0, 0, 0])
        #expect(SelectionOps.similar(seed, image: image, tolerance: 12).mask.data == [255, 255, 0, 255, 255, 255])
        let range = SelectionOps.colorRange(image: image, color: selectionRed, fuzziness: 20)
        #expect(range.mask[2, 0] == 0)
        #expect(range.mask[5, 0] > 0 && range.mask[5, 0] < 255)
    }

    /// The old edge of an anti-aliased or feathered selection must not stay behind as a partly selected ring.
    @Test func growFillsInTheSoftEdgeItStartsFrom() {
        let size = IntSize(width: 32, height: 32)
        let image = PixelBuffer(width: 32, height: 32, fill: selectionRed)
        let ellipse = CGPath(ellipseIn: CGRect(x: 8.3, y: 9.1, width: 14.6, height: 12.2), transform: nil)
        let seed = SelectionOps.rasterize(ellipse, canvas: size, antiAlias: true, feather: 2)
        #expect(seed.mask.data.contains { $0 > 0 && $0 < 255 })
        #expect(SelectionOps.grow(seed, image: image, tolerance: 12).mask.data.allSatisfy { $0 == 255 })
    }

    @Test func emptyVectorMaskSelectionFollowsInitialFillEvenWhenDisabled() throws {
        for fill: Bool? in [nil, true, false] {
            var path = VectorPath(name: "Clip")
            path.initialFill = fill
            var mask = try #require(VectorMask(path: path, isEnabled: false))
            let selection = try SelectionOps.fromVectorMask(mask, canvas: size)
            #expect(selection.mask[0, 0] == (fill == false ? 0 : 255))
            mask.adjustments = MaskAdjustments(density: 0.5)
            let partial = try SelectionOps.fromVectorMask(mask, canvas: size)
            #expect(partial.mask[0, 0] == (fill == false ? 128 : 255))
        }
    }

    @Test func fromAlphaMaskAndSmoothingUseDocumentCoordinates() {
        let halfRed = RGBA(r: 1, g: 0, b: 0, a: 0.5)
        let raster = RasterContent(buffer: PixelBuffer(width: 3, height: 2, fill: halfRed), at: IntPoint(x: -1, y: 4))
        let alpha = SelectionOps.fromAlpha(of: raster, canvas: size)
        #expect(alpha.bounds == IntRect(x: 0, y: 4, width: 2, height: 2))
        #expect(alpha.mask[1, 5] == 128)
        var mask = LayerMask(size: IntSize(width: 2, height: 2), fill: 255, origin: IntPoint(x: 3, y: 4))
        mask.buffer[0, 0] = 0
        #expect(SelectionOps.fromMask(mask, canvas: size).mask[3, 4] == 0)
        #expect(SelectionOps.fromMask(mask, canvas: size).mask[0, 0] == 255)
        let speck = Selection(rect: IntRect(x: 8, y: 8, width: 1, height: 1), canvas: size)
        #expect(SelectionOps.smooth(speck, radius: 1).isEmpty)
    }

    @Test func thirtyTwoBitAlphaLoadsAtFullPrecision() {
        // Half float rounds 0.49999 up to 0.5, one level higher.
        var raster = RasterContent(format: .rgba32f)
        let alpha: [Float] = [0.49999, 0.5, 1, 0]
        alpha.map { SIMD4<Float>(repeating: $0) }.withUnsafeBufferPointer {
            raster.writeFloatPixels($0, stride: 4, in: IntRect(x: 0, y: 0, width: 4, height: 1))
        }
        let loaded = SelectionOps.fromAlpha(of: raster, canvas: size)
        #expect((0..<4).map { loaded.mask[$0, 0] } == [127, 128, 255, 0])
    }

    @Test func largeFeatherRetainsCenterAndSoftensEdges() {
        let canvas = IntSize(width: 4000, height: 3000)
        let selection = Selection(rect: IntRect(x: 40, y: 40, width: 3920, height: 2920), canvas: canvas)
        let clock = ContinuousClock()
        let start = clock.now
        let result = SelectionOps.feather(selection, radius: 50)
        let time = start.duration(to: clock.now)
        print("Feather radius 50 on 4000×3000: \(time)")
        #expect(result.mask[39, 1500] > 0 && result.mask[39, 1500] < 128)
        #expect(result.mask[2000, 1500] == 255)
    }
}
