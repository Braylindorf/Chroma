import AppKit
import ChromaCore
@testable import ChromaRender
@testable import ChromaUI
import Foundation
import PrismColorCatalog
import PrismColorCore
import SwiftUI
import Testing
import simd

/// Chips, wells and pickers show a document color the way that document's canvas shows the same numbers.
@MainActor @Suite(.serialized) struct InterfaceColorCanvasTests {
    private static let linearP3 = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!

    /// Every catalog RGB and gray working space and each generated entry's linear-light variant.
    private func catalogProfiles() throws -> [(id: String, profile: WorkingColorProfile)] {
        let resolver = CatalogResolver(files: [])
        var result: [(String, WorkingColorProfile)] = []
        for base in ProfileCatalog.entries where [.rgb, .gray].contains(base.colorModel) {
            for entry in [base] + [try? base.linearVariant()].compactMap({ $0 }) {
                guard case .available(let icc, _) = resolver.resolve(entry).availability else { continue }
                result.append((entry.id, try WorkingColorProfile(bytes: icc.bytes, origin: .assigned)))
            }
        }
        return result
    }

    private func linear(_ color: CGColor) throws -> SIMD3<Double> {
        let c = try #require(color.converted(to: Self.linearP3, intent: .relativeColorimetric, options: nil)?.components)
        return SIMD3(Double(c[0]), Double(c[1]), Double(c[2]))
    }

