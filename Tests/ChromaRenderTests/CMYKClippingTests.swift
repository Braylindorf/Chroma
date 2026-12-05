import ChromaCore
@testable import ChromaRender
import CoreGraphics
import Foundation
import simd
import Testing

@Suite struct CMYKClippingTests {
    private struct Sample {
        var ink = SIMD4<Double>.zero
        var alpha = 0.0

        func over(_ base: Self) -> Self {
            Self(ink: ink + base.ink * (1 - alpha), alpha: alpha + base.alpha * (1 - alpha))
        }
    }

    @Test(arguments: CMYKFormat.allCases, ["legacy", "metal4"])
    func clippedProofMatchesDouble(format: CMYKFormat, backend: String) throws {
        let context = try MetalContext(frameBackend: backend)
        #expect((context.metal4Frames != nil) == (backend == "metal4"))
        let canvas = CMYKCanvas()
        let compositor = Compositor(context: context)
        let profile = try CMYKProfile.generic()
        let display = try #require(CGColorSpace(name: CGColorSpace.displayP3)?.copyICCData())
        let transform = try InkColorTransform(sourceICC: profile.bytes, destinationICC: display as Data)
        let conversion = try #require(try transform.ownedReference())
        let size = IntSize(width: 267, height: 4)
        let target = CanvasTarget(rect: IntRect(size: size), grid: .full)
        let maximum = Double(format.maximum)
        var doc = Document(size: size, inkFormat: format, profile: profile)
        var seed: UInt64 = 31
        func next() -> UInt16 {
            seed = seed &* 6364136223846793005 &+ 1
            return UInt16((seed >> 32) % (UInt64(format.maximum) + 1))
        }
        func randomLayer(_ name: String, _ rect: IntRect, clipped: Bool = false) -> Layer {
            var raster = CMYKRaster(format: format, at: rect.origin)
            raster.edit(rect) { p, _ in
                CMYKSample(ink: SIMD4(next(), next(), next(), next()), alpha: p.x.isMultiple(of: 7) ? 0 : next())
            }
            var layer = Layer(name: name, content: .inks(raster))
            layer.isClippingMask = clipped
            layer.opacity = 0.25 + 0.75 * Float(Double(next()) / maximum)
            layer.fillOpacity = 0.25 + 0.75 * Float(Double(next()) / maximum)
            return layer
        }
        func masked(_ layer: Layer) -> Layer {
            var layer = layer
            var mask = LayerMask(size: IntSize(width: 8, height: 2), fill: 53, origin: IntPoint(x: 253, y: 1))
            mask.adjustments = MaskAdjustments(density: 0.73, feather: 2)
            layer.mask = mask
            return layer
        }
        func weighted(_ layer: Layer, _ source: Sample, _ p: IntPoint) -> Sample {
            guard layer.isVisible else { return Sample() }
            let strength = Double(layer.opacity) * Double(layer.fillOpacity)
                * Double(LayerCoverage(layer).value(at: p, word: format == .cmyk16))
            return Sample(ink: source.ink * strength, alpha: source.alpha * strength)
        }
        func plate(_ layer: Layer, _ p: IntPoint) -> Sample {
            guard let pixel = layer.inkRaster?.sample(at: p) else { return Sample() }
            let a = Double(pixel.alpha) / maximum
            return weighted(layer, Sample(ink: SIMD4<Double>(pixel.ink) * (a / maximum), alpha: a), p)
        }

        let floor = randomLayer("Bottom clip without a base", doc.bounds, clipped: true)
        var base = masked(randomLayer("Base", IntRect(x: 249, y: 0, width: 13, height: size.height)))
        let top = masked(randomLayer("Clip", doc.bounds, clipped: true))
        let groupInk = randomLayer("Group ink", doc.bounds)
        var clippedGroup = Layer.group("Clipped group", children: [groupInk])
        clippedGroup.isClippingMask = true
        clippedGroup.opacity = 0.64
        var container = Layer.group("Container")
        container.opacity = 0.77
        for variant in 0..<4 {
            // Render into one cache while toggling clipping and changing the base's visibility.
            base.isVisible = variant != 2
            var first = top
            first.isClippingMask = variant != 1
            container.withChildren { $0 = [base, first, clippedGroup] }
            container.blendMode = variant == 3 ? .passThrough : .normal
            doc.layers = [floor, container]
            let image = context.readback(try canvas.render(doc, target: target, context: context, forCanvas: true))
            let panel = try compositor.displayPreview(doc, maxDimension: size.width).pixels
            for p in [IntPoint.zero, IntPoint(x: 255, y: 1), IntPoint(x: 256, y: 2)] {
                #expect(simd_abs(panel.pixel(p.x, p.y) - image.pixel(p.x, p.y)).max() < 0.001)
            }
            for y in 0..<size.height {
                let row = doc.mergedInkRow(at: IntPoint(x: 0, y: y), width: size.width)
                for x in 0..<size.width {
                    let p = IntPoint(x: x, y: y)
                    let b = plate(base, p)
                    let c = plate(first, p)
                    let g = weighted(clippedGroup, plate(groupInk, p), p)
                    // Mix clips in straight process color, then restore the base's exact coverage.
                    let bottom = first.isClippingMask ? b : c
                    var color = Sample(ink: bottom.alpha > 0 ? bottom.ink / bottom.alpha : .zero, alpha: 1)
                    if first.isClippingMask { color = c.over(color) }
                    color = g.over(color)
                    let chain = Sample(ink: color.ink * bottom.alpha, alpha: bottom.alpha)
                    let inside = first.isClippingMask ? chain : chain.over(b)
                    let expected = weighted(container, inside, p).over(plate(floor, p))
                    for actual in [row[x], doc.mergedInks(at: p)] {
                        #expect(abs(Double(actual.alpha) - expected.alpha) < 0.000002)
                        #expect(simd_abs(SIMD4<Double>(actual.ink) - expected.ink).max() < 0.000002)
                    }
                    let rgb = try conversion.linearRGB(expected.alpha > 0 ? expected.ink / expected.alpha : .zero)
                    let proof = SIMD4<Float>(SIMD4(rgb * expected.alpha, expected.alpha))
                    #expect(simd_abs(image.pixel(x, y) - proof).max() < 0.002)
                }
            }
        }
    }
}
