import ChromaCore
import ChromaRender
@testable import ChromaTestSupport
import PrismColorCore
import Testing
@testable import ChromaUI

@MainActor @Suite struct Float32AdjustmentCommandTests {
    private let color = SIMD4<Float>(4097.25, -0.125, 0.1234567, 0.5)
    private let size = IntSize(width: 4, height: 1)

    @Test func destructiveExposureUsesSelectionAndPreservesTheMaskThroughHistory() throws {
        let session = try makeSession()
        let id = try #require(session.document.activeLayerID)
        var selection = GrayBuffer(size: size)
        selection[0, 0] = 255
        selection[1, 0] = 127
        selection[3, 0] = 255
        session.setSelection(Selection(mask: selection), name: "Set Selection")
        let mask = try #require(session.document.layer(id)?.mask)
        let bounds = IntRect(size: size)
        func pixels() throws -> [SIMD4<Float>] {
            let raster = try #require(session.document.layer(id)?.raster)
            #expect(raster.surface.format == .rgba32f)
            return raster.readFloatPixels(in: bounds)
        }
        let original = try pixels()

        session.applyAdjustment(.exposure(.init()))
        #expect(try pixels() == original)
        let before = session.history.currentIndex

        session.applyAdjustment(oneStop)
        #expect(session.history.currentIndex == before + 1)
        let adjusted = try pixels()
        let expected = SIMD4(color.x * 2, color.y * 2, color.z * 2, color.w)
        #expect(adjusted[0] == expected)
        let weight: Float = 127 / 255
        #expect(adjusted[1] == color + (expected - color) * weight)
        #expect(adjusted[2] == color)
        #expect(adjusted[3] == .zero)
        #expect(session.document.layer(id)?.mask?.buffer == mask.buffer)

        session.undo()
        #expect(try pixels() == original)
        session.redo()
        #expect(try pixels() == adjusted)
        #expect(session.document.layer(id)?.mask?.buffer == mask.buffer)
    }

    @Test func mergeDownRetainsTheMaskedAdjustmentComposite() throws {
        let session = try makeSession()
        var adjustment = Layer(name: "Exposure", content: .adjustment(oneStop))
        var mask = LayerMask(size: size)
        mask.buffer[0, 0] = 127
        mask.buffer[1, 0] = 255
        mask.buffer[2, 0] = 0
        adjustment.mask = mask
        session.document.layers.append(adjustment)
        session.document.setActiveLayer(adjustment.id)
        let bounds = IntRect(size: size)
        let sampled = try session.compositor.samplePrecise(session.document, in: bounds).colors
        #expect(sampled[1].x > 4097.25)
        #expect(sampled[1].y < 0)
        #expect(sampled[3] == .zero)

        session.mergeDown()
        #expect(session.document.layers.count == 1)
        let merged = try #require(session.document.activeLayer?.raster)
        #expect(merged.surface.format == .rgba32f)
        #expect(merged.readFloatPixels(in: bounds) == sampled)
    }

    @Test(arguments: [PixelFormat.rgba8, .rgba16u])
    func boundedDocumentAdjustsRetainedFloat32SamplesBeforeQuantizing(_ format: PixelFormat) throws {
        let session = try makeSession(format: format)
        var mixer = ChannelMixerParams()
        mixer.red = SIMD4(0, -100, 0, 0)
        session.applyAdjustment(.channelMixer(mixer))
        let raster = try #require(session.document.activeLayer?.raster)
        let pixel = raster.pixel(atDocument: .zero)
        #expect(abs(pixel.x - 0.125) <= 1 / 255)
        #expect(abs(pixel.w - color.w) <= 1 / 255)
    }

    private var oneStop: Adjustment {
        var p = ExposureParams()
        p.exposure = 1
        return .exposure(p)
    }

    private func makeSession(format: PixelFormat = .rgba32f) throws -> EditorSession {
        let encoding = try RGBEncoding(red: .init(0.64, 0.33), green: .init(0.30, 0.60), blue: .init(0.15, 0.06),
                                       tone: GrayEncoding(transfer: .gamma(1)))
        let icc = try ICCWriter.rgb(encoding, description: "Linear RGB", copyright: "Chroma")
        let profile = try WorkingColorProfile(bytes: icc.bytes, origin: .assigned)
        var raster = RasterContent(format: .rgba32f)
        raster.surface.fill(premultiplied: color, in: IntRect(x: 0, y: 0, width: 3, height: 1))
        var paint = Layer(name: "Paint", content: .pixels(raster))
        var mask = LayerMask(size: size)
        mask.buffer[0, 0] = 173
        mask.buffer[1, 0] = 204
        mask.buffer[2, 0] = 255
        paint.mask = mask
        let document = Document(size: size, workingProfile: profile, pixelFormat: format,
                                layers: [paint], background: nil)
        let defaults = TestDefaults.make("float32-adjustment")
        let app = AppModel(swatchDefaults: defaults)
        app.profileLibrary = ProfileLibrary(settings: ColorSettings(defaults: defaults), files: [])
        return EditorSession(document: document, name: "Float32", app: app, viewDefaults: defaults)
    }
}
