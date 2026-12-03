import ChromaCore
import ChromaIO
import ChromaTools
@testable import ChromaUI
import Foundation
import PrismColorCatalog
import PrismColorCore
import Testing

@MainActor @Suite(.serialized) struct Exact16ConversionTests {
    private let samples: [SIMD4<UInt16>] = [
        .zero, SIMD4(10023, 26361, 61019, 0), SIMD4(27001, 11887, 55555, 7),
        SIMD4(65521, 60790, 45523, 16385), SIMD4(35001, 45001, 55001, 65535)
    ]
    private let origin = TileCoord(x: 0, y: 0)
    private let uniform = TileCoord(x: 1, y: 0)

    private func gray() throws -> WorkingColorProfile {
        let entry = try #require(ProfileCatalog.entry(id: "gray.gain-20"))
        let resolved = CatalogResolver(files: []).resolve(entry)
        return try WorkingColorProfile(bytes: #require(resolved.availableICC).bytes, origin: .embedded)
    }

    private func session(_ source: WorkingColorProfile, mixed: Bool) -> EditorSession {
        let pixels = source.graySpace == nil ? samples : samples.map { SIMD4($0.x, $0.x, $0.x, $0.w) }
        var surface = TiledSurface(format: .rgba16u)
        _ = surface.editTileBytes(at: origin) { raw in
            for i in pixels.indices { raw.storeBytes(of: pixels[i], toByteOffset: i * 8, as: SIMD4<UInt16>.self) }
            return true
        }
        _ = surface.editTileBytes(at: uniform) { raw in
            raw.assumingMemoryBound(to: SIMD4<UInt16>.self).update(repeating: pixels[2], count: Tile.size * Tile.size)
            return true
        }
        let layer = Layer(name: "Exact", content: .pixels(.init(surface: surface)))
        var document = Document(size: IntSize(width: 1500, height: 800), workingProfile: source,
                                pixelFormat: mixed ? .rgba16f : .rgba16u, layers: [layer])
        document.colorMode = source.graySpace == nil ? .rgb : .grayscale
        return EditorSession(document: document, name: "Exact", app: AppModel())
    }

    enum Route: CaseIterable { case rgbToRGB, grayToGray, rgbToGray, grayToRGB }

    @Test(arguments: Route.allCases, [false, true])
    func packedProfilesThroughEditor(_ route: Route, mixed: Bool) async throws {
        let source: WorkingColorProfile = switch route {
        case .rgbToRGB, .rgbToGray: .sRGB
        case .grayToGray, .grayToRGB: try gray()
        }
        let destination: WorkingColorProfile = switch route {
        case .rgbToRGB, .grayToRGB: .adobeRGB
        case .rgbToGray, .grayToGray: .genericGray()
        }
        let session = session(source, mixed: mixed)
        let option = try ProfileOption.bytes(destination.bytes)
        try #require(ProfileGate.decide(option, action: .convert, subject: session.profileSubject).isAllowed)
        let original = try #require(session.document.activeLayer?.raster)
        let settings = InkConversionSettings(intent: .absoluteColorimetric, compensateBlack: false)
        session.convertProfile(option, settings: settings)
        try await settle(session)
        let converted = try #require(session.document.activeLayer?.raster)
        #expect(session.document.colorProfile.digest == destination.digest)
        let changesMode = route == .rgbToGray || route == .grayToRGB
        #expect(session.document.pixelFormat == (mixed && !changesMode ? .rgba16f : .rgba16u))
        try compare(original, converted, source: source, destination: destination, settings: settings)
        #expect(session.history.entries.count == 2)
        session.undo()
        #expect(session.document.activeLayer?.raster?.surface.tiles[origin]?.storage === original.surface.tiles[origin]?.storage)
        session.redo()
        #expect(session.document.activeLayer?.raster?.surface.tiles[origin]?.storage === converted.surface.tiles[origin]?.storage)
    }

    @Test(arguments: [ColorMode.rgb, .grayscale], [CMYKFormat.cmyk8, .cmyk16])
    func exactCMYKSeparationAndProof(mode: ColorMode, format: CMYKFormat) async throws {
        let source: WorkingColorProfile = mode == .rgb ? .sRGB : try gray()
        let inks = try CMYKProfile.generic()
        let session = session(source, mixed: true)
        let original = try #require(session.document.activeLayer?.raster)
        let settings = InkConversionSettings()
        let press = try ProfileOption.bytes(inks.bytes)
        if format == .cmyk16 { session.convertProfile(press, settings: settings) }
        else { session.convertInks(profile: inks, format: format, settings: settings) }
        try await settle(session)
        try #require(session.document.inkFormat == format)
        let reference = try ICCConversion(from: source.icc, to: inks.appleProfile.profile,
                                          intent: settings.intent, policy: .chroma,
                                          compensateBlack: settings.compensateBlack, paperWhite: .zeroInk)
        let separated = try #require(session.document.activeLayer?.inkRaster)
        let points = samples.indices.map { IntPoint(x: $0, y: 0) } + [IntPoint(x: Tile.size + 1, y: 40)]
        for point in points {
            let input = try #require(original.exact16Pixel(at: point))
            let actual = separated.sample(at: point)
            if input == .zero { #expect(actual == .clear); continue }
            let expected = reference.convert(SIMD4<Double>(input) / 65535)
            for c in 0..<4 {
                #expect(abs(Int(actual.ink[c]) - Int(quantized(expected[c], maximum: Double(format.maximum)))) <= 1)
            }
            #expect(actual.alpha == (format == .cmyk8 ? UInt16((UInt32(input.w) + 128) / 257) : input.w))
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).chroma")
        defer { try? FileManager.default.removeItem(at: url) }
        try DocumentIO.writeNative(session.document, to: url)
        let reopened = try DocumentIO.read(from: url)
        #expect(reopened.prefersExactInkProof)
        let proofSession = EditorSession(document: reopened, name: "Press", app: AppModel())
        proofSession.convertInks(toWorking: source, mode: mode, depth: .sixteen, settings: settings)
        try await settle(proofSession)
        let proof = try #require(proofSession.document.activeLayer?.raster)
        let reverse = try ICCConversion(from: inks.appleProfile.profile, to: source.icc,
                                        intent: settings.intent, policy: .chroma,
                                        compensateBlack: settings.compensateBlack)
        for point in points {
            let input = separated.sample(at: point)
            let output = try #require(proof.exact16Pixel(at: point))
            if input == .clear { #expect(output == .zero); continue }
            let expected = reverse.convert(SIMD4<Double>(input.ink) / Double(format.maximum))
            for c in 0..<3 { #expect(abs(Int(output[c]) - Int(quantized(expected[mode == .rgb ? c : 0]))) <= 1) }
            #expect(output.w == (format == .cmyk8 ? input.alpha * 257 : input.alpha))
        }
        #expect(proof.surface.tiles[uniform]?.uniformPixelBits != nil)
        proofSession.undo()
        #expect(proofSession.document.inkFormat == format)
        proofSession.redo()
        #expect(proofSession.document.activeLayer?.raster?.surface.tiles[origin]?.storage === proof.surface.tiles[origin]?.storage)
        session.undo()
        #expect(session.document.colorMode == mode)
        session.redo()
        #expect(session.document.inkFormat == format)
    }

    @Test(arguments: [ColorMode.rgb, .grayscale])
    func flattenedExactCopySeparatesFloatCompositeAndCanProofAt32Bits(mode: ColorMode) async throws {
        let profile: WorkingColorProfile = mode == .rgb ? .sRGB : try gray()
        let inks = try CMYKProfile.generic()
        let settings = InkConversionSettings()
        let size = IntSize(width: 7, height: 4)
        let words = SIMD4<UInt16>(42917, mode == .rgb ? 11293 : 42917, mode == .rgb ? 30271 : 42917, 32273)
        var raster = RasterContent(format: .rgba16u)
        raster.editExact16(in: IntRect(size: size)) { _, _ in words }
        let base = Layer(name: "Source", content: .pixels(raster))
        let fill = RGBA(white: 0.15193, a: 0.61371)
        let upper = Layer(name: "Fill", content: .solidColor(fill))
        let document = Document(size: size, workingProfile: profile, pixelFormat: .rgba16u, layers: [base, upper])
        let source = EditorSession(document: document, name: "Exact", app: AppModel())
        #expect(source.modeChangeReason(to: .cmyk, depth: .sixteen) == nil)
        source.convertInks(profile: inks, format: .cmyk16, settings: settings, flattenedCopy: true)
        try await settle(source)
        let output = try #require(source.app.sessions.last)
        #expect(source.document.layers.count == 2)
        let sample = try #require(output.document.activeLayer?.inkRaster?.sample(at: .zero))
        let alpha = Double(fill.a)
        let composite = SIMD4(Double(fill.r) * alpha, Double(fill.g) * alpha, Double(fill.b) * alpha, alpha)
            + Exact16ResamplingReference.associated(words) * (1 - alpha)
        let converter = try ICCConversion(from: profile.icc, to: inks.appleProfile.profile,
                                          intent: settings.intent, policy: .chroma,
                                          compensateBlack: settings.compensateBlack, paperWhite: .zeroInk)
        let straight = SIMD4(composite.x / composite.w, composite.y / composite.w, composite.z / composite.w, composite.w)
        let expected = converter.convert(straight)
        for c in 0..<4 { #expect(abs(Int(sample.ink[c]) - Int(quantized(expected[c]))) <= 1) }
        #expect(abs(Int(sample.alpha) - Int(quantized(composite.w))) <= 1)

        output.convertMode(to: .rgb, depth: .thirtyTwo, settings: settings)
        try await settle(output)
        let proof = try #require(output.document.activeLayer?.raster, "Conversion reported: \(output.statusMessage ?? "none")")
        let reverse = try ICCConversion(from: inks.appleProfile.profile, to: profile.rgbRepresentation.icc,
                                        intent: settings.intent, policy: .chroma,
                                        compensateBlack: settings.compensateBlack)
        let color = reverse.convert(SIMD4<Double>(sample.ink) / 65535)
        let actual = proof.pixel(atDocument: .zero)
        #expect(proof.surface.format == .rgba32f)
        for c in 0..<3 { #expect(abs(Double(actual[c]) - color[c] * Double(sample.alpha) / 65535) <= 2e-6) }
        output.undo()
        #expect(output.document.inkFormat == .cmyk16)
        output.redo()
        #expect(output.document.activeLayer?.raster?.pixel(atDocument: .zero) == actual)
    }

    @Test func simultaneousProfileAndDepthUsesFinalIntegerPrecision() async throws {
        let source = WorkingColorProfile.sRGB
        let destination = try gray()
        let session = session(source, mixed: true)
        session.convertGrayMode(to: .grayscale, depth: .eight, profile: destination)
        try await settle(session)
        let converted = try #require(session.document.activeLayer?.raster?.surface.tiles[origin])
        #expect(converted.format == .rgba8)
        let scalar = try ICCConversion(from: source.icc, to: destination.icc, intent: .relativeColorimetric,
                                       policy: .chroma, compensateBlack: true)
        converted.withUnsafeBytes { raw in
            let output = raw.bindMemory(to: SIMD4<UInt8>.self)
            for i in samples.indices {
                let gray = quantized(scalar.convert(SIMD4<Double>(samples[i]) / 65535).x, maximum: 255)
                let expected: SIMD4<UInt8> = i == 0 ? .zero : SIMD4(UInt8(gray), UInt8(gray), UInt8(gray),
                                                                  UInt8((UInt32(samples[i].w) + 128) / 257))
                #expect(output[i] == expected)
            }
        }
    }

    @Test func pendingBrushAndCancellationPreserveCommandBoundary() async throws {
        let session = session(.sRGB, mixed: false)
        let destination = WorkingColorProfile.adobeRGB
        session.setActiveTool(.brush)
        session.options.paint.brush.diameter = 2
        session.options.paint.brush.hardness = 1
        session.app.foregroundColor = .white
        let point = IntPoint(x: 18, y: 20)
        let e = ToolEvent(location: point.cgPoint + CGPoint(x: 0.5, y: 0.5))
        session.activeTool.mouseDown(e, session)
        session.activeTool.mouseUp(e, session)
        try #require(session.activeTool.hasPendingState)

        session.convertRGBProfile(to: destination)
        try #require(session.isConvertingMode)
        #expect(!session.activeTool.hasPendingState)
        #expect(session.history.entries.count == 2)
        let painted = try #require(session.document.activeLayer?.raster)
        session.cancelRGBProfileConversion()
        try await settle(session)
        #expect(session.history.entries.count == 2)
        #expect(session.document.activeLayer?.raster?.surface.tiles[origin]?.storage === painted.surface.tiles[origin]?.storage)
        session.convertRGBProfile(to: destination)
        try await settle(session)
        let scalar = try ICCConversion(from: WorkingColorProfile.sRGB.icc, to: destination.icc,
                                       intent: .relativeColorimetric, policy: .chroma, compensateBlack: true)
        let prior = try #require(painted.exact16Pixel(at: point))
        try #require(prior.w > 0)
        let actual = try #require(session.document.activeLayer?.raster?.exact16Pixel(at: point))
        let expected = scalar.convert(SIMD4<Double>(prior) / 65535)
        for c in 0..<3 { #expect(abs(Int(actual[c]) - Int(quantized(expected[c]))) <= 1) }
        #expect(actual.w == prior.w)
        #expect(session.history.entries.count == 3)
    }

    private func compare(_ original: RasterContent, _ converted: RasterContent,
                         source: WorkingColorProfile, destination: WorkingColorProfile,
                         settings: InkConversionSettings) throws {
        let reference = try ICCConversion(from: source.icc, to: destination.icc, intent: settings.intent,
                                          policy: .chroma, compensateBlack: settings.compensateBlack)
        let gray = destination.graySpace != nil
        let points = samples.indices.map { IntPoint(x: $0, y: 0) } + [IntPoint(x: Tile.size + 1, y: 40)]
        for point in points {
            let a = try #require(original.exact16Pixel(at: point))
            let b = try #require(converted.exact16Pixel(at: point))
            #expect(b.w == a.w)
            if a == .zero { #expect(b == .zero); continue }
            let result = reference.convert(SIMD4<Double>(a) / 65535)
            for c in 0..<3 { #expect(abs(Int(b[c]) - Int(quantized(result[gray ? 0 : c]))) <= 1) }
        }
        #expect(converted.surface.tiles[uniform]?.uniformPixelBits != nil)
        #expect(converted.exact16Pixel(at: IntPoint(x: 3, y: 1)) == .zero)
    }

    private func quantized(_ value: Double, maximum: Double = 65535) -> UInt16 {
        UInt16((min(max(value, 0), 1) * maximum).rounded())
    }

    private func settle(_ session: EditorSession) async throws {
        let deadline = ContinuousClock.now + .seconds(60)
        while session.isConvertingMode && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
        try #require(!session.isConvertingMode)
    }
}
