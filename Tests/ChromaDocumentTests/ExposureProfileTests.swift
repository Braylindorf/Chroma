import ChromaCore
import Foundation
import PrismColorCatalog
import PrismColorCore
import Testing
@testable import ChromaRender
@testable import ChromaUI

/// Exposure multiplies light, so one setting gives different encoded values in profiles with different tone curves,
/// and the same values from the canvas, the flattened image, the point sampler and both Image-menu paths.
@MainActor @Suite struct ExposureProfileTests {
    nonisolated private static let sizes = IntSize(width: 4, height: 4)

    private static func profile(_ id: String) throws -> WorkingColorProfile {
        let entry = try #require(ProfileCatalog.entry(id: id))
        guard case .available(let icc, _) = CatalogResolver(files: []).resolve(entry).availability else {
            throw ColorError("\(id) is unavailable")
        }
        return try WorkingColorProfile(bytes: icc.bytes, origin: .assigned)
    }

    private static let oneStop: Adjustment = {
        var p = ExposureParams()
        p.exposure = 1
        return .exposure(p)
    }()

    private static func document(_ profile: WorkingColorProfile, gray: Bool, code: Float, format: PixelFormat,
                                 adjustment: Adjustment?) -> Document {
        let buffer = PixelBuffer(width: sizes.width, height: sizes.height, fill: RGBA(r: code, g: code, b: code))
        let paint = Layer(name: "Paint", content: .pixels(RasterContent(buffer: buffer, format: format)))
        var document = Document(size: sizes, workingProfile: profile, pixelFormat: format,
                                layers: [paint] + (adjustment.map { [Layer(name: "Exposure", content: .adjustment($0))] } ?? []),
                                background: nil)
        if gray { document.colorMode = .grayscale }
        document.bitDepth = format.bitDepth
        document.setActiveLayer(paint.id)
        return document
    }

    /// Profile, tone gamma, and the code (0–255) that one stop makes of code 64.
    nonisolated static let expected: [(id: String, gray: Bool, gamma: Float, code: Float)] = [
        ("rgb.srgb", false, 2.2, 87.70), ("rgb.display-p3", false, 2.2, 87.70), ("rgb.1998", false, 2.2, 87.70),
        ("rgb.prophoto", false, 1.8, 94.06), ("rgb.srgb.linear", false, 1, 128),
        ("gray.gamma22", true, 2.2, 87.70), ("gray.gain-20", true, 1.737, 95.39),
    ]

    @Test(arguments: expected.indices)
    func everyPathUsesTheProfilesTone(index: Int) throws {
        let (id, gray, gamma, code) = Self.expected[index]
        let profile = try Self.profile(id)
        #expect(abs(profile.toneGamma - gamma) < 0.005, "\(id) reads as \(profile.toneGamma)")
        let input: Float = 64 / 255, target = code / 255
        for format in [PixelFormat.rgba8, .rgba16f, .rgba16u] {
            let document = Self.document(profile, gray: gray, code: input, format: format, adjustment: Self.oneStop)
            let source = try #require(document.layers[0].raster).pixel(atDocument: .zero).x
            #expect(abs(source - input) < 1e-4)
            #expect(abs(Compositor().flatten(document).pixel(1, 1).x - target) < 0.0005, "\(id) \(format) flattened")
            #expect(abs(CPUComposite(document).pixel(at: IntPoint(x: 1, y: 1)).x - target) < 0.0005, "\(id) \(format) sampled")

            let session = EditorSession(document: Self.document(profile, gray: gray, code: input, format: format, adjustment: nil),
                                        name: "Exposure", app: AppModel())
            session.applyAdjustment(Self.oneStop)
            let applied = try #require(session.document.activeLayer?.raster).pixel(atDocument: .zero).x
            #expect(abs(applied - target) < (format == .rgba8 ? 0.51 / 255 : 0.0005), "\(id) \(format) applied")
        }
    }

    /// A canvas that already drew the document redraws when only the profile changes.
    @Test func assigningAProfileRedrawsTheCanvas() throws {
        var document = Self.document(.sRGB, gray: false, code: 64 / 255, format: .rgba16f, adjustment: Self.oneStop)
        let canvas = Compositor(), target = CanvasTarget(rect: document.bounds, grid: .full)
        func pixel() throws -> Float {
            let texture = try canvas.renderForDisplay(document, dirty: nil, target: target)
            let context = canvas.context
            let output = try context.makeTexture(width: texture.width, height: texture.height)
            let command = try context.makeFrameCommand(label: "Exposure test readback")
            let blit = try #require(command.makeBlitCommandEncoder())
            blit.copy(from: texture, origin: .init(), size: .init(width: texture.width, height: texture.height, depth: 1),
                      to: output, origin: .init())
            blit.endEncoding()
            try command.complete()
            return context.readback(output).pixel(1, 1).x
        }
        let before = try pixel()
        #expect(abs(before - 87.70 / 255) < 0.0005)
        document.colorProfile = try Self.profile("rgb.prophoto")
        #expect(abs(try pixel() - 94.06 / 255) < 0.0005)
    }

    @Test func offsetAndGammaCorrectionActOnLight() {
        var p = ExposureParams()
        p.offset = 0.1
        p.gamma = 2
        let light = pow(Float(0.5), 2.2) + 0.1
        let value = AdjustmentMath.apply(.exposure(p), to: SIMD4(0.5, 0, 1, 1))
        #expect(abs(value.x - pow(light, 1 / 4.4)) < 1e-5)
        #expect(abs(value.y - pow(Float(0.1), 1 / 4.4)) < 1e-5 && value.z == 1)
    }

    /// The tone response comes from the document, so it isn't part of a saved adjustment.
    @Test func savedAdjustmentsOmitTheTone() throws {
        let resolved = Self.oneStop.resolved(for: try Self.profile("rgb.prophoto"))
        #expect(resolved != Self.oneStop)
        #expect(try JSONDecoder().decode(Adjustment.self, from: JSONEncoder().encode(resolved)) == Self.oneStop)
        let invert = Adjustment.invert
        #expect(invert.resolved(for: try Self.profile("rgb.prophoto")) == invert)
    }
}
