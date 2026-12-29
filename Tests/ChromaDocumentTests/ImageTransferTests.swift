import AppKit
import ChromaCore
import ChromaIO
@testable import ChromaUI
import Foundation
import PrismColorApple
import PrismColorCatalog
import PrismColorCore
import Testing

@MainActor @Suite(.serialized) struct ImageTransferTests {
    private let size = IntSize(width: 8, height: 8)

    private func linearSRGB() throws -> WorkingColorProfile {
        let entry = try #require(ProfileCatalog.entry(id: "rgb.srgb"))
        let variant = try #require(try entry.linearVariant())
        let icc = try variant.generatedProfile()
        return try WorkingColorProfile(bytes: icc.bytes, origin: .assigned)
    }

    @Test(arguments: [true, false])
    func wideGamutTransferAgreesAcrossDestinationDepths(paste: Bool) async throws {
        let sourceProfile = WorkingColorProfile.displayP3
        let target = try linearSRGB()
        let color = RGBA(r: 1, g: 0, b: 0)
        let source = Document(size: size, workingProfile: sourceProfile, background: color)
        let png = try #require(DocumentIO.encodePNG(PixelBuffer(width: size.width, height: size.height, fill: color), workingProfile: sourceProfile))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setData(png, forType: .png)
        let app = AppModel()
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ColorSettings(defaults: defaults)
        settings.intent = .absoluteColorimetric
        settings.compensateBlack = false
        app.profileLibrary = ProfileLibrary(settings: settings, files: [])
        let reference = try ICCConversion(from: sourceProfile.icc, to: target.icc, intent: .absoluteColorimetric,
                                          policy: .chroma, compensateBlack: false)
        let expected = try reference.linearRGB(SIMD4<Double>(1, 0, 0, 0))
        var results: [SIMD4<Float>] = []
        for format in [PixelFormat.rgba8, .rgba16u, .rgba32f] {
            let destination = Document(size: size, workingProfile: target, pixelFormat: format)
            let session = EditorSession(document: destination, name: "Transfer", app: app)
            let worker = paste ? session.paste(from: board) :
                session.placeImage(source, named: "Placed", centeredAt: CGPoint(x: 4, y: 4))
            await worker?.value
            #expect(session.history.currentIndex == 1)
            let raster = try #require(session.document.activeLayer?.raster)
            results.append(raster.pixel(atDocument: raster.offset))
            session.undo()
            #expect(session.history.currentIndex == 0 && session.document.layers.count == 1)
        }
        for c in 0..<3 {
            #expect(abs(results[0][c] - results[1][c]) <= 1.0 / 255)
            #expect(abs(Double(results[2][c]) - expected[c]) <= 0.000002)
        }
        #expect(results[2].x > 1 && results[2].y < 0)
    }

    @Test func taggedCMYKTIFFUsesTheSelectedIntent() async throws {
        let profile = try CMYKProfile.generic()
        let inks = CMYKSample(ink: SIMD4(500, 26_000, 42_000, 8_000), alpha: .max)
        let source = Document(size: size, inkFormat: .cmyk16, profile: profile, background: inks)
        let target = try linearSRGB()
        let destination = Document(size: size, workingProfile: target, pixelFormat: .rgba32f)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".tiff")
        defer { try? FileManager.default.removeItem(at: url) }
        try DocumentIO.exportInks(source, format: .tiff, options: .init(), to: url)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setData(try Data(contentsOf: url), forType: .tiff)

        let app = AppModel()
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ColorSettings(defaults: defaults)
        settings.intent = .absoluteColorimetric
        settings.compensateBlack = false
        app.profileLibrary = ProfileLibrary(settings: settings, files: [])
        let reference = try ICCConversion(from: profile.appleProfile.profile, to: target.icc,
                                          intent: settings.intent, policy: .chroma,
                                          compensateBlack: settings.compensateBlack)
        let expected = try reference.linearRGB(SIMD4<Double>(inks.ink) / 65535)

        for paste in [true, false] {
            let session = EditorSession(document: destination, name: "Ink transfer", app: app)
            let worker = paste ? session.paste(from: board) :
                session.placeImage(try DocumentIO.read(from: url), named: "Placed", centeredAt: CGPoint(x: 4, y: 4))
            await worker?.value
            #expect(session.history.currentIndex == 1)
            let raster = try #require(session.document.activeLayer?.raster)
            let actual = raster.pixel(atDocument: raster.offset)
            for c in 0..<3 { #expect(abs(Double(actual[c]) - expected[c]) <= 0.000002) }
        }
    }

