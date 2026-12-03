import ChromaCore
import CoreGraphics
import PrismColorApple
import PrismColorCore
import Testing

@Test func labGamutWarningComparison() throws {
    let press = try CMYKProfile.generic()
    let srgb = WorkingColorProfile.sRGB
    let separation = try InkColorTransform(sourceICC: srgb.bytes, destinationProfile: press)
    let oldProof = try InkColorTransform(sourceProfile: press, destinationICC: srgb.bytes)
    let reference = try oldProof.ownedReference()
    let owned = try #require(reference)
    let cgLab = try #require(CGColorSpace(name: CGColorSpace.genericLab))
    let extended = try #require(CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
    let options = InkConversionSettings(compensateBlack: false).options()
    let rgbLab = try LabConversion(profile: srgb.apple, direction: .deviceToLab, options: options)
    let inkLab = try LabConversion(profile: press.appleProfile, direction: .deviceToLab, options: options)
    func oldLab(_ rgb: SIMD4<Double>, in space: CGColorSpace) throws -> Lab {
        let color = try #require(CGColor(colorSpace: space, components: [rgb.x, rgb.y, rgb.z, 1]))
        let samples = try #require(color.converted(to: cgLab, intent: .relativeColorimetric, options: nil)?.components)
        return Lab(samples[0], samples[1], samples[2])
    }
    var changed = 0, changed2000 = 0, total = 0
    var maxDifference = 0.0
    for format in CMYKFormat.allCases {
        for r in 0...8 {
            for g in 0...8 {
                for b in 0...8 {
                    let rgb = RGBA(r: Float(r) / 8, g: Float(g) / 8, b: Float(b) / 8)
                    let inks = try separation.convert([rgb.r, rgb.g, rgb.b])
                    let codes = SIMD4<UInt16>((0..<4).map { UInt16((clamp(inks[$0], 0, 1) * Float(format.maximum)).rounded()) })
                    let sample = CMYKSample(ink: codes, alpha: format.maximum)
                    let input = SIMD4<Double>(rgb.simd), proof = SIMD4<Double>(codes) / Double(format.maximum)
                    let old = try Colorimetry.deltaE76(oldLab(input, in: srgb.cgColorSpace), oldLab(SIMD4(owned.linearRGB(proof), 0), in: extended))
                    let a = try rgbLab.convert(input), p = try inkLab.convert(proof)
                    let first = Lab(a.x, a.y, a.z), second = Lab(p.x, p.y, p.z)
                    let actual = try press.gamutDistance(rgb, separated: sample, format: format)
                    #expect(abs(actual - Colorimetry.deltaE76(first, second)) < 1e-9)
                    if (actual > 2) != (old > 2) { changed += 1 }
                    if (Colorimetry.deltaE2000(first, second) > 2) != (old > 2) { changed2000 += 1 }
                    maxDifference = max(maxDifference, abs(actual - old))
                    total += 1
                }
            }
        }
    }
    print("Gamut warning across \(total) patches at ΔE > 2: ΔE76 changed \(changed), ΔE00 changed \(changed2000), max ΔE76 shift \(maxDifference)")
}
