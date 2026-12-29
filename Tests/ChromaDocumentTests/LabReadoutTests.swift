import ChromaCore
@testable import ChromaUI
import Foundation
import PrismColorApple
import PrismColorCore
import Testing

@MainActor @Suite struct LabReadoutTests {
    nonisolated private static let labTIFF = (ProcessInfo.processInfo.environment["CHROMA_PSD_CORPUS"]
        .map { URL(fileURLWithPath: $0).deletingLastPathComponent().appendingPathComponent("psd-lab") }
        ?? URL(fileURLWithPath: "Local/psd-lab")).appendingPathComponent("lab16.tif")

    @Test(.enabled(if: FileManager.default.fileExists(atPath: labTIFF.path), "Local Lab fixture is unavailable"))
    func openUsesColorSettingsCarrierBeforeDecode() throws {
        let domain = "ChromaLabTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let settings = ColorSettings(defaults: defaults)
        settings.setProfileID("rgb.prophoto", for: .rgb)
        settings.compensateBlack = false
        let app = AppModel()
        app.profileLibrary = ProfileLibrary(settings: settings, files: [])
        let session = try app.open(Self.labTIFF)
        let document = session.document
        let assumed = try #require(app.assumedProfiles.workingRGB(depth: .sixteen))
        #expect(document.colorMode == .lab && document.colorProfile == assumed)
        let words = try #require(document.activeLayer?.raster?.exact16Pixel(at: .init(x: 6, y: 0)))
        let conversion = try LabConversion(profile: assumed.apple, direction: .labToDevice,
                                           options: settings.conversion.options())
        let lab = LabEncoding.tiffCIELab.decode(SIMD3<UInt16>(49151, 57856, 5120))
        let expected = try conversion.convert(SIMD4(lab, 0))
        for i in 0..<3 {
            #expect(abs(Double(words[i]) - (clamp(expected[i], 0, 1) * 65535).rounded()) <= 1)
        }
    }

    private func samples() throws -> [(Document, SIMD4<Double>)] {
        let size = IntSize(width: 1, height: 1)
        let color = RGBA(r: 0.24, g: 0.48, b: 0.72)
        var samples: [(Document, SIMD4<Double>)] = []
        for mode in [ColorMode.rgb, .grayscale, .lab] {
            for depth in mode.supportedDepths {
                let profile: WorkingColorProfile = mode == .grayscale && depth != .thirtyTwo ? .genericGray() : .sRGB
                let pixel = mode == .grayscale ? RGBA(r: color.r, g: color.r, b: color.r) : color
                var document = Document(size: size, workingProfile: profile, pixelFormat: depth.pixelFormat, background: pixel)
                document.colorMode = mode
                let raster = try #require(document.activeLayer?.raster)
                let codes = raster.exact16Pixel(at: .zero).map { SIMD4<Double>($0) / 65535 }
                    ?? SIMD4<Double>(RGBA(premultiplied: raster.pixel(atDocument: .zero)).simd)
                samples.append((document, codes))
            }
        }
        for format in CMYKFormat.allCases {
            let ink = CMYKSample(ink: SIMD4(format.maximum / 4, format.maximum / 2, format.maximum / 3, 9),
                                  alpha: format.maximum)
            let document = Document(size: size, inkFormat: format, profile: try .generic(), background: ink)
            samples.append((document, SIMD4<Double>(ink.ink) / Double(format.maximum)))
        }
        return samples
    }

    @Test func readoutsUseNativeSamples() throws {
        for (document, sample) in try samples() {
            let profile = document.cmykProfile?.appleProfile ?? document.colorProfile.apple
            let conversion = try LabConversion(profile: profile, direction: .deviceToLab,
                                               options: .init(intent: .relativeColorimetric, blackPoint: .off,
                                                              policy: .chroma))
            let expected = try conversion.convert(sample)
            func check(_ channels: [SamplerReading.Channel]) {
                let lab = channels.filter { ["L", "a", "b"].contains($0.label) }
                #expect(lab.map(\.label) == ["L", "a", "b"])
                #expect(lab.map(\.value) == (0..<3).map { index in
                    let rounded = expected[index].rounded()
                    return (rounded == 0 ? 0 : rounded).formatted(.number.precision(.fractionLength(0)))
                })
            }
            let sampler = ColorSampler(at: .zero)
            for merged in [true, false] {
                let reading = try #require(SamplerReading.read(document, samplers: [sampler], size: 1, sampleAllLayers: merged)[sampler.id])
                check(document.colorMode == .lab ? reading.channels : reading.lab)
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CHROMA_LAB_TIMING"] == "1"))
    func labReadoutTiming() throws {
        for (document, _) in try samples() {
            let count = 3000
            var elapsed: [Double] = []
            elapsed.reserveCapacity(count)
            let reader = SampleReader(), pixel = IntRect(x: 0, y: 0, width: 1, height: 1)
            _ = reader.read(document, in: pixel, sampleAllLayers: false)
            for _ in 0..<count {
                let start = ProcessInfo.processInfo.systemUptime
                let reading = reader.read(document, in: pixel, sampleAllLayers: false)
                elapsed.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
                try #require(reading.map { document.colorMode == .lab ? $0.channels : $0.lab }?.count == 3)
            }
            elapsed.sort()
            print("Lab pointer \(document.colorMode) \(document.bitDepth): median \(elapsed[count / 2]) ms, p95 \(elapsed[count * 95 / 100]) ms")
            #expect(elapsed[count * 95 / 100] < 1)
        }
    }
}