    @Test func float32ClipboardKeepsNativePremultipliedSamples() async throws {
        let profile = try linearSRGB()
        let pixel = SIMD4<Float>(1.294721, -0.085439, 0.312564, 0.900013)
        var raster = RasterContent(format: .rgba32f)
        raster.surface.fill(premultiplied: pixel, in: IntRect(x: 2, y: 3, width: 3, height: 2))
        let source = Document(size: size, workingProfile: profile, pixelFormat: .rgba32f,
                              layers: [Layer(name: "Extended", content: .pixels(raster))])
        let session = EditorSession(document: source, name: "Copy", app: AppModel())
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        for merged in [false, true] {
            session.copy(merged: merged, to: board)
            #expect(board.data(forType: .png) != nil)
            let native = try #require(board.data(forType: EditorSession.float32ClipboardType))
            let copy = try DocumentIO.decodeFloat32Clipboard(native)
            #expect(copy.colorProfile.digest == profile.digest)
            #expect(copy.activeLayer?.raster?.pixel(atDocument: .zero) == pixel)
            let target = EditorSession(document: Document(size: size, workingProfile: profile, pixelFormat: .rgba32f),
                                       name: "Paste", app: AppModel())
            await target.paste(from: board)?.value
            #expect(target.history.currentIndex == 1)
            let placed = try #require(target.document.activeLayer?.raster)
            #expect(placed.pixel(atDocument: placed.offset) == pixel)
        }
    }

    @Test func untaggedClipboardAssumesSRGB() async throws {
        let profile = try linearSRGB()
        // Omit the tag using the flat export path.
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: url) }
        var options = ExportOptions()
        options.embedColorProfile = false
        try DocumentIO.export(PixelBuffer(width: size.width, height: size.height, fill: RGBA(white: 0.5)),
                              workingProfile: .sRGB, resolution: 72, format: .png, options: options, to: url)
        let data = try Data(contentsOf: url)
        #expect(try DocumentIO.decodeExternalClipboardImage(data).colorProfile == .system(.sRGB, origin: .assumed))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let target = EditorSession(document: Document(size: size, workingProfile: profile, pixelFormat: .rgba32f),
                                   name: "Assumed profile", app: AppModel())
        board.setData(data, forType: .png)
        await target.paste(from: board)?.value
        let expected = try ICCConversion(from: WorkingColorProfile.sRGB.icc, to: profile.icc, intent: .relativeColorimetric,
                                         policy: .chroma, compensateBlack: true)
            .convert(SIMD4<Double>(128.0 / 255, 128.0 / 255, 128.0 / 255, 0))
        let raster = try #require(target.document.activeLayer?.raster)
        let actual = raster.pixel(atDocument: raster.offset)
        #expect(abs(Double(actual.x) - expected.x) <= 0.000002)
    }

    @Test(arguments: [true, false])
    func pendingTransferCannotOverwriteCommandsOrEnterHistoryAfterCancel(paste: Bool) async throws {
        let input = Document(size: size, workingProfile: .displayP3, background: .white)
        let png = try #require(DocumentIO.encodePNG(PixelBuffer(width: size.width, height: size.height, fill: .white), workingProfile: .displayP3))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setData(png, forType: .png)
        let session = EditorSession(document: Document(size: size), name: "Pending", app: AppModel())
        func start() throws -> Task<Void, Never> {
            try #require(paste ? session.paste(from: board) :
                         session.placeImage(input, named: "Placed", centeredAt: CGPoint(x: 4, y: 4)))
        }

        let cancelled = try start()
        #expect(session.cancelRunningConversion())
        await cancelled.value
        #expect(session.history.currentIndex == 0)
        let undone = try start()
        session.undo()
        await undone.value
        #expect(session.history.currentIndex == 0)
        let superseded = try start()
        session.newLayer()
        let inserted = session.document.activeLayerID
        await superseded.value
        #expect(session.history.currentIndex == 1)
        #expect(session.document.layers.count == 2 && session.document.activeLayerID == inserted)
    }
}