    /// The canvas's presentation of `numbers`: each color fills a 4×4 block of a layer, the panel preview runs the
    /// canvas's display path, and the presented pixel is read in the space the canvas presents it in.
    private func canvas(_ numbers: [RGBA], profile: WorkingColorProfile, gray: Bool) throws -> [SIMD3<Double>] {
        let size = IntSize(width: numbers.count * 4, height: 4)
        var pixels = PixelBuffer(size: size)
        for (i, c) in numbers.enumerated() {
            for y in 0..<4 { for x in 0..<4 { pixels.setPixel(i * 4 + x, y, c.premultiplied) } }
        }
        var doc = Document(size: size, workingProfile: profile, pixelFormat: .rgba16f,
                           layers: [Layer.pixels("Colors", buffer: pixels, format: .rgba16f)])
        if gray { doc.colorMode = .grayscale }
        let display = try Compositor().panelPreview(doc, maxDimension: size.width).display
        #expect(display.width == size.width)
        return try numbers.indices.map { i in
            let p = RGBA(premultiplied: display.pixel(i * 4 + 2, 2))
            return try linear(try #require(CGColor(colorSpace: doc.presentationColorSpace,
                                                   components: [CGFloat(p.r), CGFloat(p.g), CGFloat(p.b), 1])))
        }
    }

    /// The canvas check's own allowance: the presented RGBA16F rounding plus Float shader error.
    private func expectClose(_ chip: SIMD3<Double>, _ canvas: SIMD3<Double>, _ label: String) {
        for c in 0..<3 {
            let allowed = Double(Float16(canvas[c]).ulp) + 0.000004
            #expect(abs(chip[c] - canvas[c]) <= allowed, "\(label) channel \(c): chip \(chip) canvas \(canvas)")
        }
    }

    /// Colors with Float16-exact components, so the layer holds exactly the numbers the chip is given.
    private func samples(gray: Bool) -> [RGBA] {
        let ramp = stride(from: 0, through: 64, by: 4).map { RGBA(white: Float($0) / 64) }
        if gray { return ramp }
        return ramp + [
            RGBA(r: 1, g: 0, b: 0), RGBA(r: 0, g: 1, b: 0), RGBA(r: 0, g: 0, b: 1),
            RGBA(r: 0.75, g: 0.25, b: 0.125), RGBA(r: 0.125, g: 0.5, b: 0.875), RGBA(r: 1, g: 0.875, b: 0.0625),
        ]
    }

    @Test func chipsMatchTheCanvasForEveryCatalogWorkingSpace() throws {
        var tagged = 0, converted = 0, grays = 0
        for (id, profile) in try catalogProfiles() {
            let gray = profile.graySpace != nil
            let numbers = samples(gray: gray)
            let presented = try canvas(numbers, profile: profile, gray: gray)
            let colors: InterfaceColors = gray ? .grayStored(profile) : .working(profile)
            for (n, expected) in zip(numbers, presented) {
                expectClose(try linear(colors.previewCGColor(n)), expected, "\(id) \(n)")
            }
            if gray { grays += 1 } else if profile.usesTaggedPresentation { tagged += 1 } else { converted += 1 }
        }
        print("Interface colors match the canvas: \(tagged) tagged, \(converted) converted RGB, \(grays) gray spaces")
        #expect(tagged > 0 && converted > 0 && grays > 0)
    }

    @Test func namedSpacesIncludingProPhotoLinearAndGray() throws {
        let profiles = Dictionary(try catalogProfiles().map { ($0.id, $0.profile) }, uniquingKeysWith: { a, _ in a })
        let required = ["rgb.srgb", "rgb.1998", "rgb.display-p3", "rgb.prophoto", "gray.gain-20"]
        for id in required { #expect(profiles[id] != nil, "Missing \(id)") }
        #expect(profiles.keys.contains { $0.hasPrefix("rgb.") && $0.contains("linear") }, "No linear RGB space")
        #expect(profiles["rgb.prophoto"]?.usesTaggedPresentation == false)
        #expect(profiles["rgb.1998"]?.usesTaggedPresentation == true)
        // Gray Gamma 2.2 is macOS's own gray space: present it too.
        let gamma22 = WorkingColorProfile.genericGray()
        let numbers = samples(gray: true)
        for (n, expected) in zip(numbers, try canvas(numbers, profile: gamma22, gray: true)) {
            expectClose(try linear(InterfaceColors.grayStored(gamma22).previewCGColor(n)), expected, "Gray Gamma 2.2 \(n)")
        }
    }

    @Test func grayscaleColorsBecomeTheCodesTheDocumentPaints() throws {
        let entry = try #require(ProfileCatalog.entry(id: "gray.gain-20"))
        guard case .available(let icc, _) = CatalogResolver(files: []).resolve(entry).availability else {
            throw ColorError("Expected catalog grayscale profile")
        }
        let dotGain = try WorkingColorProfile(bytes: icc.bytes, origin: .assigned)
        var doc = Document(size: IntSize(width: 2, height: 2), workingProfile: dotGain)
        doc.colorMode = .grayscale
        let interface = DocumentProfileFacts(doc).interface
        #expect(interface == .gray(dotGain))
        #expect(interface.stored == .grayStored(dotGain))
        let colors = [RGBA(r: 0.9, g: 0.2, b: 0.1), RGBA(r: 0.1, g: 0.6, b: 0.9), RGBA(white: 0.5)]
        for c in colors {
            #expect(interface.documentNumbers(c) == doc.constrainInterfaceColor(c))
            let code = interface.grayCode(c)
            #expect(interface.stored.documentNumbers(code) == code)
            #expect(interface.stored.entering.documentNumbers(c) == code)
            #expect(doc.constrainColor(code) == code)
        }
        // The displayed gray of those codes is the canvas's (Float16 codes so the layer holds them exactly).
        let codes = colors.map(interface.documentNumbers)
            .map { RGBA(white: Float(Float16($0.r))) }
        for (code, expected) in zip(codes, try canvas(codes, profile: dotGain, gray: true)) {
            expectClose(try linear(interface.stored.previewCGColor(code)), expected, "dot gain \(code)")
        }
        // Lab, Bitmap and 32-bit Grayscale project the numbers as the document does.
        for (mode, depth) in [(ColorMode.bitmap, BitDepth.one), (.grayscale, .thirtyTwo), (.lab, .eight)] {
            var projected = Document(size: IntSize(width: 2, height: 2), workingProfile: .adobeRGB)
            projected.colorMode = mode
            projected.bitDepth = depth
            let facts = DocumentProfileFacts(projected).interface
            #expect(facts == .projected(.adobeRGB, mode))
            for c in colors { #expect(facts.documentNumbers(c) == projected.constrainColor(c)) }
        }
    }

    @Test func wideGamutColorsAreNotShownAsSRGB() throws {
        let green = RGBA(r: 0, g: 1, b: 0)
        let adobe = try linear(InterfaceColors.working(.adobeRGB).previewCGColor(green))
        let srgb = try linear(green.cgColor(in: ColorProfile.sRGB.cgColorSpace))
        #expect(simd_abs(adobe - srgb).max() > 0.05)
        // Beyond Display P3 too: ProPhoto green is presented with extended (negative) components.
        let entry = try #require(ProfileCatalog.entry(id: "rgb.prophoto"))
        guard case .available(let icc, _) = CatalogResolver(files: []).resolve(entry).availability else {
            throw ColorError("Expected ProPhoto")
        }
        let prophoto = try WorkingColorProfile(bytes: icc.bytes, origin: .assigned)
        let shown = try linear(InterfaceColors.working(prophoto).previewCGColor(green))
        let expected = try canvas([green], profile: prophoto, gray: false)[0]
        expectClose(shown, expected, "ProPhoto green")
        #expect(shown.min() < -0.01)
    }

    @Test func sRGBDocumentsPaintExactlyAsBefore() throws {
        let env = EnvironmentValues()
        let doc = Document(size: IntSize(width: 2, height: 2), workingProfile: .sRGB)
        let facts = DocumentProfileFacts(doc).interface
        #expect(facts == .working(.sRGB) && facts.isSRGB && facts.stored.isSRGB)
        for c in [RGBA(r: 0.2, g: 0.7, b: 0.4), RGBA(r: 1, g: 0, b: 0, a: 0.5), .white, .black] {
            // Wells, chips and options-bar chips drew `swiftUIColor`; the Color panel chips drew the tagged CGColor.
            #expect(facts.preview(c) == c.swiftUIColor)
            #expect(InterfaceColors.sRGB.preview(c) == c.swiftUIColor)
            let before = Color(cgColor: c.cgColor(in: ColorProfile.sRGB.cgColorSpace)).resolve(in: env)
            let now = facts.preview(c).resolve(in: env)
            #expect(abs(before.linearRed - now.linearRed) < 1e-6 && abs(before.linearGreen - now.linearGreen) < 1e-6
                    && abs(before.linearBlue - now.linearBlue) < 1e-6 && abs(before.opacity - now.opacity) < 1e-6)
            #expect(facts.previewCGColor(c).components == c.cgColor(in: ColorProfile.sRGB.cgColorSpace).components)
        }
        // The picker keeps SwiftUI's own sRGB gradients, and patterns keep their sRGB-tagged bytes.
        #expect(PickerImages.square(facts, hue: 120) == nil)
        #expect(PickerImages.hueStrip(facts) == nil)
        let pattern = try #require(ChromaCore.Pattern.builtInPresets.first)
        let image = try #require(PatternPresetStore.preview(pattern, side: 96, colors: facts.stored))
        #expect(image.colorSpace?.name == CGColorSpace.sRGB && image.bitsPerComponent == 8)
    }

    /// Reads one pixel of a half-float picker image as linear Display P3.
    private func pixel(_ image: CGImage, _ x: Int, _ y: Int) throws -> SIMD3<Double> {
        let data = try #require(image.dataProvider?.data as Data?)
        #expect(image.bitsPerComponent == 16)
        let v = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: y * image.bytesPerRow + x * 8, as: SIMD4<Float16>.self) }
        let a = Float(v.w)
        let space = try #require(image.colorSpace)
        return try linear(try #require(CGColor(colorSpace: space, components: [CGFloat(Float(v.x) / a), CGFloat(Float(v.y) / a),
                                                                                CGFloat(Float(v.z) / a), 1])))
    }

    @Test func pickerSquareAndHueStripAgreeWithTheChips() throws {
        let entries = ["rgb.prophoto", "rgb.1998", "gray.gain-20"]
        for id in entries {
            let entry = try #require(ProfileCatalog.entry(id: id))
            guard case .available(let icc, _) = CatalogResolver(files: []).resolve(entry).availability else { continue }
            let profile = try WorkingColorProfile(bytes: icc.bytes, origin: .assigned)
            let colors: InterfaceColors = profile.graySpace == nil ? .working(profile) : .gray(profile)
            let hue = 200.0
            let square = try #require(PickerImages.square(colors, hue: hue))
            let n = PickerImages.side
            #expect(square.width == n && square.height == n)
            for (x, y) in [(0, 0), (n - 1, 0), (n / 2, n / 3), (n - 1, n - 1), (3, n - 2)] {
                var value = HSBA(h: hue, s: (Double(x) + 0.5) / Double(n), b: 1 - (Double(y) + 0.5) / Double(n)).rgba
                // A tagged image holds the numbers themselves, as half floats.
                if colors.taggedSpace != nil { value = RGBA(SIMD4<Float>(SIMD4<Float16>(value.simd))) }
                let chip = try linear(colors.previewCGColor(value))
                let shown = try pixel(square, x, y)
                for c in 0..<3 {
                    #expect(abs(chip[c] - shown[c]) <= Double(Float16(chip[c]).ulp) + 0.00001, "\(id) square \(x),\(y)")
                }
            }
            let strip = try #require(PickerImages.hueStrip(colors))
            let k = PickerImages.hueSamples
            for i in [0, k / 3, k - 1] {
                var value = HSBA(h: (Double(i) + 0.5) / Double(k) * 360, s: 1, b: 1).rgba
                if colors.taggedSpace != nil { value = RGBA(SIMD4<Float>(SIMD4<Float16>(value.simd))) }
                let chip = try linear(colors.previewCGColor(value))
                let shown = try pixel(strip, i, 0)
                for c in 0..<3 { #expect(abs(chip[c] - shown[c]) <= Double(Float16(chip[c]).ulp) + 0.00001, "\(id) hue \(i)") }
            }
        }
    }

    /// An RGB profile whose red curve is a zero exponent: ColorSync accepts it, the display conversion throws.
    private func brokenProfile() throws -> WorkingColorProfile {
        var bytes = WorkingColorProfile.adobeRGB.bytes
        func uint(_ o: Int) -> Int { bytes[o..<o + 4].reduce(0) { ($0 << 8) | Int($1) } }
        for i in 0..<uint(128) where String(decoding: bytes[132 + 12 * i..<136 + 12 * i], as: UTF8.self) == "rTRC" {
            let offset = uint(132 + 12 * i + 4)
            bytes[offset + 11] = 1
            bytes[offset + 12] = 0
            bytes[offset + 13] = 0
        }
        return try WorkingColorProfile(bytes: bytes, origin: .assigned)
    }

    @Test func engineFailureFallsBackVisiblyAndIsRecordedOnce() throws {
        let profile = try brokenProfile()
        #expect(throws: (any Error).self) { try profile.displayColor(RGBA(white: 0.5)) }
        let colors = InterfaceColors.working(profile)
        #expect(!InterfaceColors.failedProfiles.contains(profile.digest))
        let shown = colors.previewCGColor(RGBA(r: 0.25, g: 0.5, b: 0.75))
        // Still usable: the numbers tagged with the profile's own RGB space.
        #expect(shown.colorSpace?.model == .rgb && shown.components?.prefix(3).map { Float($0) } == [0.25, 0.5, 0.75])
        #expect(InterfaceColors.failedProfiles.contains(profile.digest))
        let before = InterfaceColors.failedProfiles.count
        _ = colors.previewCGColor(.white)
        #expect(colors.previewImage([.white, .black], width: 2, height: 1) != nil)
        #expect(PickerImages.square(colors, hue: 10) != nil)
        #expect(InterfaceColors.failedProfiles.count == before)
    }
}
