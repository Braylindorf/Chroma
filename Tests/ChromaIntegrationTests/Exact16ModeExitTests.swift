import ChromaCore
import PrismColorApple
@testable import ChromaUI
import Testing

@MainActor @Suite struct Exact16ModeExitTests {
    enum Route: CaseIterable {
        case bitmap, lab8, lab16, rgb32, gray32, grayCarrier32

        var mode: ColorMode {
            switch self {
            case .bitmap: .bitmap
            case .lab8, .lab16: .lab
            case .rgb32: .rgb
            case .gray32, .grayCarrier32: .grayscale
            }
        }

        var depth: BitDepth {
            switch self { case .bitmap: .one; case .lab8: .eight; case .lab16: .sixteen; default: .thirtyTwo }
        }
    }

    @Test(arguments: Route.allCases)
    func modeConversionEncodesOnlyAtDestinationAndUndoRestoresWords(route: Route) async throws {
        let gray = route == .grayCarrier32
        let profile: WorkingColorProfile = gray ? .genericGray() : .sRGB
        var words: [SIMD4<UInt16>] = [SIMD4(61073, 51913, 671, 0), SIMD4(61327, 24517, 43907, 2),
                                      SIMD4(47773, 149, 34187, 58119), SIMD4(65037, 52807, 4929, 28891)]
        if gray { words = words.map { SIMD4($0.x, $0.x, $0.x, $0.w) } }
        let size = IntSize(width: words.count, height: 1)
        var raster = RasterContent(format: .rgba16u)
        raster.editExact16(in: IntRect(size: size)) { p, _ in words[p.x] }
        var layer = Layer(name: "Mode Source", content: .pixels(raster))
        var mask = LayerMask(size: .zero)
        let originalMask: [UInt16] = [1, 19073, 60587, 65534]
        mask.setWordBuffer(GrayMask16(size: size, data: originalMask))
        layer.mask = mask
        var document = Document(size: size, workingProfile: profile, pixelFormat: .rgba16f, layers: [layer])
        if gray { document.colorMode = .grayscale }
        let session = EditorSession(document: document, name: "Mode Exit", app: AppModel())
        #expect(session.modeChangeReason(to: route.mode, depth: route.depth, observed: true) == nil)
        let settings = session.app.colorSettings.conversion
        session.changeMode(to: route.mode, depth: route.depth)
        let deadline = ContinuousClock.now + .seconds(60)
        while session.isConvertingMode && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
        try #require(!session.isConvertingMode)
        #expect(session.history.entries.count == 2)
        #expect(session.document.colorMode == route.mode)
        #expect(session.document.bitDepth == route.depth)
        if route == .lab16 {
            #expect(session.document.activeLayer?.mask?.wordBuffer?.data == originalMask)
        } else {
            #expect(session.document.activeLayer?.mask?.wordBuffer == nil)
            #expect(session.document.activeLayer?.mask?.buffer.data == originalMask.map { UInt8((Double($0) / 257).rounded()) })
        }
        #expect(session.document.colorProfile.digest == (gray ? profile.rgbRepresentation.digest : profile.digest))
        let output = try #require(session.document.activeLayer?.raster)
        #expect(output.surface.format == route.mode.pixelFormat(for: route.depth))
        for (i, word) in words.enumerated() {
            let point = IntPoint(x: i, y: 0)
            let input = SIMD4<Double>(word) / 65535
            var color = SIMD3(input.x, input.y, input.z)
            switch route {
            case .bitmap, .gray32:
                var luma = color.x * 0.299 + color.y * 0.587 + color.z * 0.114
                if route == .bitmap { luma = luma >= 0.5 ? 1 : 0 }
                color = SIMD3(repeating: luma)
            case .lab8, .lab16:
                let toLab = try LabConversion(profile: profile.apple, direction: .deviceToLab, options: settings.options())
                let fromLab = try LabConversion(profile: profile.apple, direction: .labToDevice, options: settings.options())
                let converted = try fromLab.convert(toLab.convert(input))
                color = SIMD3(converted.x, converted.y, converted.z)
            case .rgb32, .grayCarrier32: break
            }
            if route.depth.rawValue <= 8 {
                let tile = try #require(output.surface.tiles[.init(x: 0, y: 0)])
                let actual = tile.withUnsafeBytes { $0.load(fromByteOffset: i * 4, as: SIMD4<UInt8>.self) }
                func byte(_ value: Double) -> UInt8 { UInt8((min(1, max(0, value)) * 255).rounded()) }
                let alpha = byte(input.w)
                let expected = route == .bitmap && alpha == 0 ? .zero : SIMD4(byte(color.x), byte(color.y), byte(color.z), alpha)
                for c in 0..<4 { #expect(abs(Int(actual[c]) - Int(expected[c])) <= (route == .bitmap ? 0 : 1)) }
            } else if route == .lab16 {
                let actual = try #require(output.exact16Pixel(at: point))
                for c in 0..<3 {
                    let expected = (min(1, max(0, color[c])) * 65535).rounded()
                    #expect(abs(Double(actual[c]) - expected) <= 1)
                }
                #expect(actual.w == word.w)
            } else {
                let associated = SIMD4(color * input.w, input.w)
                let actual = output.pixel(atDocument: point)
                for c in 0..<4 { #expect(abs(Double(actual[c]) - associated[c]) <= 0.0000002) }
            }
        }
        let tile = TileCoord(x: 0, y: 0)
        session.undo()
        #expect(session.document.activeLayer?.raster?.surface.tiles[tile]?.storage === raster.surface.tiles[tile]?.storage)
        #expect(session.document.activeLayer?.mask?.wordBuffer == mask.wordBuffer)
        session.redo()
        #expect(session.document.activeLayer?.raster?.surface.tiles[tile]?.storage === output.surface.tiles[tile]?.storage)
    }
}
