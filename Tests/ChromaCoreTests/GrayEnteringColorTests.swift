import ChromaCore
import PrismColorApple
import PrismColorCatalog
import PrismColorCore
import Testing

struct GrayEnteringColorTests {
    // Reference ink values for sRGB colors, relative colorimetric, black point compensation on.
    private static let samples: [(Float, Float, Float)] = [
        (128, 128, 128), (64, 64, 64), (200, 200, 200), (200, 50, 50),
        (50, 200, 50), (50, 50, 200), (255, 255, 0), (0, 255, 255),
        (255, 0, 255), (30, 60, 90), (255, 255, 255), (0, 0, 0),
    ]
    private static let inkPercent: [String: [Float]] = [
        "gray.gamma22": [50.200, 74.100, 22.090, 57.380, 32.370, 71.150, 2.800, 10.810, 43.660, 76.480, 0, 100],
        "gray.gain-20": [58.630, 81.920, 27.100, 66.030, 39.050, 79.280, 3.540, 13.490, 51.640, 84.000, 0, 100],
        "gray.gamma18": [57.320, 80.790, 26.280, 64.710, 37.980, 78.090, 3.410, 13.040, 50.380, 82.920, 0, 100],
        "gray.gain-30": [48.330, 72.180, 21.050, 55.410, 30.960, 69.190, 2.660, 10.270, 41.930, 74.610, 0, 100],
        "gray.srgb": [49.800, 74.900, 21.570, 57.210, 31.780, 71.730, 2.710, 10.500, 43.140, 77.490, 0, 100],
    ]

    @Test(arguments: ["gray.gamma22", "gray.gain-20", "gray.gamma18", "gray.gain-30", "gray.srgb"])
    func enteringSRGBMatchesReferenceInks(_ id: String) throws {
        let entry = try #require(ProfileCatalog.entry(id: id))
        guard case .available(let icc, _) = CatalogResolver(files: []).resolve(entry).availability else {
            Issue.record("Missing catalog profile \(id)")
            return
        }
        let profile = try WorkingColorProfile(bytes: icc.bytes, origin: .assigned)
        let gray = try #require(profile.graySpace)
        let engine = try ColorConversion.make(from: WorkingColorProfile.sRGB.apple, to: profile.apple,
                                             options: .init(intent: .relativeColorimetric, blackPoint: .iso18619,
                                                            policy: .chroma))
        var worst: Float = 0
        let references = try #require(Self.inkPercent[id])
        for ((r, g, b), expected) in zip(Self.samples, references) {
            let picked = RGBA(r: r / 255, g: g / 255, b: b / 255, a: 0.42)
            let code = gray.chromeColor(picked)
            let ink = 100 * (1 - code.r)
            let converted = try engine.convert([picked.r, picked.g, picked.b])[0]
            worst = max(worst, abs(ink - expected))
            #expect(abs(code.r - converted) < 0.000001)
            #expect(abs(ink - expected) <= 0.30, "\(id), RGB \(r)/\(g)/\(b), ink \(ink)%")
            #expect(code == RGBA(white: code.r, a: picked.a))
            #expect(gray.constrain(code) == code)
        }
        print("\(id) maximum ink error: \(worst) percentage points")
    }

    @Test func rgbConversionUsesItsSourceProfileAndKeepsTheResultAsGrayCodes() throws {
        let entry = try #require(ProfileCatalog.entry(id: "gray.gain-20"))
        guard case .available(let icc, _) = CatalogResolver(files: []).resolve(entry).availability else {
            Issue.record("Missing Dot Gain 20%")
            return
        }
        let profile = try WorkingColorProfile(bytes: icc.bytes, origin: .assigned)
        let color = RGBA(r: 0.8, g: 0.2, b: 0.2, a: 0.75)
        let fill = Layer(name: "Adobe RGB fill", content: .solidColor(color))
        let source = Document(size: IntSize(width: 1, height: 1), workingProfile: .adobeRGB, layers: [fill])
        let gray = try source.convertingGrayMode(to: .grayscale, depth: .eight, profile: profile)
        guard case .solidColor(let converted) = gray.layers.first?.content else {
            Issue.record("Conversion lost its fill")
            return
        }
        let transform = try ColorConversion.make(from: source.colorProfile.apple, to: profile.apple,
                                                options: .init(intent: .relativeColorimetric, blackPoint: .iso18619,
                                                               policy: .chroma))
        let result = try transform.convert([color.r, color.g, color.b])
        let expected = try #require(result.first)
        #expect(converted == RGBA(white: expected, a: color.a))
        #expect(gray.constrainColor(converted) == converted)
        #expect(gray.grayCodeFromInterface(color) != converted)
    }

    @Test(arguments: [ColorMode.rgb, .cmyk, .lab, .bitmap, .grayscale])
    func legacyAndOtherModesKeepTheirColorProjection(_ mode: ColorMode) {
        let depth = mode == .grayscale ? BitDepth.thirtyTwo : mode.defaultDepth
        var document = Document(size: IntSize(width: 1, height: 1), workingProfile: .adobeRGB,
                                pixelFormat: mode.pixelFormat(for: depth), background: nil)
        document.colorMode = mode
        document.bitDepth = depth
        for picked in [RGBA(r: 0.91, g: 0.13, b: 0.47, a: 0.42), RGBA(white: 0.5)] {
            let projected = mode.constrained(picked, in: document.colorSpace)
            #expect(document.constrainColor(picked) == projected)
            #expect(document.constrainInterfaceColor(picked) == projected)
            #expect(document.grayCodeFromInterface(picked) == picked)
        }
    }
}
