import ChromaCore
import ChromaIO
import CoreGraphics
import Foundation
import PrismColorCore
@testable import ChromaUI
import Testing

@MainActor @Suite struct Exact16LayeredPlacementTests {
    @Test(arguments: [false, true])
    func placesLayeredFileWithOneDestinationEncoding(changeProfile: Bool) async throws {
        let source = Self.fixture()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".chroma")
        defer { try? FileManager.default.removeItem(at: file) }
        try DocumentIO.writeNative(source, to: file)
        let reopened = try DocumentIO.read(from: file)
        let profile: WorkingColorProfile = changeProfile ? .adobeRGB : .sRGB
        let settings = InkConversionSettings()
        let converter = changeProfile ? try ICCConversion(from: source.colorProfile.icc, to: profile.icc,
                                                              intent: settings.intent, policy: .chroma,
                                                              compensateBlack: settings.compensateBlack) : nil
        let target = Document(size: .init(width: 43, height: 310), workingProfile: profile, pixelFormat: .rgba16u)
        let session = EditorSession(document: target, name: "Placed", app: AppModel())
        let previous = session.history.current.id
        await session.placeImage(reopened, named: "Layered", centeredAt: CGPoint(x: 21, y: 149))?.value
        let placed = try #require(session.document.activeLayer?.raster)
        let shift = IntPoint(x: 21 - source.size.width / 2, y: 149 - source.size.height / 2)
        #expect(placed.offset == shift)
        #expect(placed.declaredExtent == IntRect(size: source.size))
        for y in [0, 1, 4, 11, 22, 253, 254, 255, 256, 257, 271] {
            for x in 0..<source.size.width {
                let point = IntPoint(x: x, y: y)
                let sample = Exact16ExportTests.composite(source.layers, at: point)
                var expected = SIMD4<UInt16>.zero
                if sample.w > 0 {
                    let straight = SIMD4(sample.x / sample.w, sample.y / sample.w, sample.z / sample.w, sample.w)
                    let color = converter?.convert(straight) ?? straight
                    let code = Exact16ResamplingReference.code
                    expected = SIMD4(code(color.x), code(color.y), code(color.z), code(sample.w))
                }
                let actual = try #require(placed.exact16Pixel(at: point + shift))
                for c in 0..<4 { #expect(abs(Int(actual[c]) - Int(expected[c])) <= 1) }
            }
        }
        #expect(placed.exact16Pixel(at: shift - .init(x: 1, y: 0)) == .zero)
        session.undo()
        #expect(session.history.current.id == previous)
        session.redo()
        #expect(session.document.activeLayer?.raster?.surface.tiles[.init(x: 0, y: 1)]?.storage ===
                placed.surface.tiles[.init(x: 0, y: 1)]?.storage)
    }

    @Test(arguments: [ColorMode.lab, .bitmap, .grayscale])
    func placesOtherAdditiveSourceModesInExactStorage(mode: ColorMode) async throws {
        let size = IntSize(width: 19, height: 7)
        let dark = RGBA(white: mode == .bitmap ? 0 : 0.3153)
        let light = RGBA(white: 1, a: 0.57971)
        var layer = Layer(name: "Light", content: .solidColor(light))
        layer.opacity = 0.8217
        var source = Document(size: size, pixelFormat: .rgba32f,
                              layers: [Layer(name: "Dark", content: .solidColor(dark)), layer])
        source.colorMode = mode // The compositor works in the source's additive carrier.
        let session = EditorSession(document: Document(size: size, pixelFormat: .rgba16u),
                                    name: "Placement", app: AppModel())
        await session.placeImage(source, named: "Mode", centeredAt: CGPoint(x: 9, y: 3))?.value
        let placed = try #require(session.document.activeLayer?.raster)
        let a = Double(light.a) * Double(layer.opacity)
        let composite = a + Double(dark.r) * (1 - a)
        let value = mode == .bitmap ? (composite >= 0.5 ? 1.0 : 0.0) : composite
        let expected = Exact16ResamplingReference.code(value)
        let actual = try #require(placed.exact16Pixel(at: .zero))
        for c in 0..<3 { #expect(abs(Int(actual[c]) - Int(expected)) <= 1) }
        #expect(actual.w == 65535)
        session.undo()
        #expect(session.document.layers.count == 1)
        session.redo()
        #expect(session.document.activeLayer?.raster?.exact16Pixel(at: .zero) == actual)
    }

    private static func fixture() -> Document {
        let size = IntSize(width: 21, height: 273)
        let area = IntRect(size: size)
        var lower = RasterContent(format: .rgba16u)
        lower.editExact16(in: area) { p, _ in
            SIMD4(UInt16(50933 + p.x * 713), UInt16(1451 + p.y * 103), 17137, p.y < 2 ? UInt16(p.y) : 19113)
        }
        var upper = RasterContent(format: .rgba16u)
        upper.editExact16(in: area) { p, _ in
            SIMD4(UInt16(54711 - p.x * 1409), 58119, UInt16(30439 + p.y * 77), p.y < 2 ? 0 : 40917)
        }
        var top = Layer(name: "Top", content: .pixels(upper))
        top.opacity = 0.64631
        var mask = LayerMask(size: .zero)
        mask.setWordBuffer(GrayMask16(size: size, data: (0..<size.area).map { UInt16(11111 + ($0 * 733) % 48769) }))
        top.mask = mask
        return Document(size: size, pixelFormat: .rgba16f, layers: [Layer(name: "Base", content: .pixels(lower)), top])
    }
}
