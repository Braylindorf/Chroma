import ChromaCore
import CoreGraphics
import Foundation
import PrismColorApple
import Testing

@Suite struct ICCConversionParityTests {
    private let sRGB = ColorProfile.sRGB.cgColorSpace

    @Test(arguments: CMYKFormat.allCases)
    func paperAndHiddenInk(format: CMYKFormat) throws {
        let generic = try CMYKProfile.generic()
        let rgb = try #require(sRGB.copyICCData()) as Data
        let display = try InkColorTransform(sourceICC: generic.bytes, destinationICC: rgb)
        #expect(display.route == .owned(.chroma))
        #expect(try display.convert([0, 0, 0, 0]) == [1, 1, 1])
        #expect(try generic.separating(.white, from: .sRGB, format: format) == .paper(format))

        // Exercise both packed document directions and profile conversion under zero coverage.
        let rect = IntRect(x: 0, y: 0, width: 2, height: 1)
        var doc = Document(size: rect.size, inkFormat: format, profile: generic, background: .paper(format))
        let id = try #require(doc.activeLayerID)
        let hidden = CMYKSample(ink: SIMD4(repeating: format.maximum / 2), alpha: 0)
        doc.updateLayer(id) { $0.withInks { $0.fill(IntRect(x: 1, y: 0, width: 1, height: 1), with: hidden) } }
        let converted = try doc.convertedFromInks(toRGBAt: format.depth)
        #expect(converted.activeLayer?.raster?.pixel(atDocument: .zero) == .one)
        let returned = try converted.convertedInks(profile: generic, format: format)
        #expect(returned.activeLayer?.inkRaster?.sample(at: .zero) == .paper(format))
        let other = try CMYKProfile(bytes: generic.bytes + Data(repeating: 0, count: 4), origin: .assigned)
        let result = try doc.convertedInks(profile: other, format: format)
        let sample = try #require(result.activeLayer?.inkRaster?.sample(at: IntPoint(x: 1, y: 0)))
        #expect(sample.alpha == 0 && sample.ink != .zero)
        #expect(doc.activeLayer?.inkRaster?.sample(at: IntPoint(x: 1, y: 0)) == hidden)
    }

    @Test func fixedGenericSeparations() throws {
        let generic = try CMYKProfile.generic()
        let rgb = try #require(sRGB.copyICCData()) as Data
        let current = try InkColorTransform(sourceICC: rgb, destinationICC: generic.bytes)
        let previous = try ColorConversion.make(from: current.conversion.source, to: current.conversion.destination,
                                                options: .init(blackPoint: .colorSyncOption))
        let patches: [(Float, [Float], [Float])] = [
            (1, [0.109133, 0.081788, 0, 0], [0, 0, 0, 0]),
            (0.5, [0.505577, 0.442817, 0.260288, 0.017914], [0.511698, 0.426297, 0.390746, 0.019701]),
            (0, [0.759045, 0.717220, 0.624125, 0.794430], [0.757270, 0.710330, 0.652033, 0.806096]),
        ]
        for (level, oldRecipe, newRecipe) in patches {
            let input = Array(repeating: level, count: 3)
            let before = try previous.convert(input)
            let after = try current.convert(input)
            print("Generic CMYK fixed patch \(level): \(before) → \(after)")
            #expect(zip(before, oldRecipe).allSatisfy { abs($0 - $1) < 0.0001 })
            #expect(zip(after, newRecipe).allSatisfy { abs($0 - $1) < 0.0001 })
        }
    }

    /// Fixed codes for a neutral ramp separated to Generic CMYK and a black-ink ramp shown in sRGB
    /// (relative colorimetric, black point compensation, no dither).
    @Test func genericRamps() throws {
        let press = try CMYKProfile.generic()
        try #require(press.appleProfile.digest == "0c8a584b288a306eac9e1d3f1e68bc1b64331c717ceb051420e6257f17b3509a")
        let separations: [UInt16] = [49627, 46551, 42731, 52825, 50801, 46573, 43499, 16572, 33537, 27932,
                                     25620, 1292, 14928, 11176, 9588, 0, 0, 0, 0, 0]
        let previews: [UInt16] = [65535, 65535, 65535, 48725, 49379, 49213, 34917, 35537, 35379,
                                  22168, 22750, 22602, 4674, 4674, 4674]
        let rgb = try #require(sRGB.copyICCData()) as Data
        let separate = try InkColorTransform(sourceICC: rgb, destinationICC: press.bytes)
        let preview = try InkColorTransform(sourceICC: press.bytes, destinationICC: rgb)
        #expect(separate.route == .owned(.chroma))
        #expect(preview.route == .owned(.chroma))
        let levels: [Float] = [0, 16384, 32768, 49151, 65535].map { Float($0) / 65535 }
        let inks = try separate.convert(levels.flatMap { [$0, $0, $0] })
        let colors = try preview.convert(levels.flatMap { [0, 0, 0, $0] })
        #expect(Array(inks.suffix(4)) == [0, 0, 0, 0])
        #expect(Array(colors.prefix(3)) == [1, 1, 1])
        func maximum(_ measured: [Float], _ expected: [UInt16]) -> Float {
            zip(measured, expected).map { abs($0 - Float($1) / 65535) }.max() ?? .infinity
        }
        #expect(maximum(inks, separations) <= 0.0085)
        #expect(maximum(colors, previews) <= 0.0008)
    }
}
