import ChromaCore
@testable import ChromaTestSupport
@testable import ChromaUI
import Testing

@MainActor @Suite struct Exact16FlattenTests {
    @Test(arguments: [ColorMode.rgb, .lab], [PixelFormat.rgba16u, .rgba16f])
    func flattenKeepsFloat32ThroughGroupClippingMaskAdjustmentAndShadow(mode: ColorMode, format: PixelFormat) throws {
        let size = IntSize(width: 14, height: 9)
        let point = IntPoint(x: 7, y: 4)
        let rect = IntRect(origin: point, size: IntSize(width: 1, height: 1))
        let coord = TileCoord(x: 0, y: 0)
        let bottomWord = SIMD4<UInt16>(51427, 31799, 23017, 27251)
        let baseWord = SIMD4<UInt16>(31893, 45161, 62517, 41357)
        let clipWord = SIMD4<UInt16>(56593, 29881, 20821, 53329)
        func layer(_ name: String, _ value: SIMD4<UInt16>) -> Layer {
            var raster = RasterContent(format: .rgba16u)
            raster.editExact16(in: rect) { _, _ in value }
            return Layer(name: name, content: .pixels(raster))
        }
        let bottom = layer("Below", bottomWord)
        var base = layer("Clipping base", baseWord)
        var style = LayerStyle()
        var shadow = DropShadowEffect()
        shadow.distance = 0
        shadow.size = 0
        shadow.color = RGBA(r: 0.19273, g: 0.60339, b: 0.74837, a: 0.81233)
        shadow.opacity = 0.73171
        shadow.blendMode = .normal
        shadow.layerKnocksOut = false
        style.dropShadow = shadow
        base.style = style
        var clip = layer("Clipped", clipWord)
        clip.isClippingMask = true
        clip.opacity = 0.81211
        var group = Layer.group("Isolated", children: [base, clip])
        group.blendMode = .normal
        group.opacity = 0.85391
        let maskCode: UInt16 = 38219
        var mask = LayerMask(size: .zero, origin: point)
        mask.setWordBuffer(GrayMask16(size: rect.size, data: [maskCode]))
        group.mask = mask
        var invert = Layer(name: "Invert", content: .adjustment(.invert))
        invert.opacity = 0.62381
        var document = Document(size: size, pixelFormat: format, layers: [bottom, group, invert])
        document.colorMode = mode
        let defaults = TestDefaults.make(#function)
        let session = EditorSession(document: document, name: "Flatten", app: AppModel(swatchDefaults: defaults), viewDefaults: defaults)

        func straight(_ words: SIMD4<UInt16>) -> SIMD4<Double> {
            SIMD4<Double>(words) / 65535
        }
        func associate(_ straight: SIMD4<Double>, _ alpha: Double) -> SIMD4<Double> {
            SIMD4(straight.x * alpha, straight.y * alpha, straight.z * alpha, alpha)
        }
        func over(_ front: SIMD4<Double>, _ back: SIMD4<Double>) -> SIMD4<Double> {
            front + back * (1 - front.w)
        }
        let baseSample = straight(baseWord)
        let clipSample = straight(clipWord)
        let clipCoverage = clipSample.w * Double(clip.opacity)
        let localColor = clipSample * clipCoverage + baseSample * (1 - clipCoverage)
        let shadowColor = SIMD4<Double>(shadow.color.simd)
        let shade = associate(shadowColor, shadowColor.w * Double(shadow.opacity) * baseSample.w)
        let styled = over(associate(localColor, baseSample.w), shade)
        let isolated = styled * (Double(maskCode) / 65535 * Double(group.opacity))
        let backdrop = straight(bottomWord)
        let composite = over(isolated, associate(backdrop, backdrop.w))
        let transformed = SIMD4(composite.w - composite.x, composite.w - composite.y, composite.w - composite.z, composite.w)
        let adjusted = composite + (transformed - composite) * Double(invert.opacity)

        #expect(session.availability.flatten == nil)
        session.flattenImage()
        #expect(session.document.layers.count == 1)
        let raster = try #require(session.document.activeLayer?.raster)
        let words = try #require(raster.exact16Pixel(at: point))
        for channel in 0..<3 {
            let expected = (adjusted[channel] + 1 - adjusted.w) * 65535
            #expect(abs(Int(words[channel]) - Int(expected.rounded())) <= 1)
        }
        #expect(words.w == .max)
        #expect(raster.exact16Pixel(at: .zero) == SIMD4<UInt16>(repeating: .max))
        session.undo()
        let restored = try #require(session.document.layer(base.id)?.raster?.surface.tiles[coord])
        let original = try #require(base.raster?.surface.tiles[coord])
        #expect(restored.storage === original.storage && restored.version == original.version)
    }
}
