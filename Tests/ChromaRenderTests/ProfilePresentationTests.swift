import ChromaCore
@testable import ChromaRender
import CoreGraphics
import Foundation
import PrismColorApple
import PrismColorCatalog
import PrismColorCore
import Testing
import simd

@Suite(.serialized) struct ProfilePresentationTests {
    @Test func catalogRampsAndPatches() throws {
        for entry in ProfileCatalog.entries where [.rgb, .gray].contains(entry.colorModel) {
            guard case .available(let icc, _) = CatalogResolver(files: []).resolve(entry).availability else {
                print("Unavailable profile \(entry.id)")
                continue
            }
            try check(icc, label: entry.id)
        }
    }

    @Test func catalogAndSystemLayerTagDecisions() throws {
        let taggedCatalogIDs: Set<String> = ["rgb.1998", "rgb.display-p3", "rgb.image-p3", "rgb.srgb"]
        let entries = ProfileCatalog.entries.filter { [.rgb, .gray].contains($0.colorModel) }
        for entry in entries + entries.compactMap({ try? $0.linearVariant() }) {
            guard case .available(let icc, _) = CatalogResolver(files: []).resolve(entry).availability else { continue }
            let profile = try WorkingColorProfile(bytes: icc.bytes, origin: .assigned)
            #expect(profile.usesTaggedPresentation == taggedCatalogIDs.contains(entry.id), "\(entry.id)")
            #expect(profile.usesTaggedPresentation == TaggedPresentation.probe(
                profile.apple, namedSpace: profile.legacyName?.cgColorSpace).equivalent)
        }
        for name in ColorProfile.allCases {
            let profile = WorkingColorProfile.system(name)
            #expect(profile.usesTaggedPresentation)
            #expect(TaggedPresentation.probe(profile.apple, namedSpace: name.cgColorSpace).equivalent)
        }
    }

    @Test func syntheticMatrices() throws {
        let encoding = try RGBEncoding(red: .init(0.71, 0.29), green: .init(0.17, 0.79), blue: .init(0.13, 0.04),
                                       tone: GrayEncoding(transfer: .gamma(1)))
        for (label, trc) in [("curv22", ToneCurve.gamma(2.2)), ("curv18", .gamma(1.8)), ("linear", .identity)] {
            let icc = try ICCWriter.rgb(encoding, red: trc, green: trc, blue: trc, description: "sRGB", copyright: "")
            try check(icc, label: label)
        }
    }

    @Test func legacyLabLookup() throws {
        // A two-point v2 RGB -> Lab lut16. The red axis traverses black to paper;
        // white and neutral chroma use the legacy 0xff00 and 0x8000 PCS ordinates.
        func word(_ value: Int) -> Data {
            Data([24, 16, 8, 0].map { UInt8(truncatingIfNeeded: value >> $0) })
        }
        var lut = Data("mft2".utf8) + word(0) + Data([3, 3, 2, 0])
        for i in 0..<9 { lut += word(i.isMultiple(of: 4) ? 65536 : 0) }
        lut += Data([0, 2, 0, 2])
        let identity = Data([0, 0, 255, 255])
        for _ in 0..<3 { lut += identity }
        for corner in 0..<8 { lut += Data([corner < 4 ? 0 : 255, 0, 128, 0, 128, 0]) }
        for _ in 0..<3 { lut += identity }

        let base = WorkingColorProfile.adobeRGB.bytes
        func uint(_ offset: Int) -> Int { base[offset..<offset+4].reduce(0) { ($0 << 8) | Int($1) } }
        var tags = [("A2B0", lut)]
        for idx in 0..<uint(128) {
            let start = 132 + 12 * idx
            let name = String(decoding: base[start..<start+4], as: UTF8.self)
            if ["desc", "cprt", "wtpt"].contains(name) {
                let addr = uint(start+4), size = uint(start+8)
                tags.append((name, Data(base[addr..<addr+size])))
            }
        }
        var header = Data(base.prefix(128))
        header[12..<24] = Data("scnrRGB Lab ".utf8)
        header += word(tags.count)
        var payload = Data()
        for (name, tag) in tags {
            header += Data(name.utf8) + word(132 + tags.count * 12 + payload.count) + word(tag.count)
            payload += tag
            while !payload.count.isMultiple(of: 4) { payload.append(0) }
        }
        header += payload
        header[0..<4] = word(header.count)
        try check(ICCProfile(bytes: header), label: "v2 Lab LUT")
    }

    @Test func managedReadbacksAndIntegerTiles() throws {
        let entry = try #require(ProfileCatalog.entry(id: "gray.gain-20"))
        let profile = try WorkingColorProfile(bytes: entry.generatedProfile().bytes, origin: .assigned)
        let context = MetalContext.shared
        let presentation = try context.profileDisplays.resolve(profile, context: context)
        let reference = try #require(try ProfileDisplayKernel.preview(profile.apple).ownedReference())
        let size = IntSize(width: 4, height: 1)
        var source = PixelBuffer(size: size)
        for (x, alpha) in [Float(1), 0.5, 0.125, 0].enumerated() {
            source.setPixel(x, 0, SIMD4(0.03125 * alpha, 0.03125 * alpha, 0.03125 * alpha, alpha))
        }
        var doc = Document(size: size, workingProfile: profile, pixelFormat: .rgba16u,
                           layers: [Layer.pixels("UInt16", buffer: source, format: .rgba16u)])
        doc.colorMode = .grayscale
        let compositor = Compositor()
        let panel = try compositor.panelPreview(doc, maxDimension: 4)
        let texture = try context.makeTexture(source)
        let direct = try context.readback(presentation.converted(texture, context: context))
        let fallback = try context.makeTexture(width: 4, height: 1)
        try presentation.convertRows(texture, into: fallback)
        let cpu = context.readback(fallback)
        let linear = try reference.linearRGB([0.03125, 0, 0, 0])
        for x in 0..<4 {
            let a = Double(source.pixel(x, 0).w)
            let expected = SIMD4(linear * a, a)
            for buffer in [direct, panel.display, cpu] {
                #expect(simd_abs(SIMD4<Double>(buffer.pixel(x, 0)) - expected).max() < 0.00002)
            }
            #expect(abs(panel.encoded.pixel(x, 0).x - source.pixel(x, 0).x) < 0.00002)
        }
        let image = try #require(try context.thumbnailImage(source, profile: profile))
        #expect(image.colorSpace?.name == CGColorSpace.extendedLinearDisplayP3)
        let analysis = try compositor.foregroundAnalysisImage(doc, in: doc.bounds, maxDimension: 4)
        #expect(analysis.image.colorSpace?.name == CGColorSpace.sRGB)
        let frame = try #require(try CanvasPreparation(compositor: compositor).prepare(doc, dirty: nil, selection: nil,
                                                                                       pixelFormat: .rgba16Float))
        let viewport = Viewport(zoom: 1, center: CGPoint(x: 2, y: 0.5))
        let drawn = try drawCanvas(frame, viewport: viewport, viewSize: size.cgSize, drawableSize: size)
        #expect(abs(Double(drawn.pixel(0, 0).x) - linear.x) < 0.000002)
    }

    private func check(_ icc: ICCProfile, label: String) throws {
        let profile = try WorkingColorProfile(bytes: icc.bytes, origin: .assigned)
        let reference = try #require(try ProfileDisplayKernel.preview(profile.apple).ownedReference())
        let gray = icc.colorModel == .gray
        let size = IntSize(width: 256, height: 18)
        var source = PixelBuffer(size: size)
        for i in 0..<size.area {
            let code = Float(min(i, 4096)) / 4096
            var rgb = SIMD3(repeating: code)
            if i > 4096, !gray {
                let j = i - 4097
                rgb = SIMD3(Float(j % 8), Float(j / 8 % 8), Float(j / 64 % 8)) / 7
            }
            if label == "linear", i == size.area - 1 { rgb = [-0.25, 1.5, 0.3] }
            source.setPixel(i % size.width, i / size.width, SIMD4(rgb, 1))
        }
        let layer = Layer.pixels("Ramp", buffer: source, format: .rgba16f)
        var document = Document(size: size, workingProfile: profile, pixelFormat: .rgba16f, layers: [layer])
        if gray { document.colorMode = .grayscale }
        let frame = try #require(try CanvasPreparation(compositor: Compositor()).prepare(document, dirty: nil,
                                  selection: nil, pixelFormat: .rgba16Float))
        let tagged = profile.usesTaggedPresentation
        if ["rgb.srgb", "rgb.display-p3", "rgb.1998", "curv22", "rgb.image-p3"].contains(label) {
            #expect(tagged)
        }
        if gray || ["curv18", "rgb.prophoto", "rgb.bt709", "rgb.bt2020", "rgb.p3-d65-24", "rgb.p3-d65-26"].contains(label) {
            #expect(!tagged)
        }
        #expect((frame.displayKernel == nil) == tagged)
        #expect(frame.displaysLinearP3 == !tagged)
        let viewport = Viewport(zoom: 1, center: CGPoint(x: size.width/2, y: size.height/2))
        let displayed = try drawCanvas(frame, viewport: viewport, viewSize: size.cgSize, drawableSize: size)
        let p3 = try #require(CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3))
        let weights = SIMD3(0.22897456, 0.69173852, 0.07928692)
        var old = 0.0, oldDark = 0.0, peak = 0.0, dark = 0.0, worstRounding = 0.0
        var extended = false, deltaE = 0.0
        for i in 0..<size.area {
            let x = i % size.width, y = i / size.width
            let input = SIMD4<Double>(source.pixel(x, y))
            let expected = try reference.linearRGB(input)
            let cg = try #require(CGColor(colorSpace: document.colorSpace, components: [input.x, input.y, input.z, 1]))
            let components = try #require(cg.converted(to: p3, intent: .relativeColorimetric, options: nil)?.components)
            let previous = SIMD3<Double>(components[0], components[1], components[2])
            let raw = SIMD4<Double>(displayed.pixel(x, y))
            if tagged { #expect(raw == input) }
            let actual = tagged ? previous : SIMD3(raw.x, raw.y, raw.z)
            func error(_ measured: SIMD3<Double>) -> Double {
                gray ? abs(simd_dot(measured - expected, weights)) : simd_abs(measured - expected).max()
            }
            deltaE = max(deltaE, CIEDE2000.distance(CIEDE2000.lab(linearP3: actual), CIEDE2000.lab(linearP3: expected)))
            old = max(old, error(previous))
            peak = max(peak, error(actual))
            if i <= 128 {
                oldDark = max(oldDark, error(previous))
                dark = max(dark, error(actual))
            }
            extended = extended || actual.min() < -0.01 || actual.max() > 1.01
            for c in 0..<3 {
                worstRounding = max(worstRounding, abs(actual[c] - expected[c]) - Double(Float16(expected[c]).ulp))
            }
        }
        print("ICC display \(label) tagged=\(tagged) ColorSync=\(old)/\(oldDark) canvas=\(peak)/\(dark) dE=\(deltaE) beyondULP=\(worstRounding)")
        // RGBA16F stores may round toward zero. A single local ULP plus Float shader error
        // covers wide-gamut values above one as well as much smaller shadow ordinates.
        if !tagged { #expect(worstRounding < 0.000004) }
        else { #expect(peak < 0.00025) }
        #expect(deltaE <= 0.12)
        #expect(dark <= 0.000025)
        if label == "rgb.prophoto" || label == "linear" { #expect(extended) }
    }
}
