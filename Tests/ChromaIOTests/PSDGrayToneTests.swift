import AppKit
import ChromaCore
import CoreGraphics
import PrismColorCatalog
import Foundation
import PrismColorCore
import Testing
@testable import ChromaIO

extension PSDDepthTests {
    private func tags(_ bytes: Data) throws -> [Int: Data] {
        var input = ByteReader(bytes)
        try input.skip(26)
        try input.skip(input.u32())
        var resources = try input.section(input.u32())
        var tags: [Int: Data] = [:]
        while resources.remaining > 0 {
            try resources.skip(4)
            let id = try resources.u16()
            let name = Int(try resources.u8())
            try resources.skip(name + (name + 1) % 2)
            let count = try resources.u32()
            tags[id] = Data(try resources.bytes(count))
            try resources.skip(count % 2)
        }
        return tags
    }

    @Test(arguments: [8, 16, 32])
    func grayToneAndUntaggedFlag(depth: Int) throws {
        let gray = try [ToneCurve.identity, .gamma(1.8), .gamma(2.2), .sampled([0, 11000, 27000, 48000, 65535])].map {
            try ICCWriter.gray(white: .d65, curve: $0, description: "Test gray", copyright: "Chroma")
        }
        let sGray = try ICCWriter.gray(GrayEncoding(transfer: .sRGB), description: "sGray", copyright: "Chroma")
        var samples = Data()
        for sample: Float in [0.25, 0.5, 1] {
            if depth == 32 { samples.appendBE(sample.bitPattern) }
            else if depth == 16 { samples.appendBE(UInt16((sample * 65535).rounded())) }
            else { samples.append(UInt8((sample * 255).rounded())) }
        }
        let flag = try resource(1041, Data([1]))
        let entry = try #require(ProfileCatalog.entry(id: "gray.gain-20"))
        guard case .available(let gain, _) = CatalogResolver(files: []).resolve(entry).availability else {
            throw ColorError("Expected the 20% dot gain profile.")
        }
        let generic = try #require(NSColorSpace.genericGray.iccProfileData)
        let linear = try #require(CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
        func luminance(_ icc: ICCProfile, _ value: Float) throws -> CGFloat {
            let space = try #require(CGColorSpace(iccData: icc.bytes as CFData))
            let color = try #require(CGColor(colorSpace: space, components: [CGFloat(value), 1]))
            return try #require(color.converted(to: linear, intent: .relativeColorimetric, options: nil)?.components?[1])
        }
        for profile in gray + [sGray, gain, try ICCProfile(bytes: generic), WorkingColorProfile.genericGray().icc] {
            let input = try read(file(depth: depth, mode: 1, planes: [samples], resources: resource(1039, profile.bytes) + flag))
            #expect(input.canSaveInPlace)
            let native = try NativeDamageTests().reading(from: input.document) { _ in }
            let copy = try save(native)
            let resources = try tags(copy)
            let saved = try ICCProfile(bytes: #require(resources[1039]))
            #expect(saved.toneCurves["kTRC"] == profile.toneCurves["kTRC"])
            if depth < 32 { #expect(saved.bytes == profile.bytes) }
            #expect(resources[1041] == Data([1]))
            let reopened = try read(copy).document
            for x in 0..<3 {
                let point = IntPoint(x: x, y: 0)
                let expected = PSDChannels.sample(samples, at: x, depth: depth)
                let actual = try #require(reopened.activeLayer?.raster?.pixel(atDocument: point).x)
                #expect(actual == expected)
                #expect(try abs(luminance(profile, expected) - luminance(saved, actual)) < 0.0001)
            }
        }
        if depth == 32 {
            let broken = try read(file(depth: depth, mode: 1, planes: [samples], resources: resource(1039, Data([1]))))
            #expect(!broken.canSaveInPlace)
        }
        let untagged = try read(file(depth: depth, mode: 1, planes: [samples], resources: flag))
        let native = try NativeDamageTests().reading(from: untagged.document) { _ in }
        let resources = try tags(save(native))
        #expect(resources[1039] == nil)
        #expect(resources[1041] == Data([1]))
    }
}
