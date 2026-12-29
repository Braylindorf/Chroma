import AppKit
import ChromaCore
import ChromaIO
@testable import ChromaTestSupport
@testable import ChromaUI
import Foundation
import Testing

@MainActor @Suite struct CMYKJPEGWorkflowTests {
    @Test(arguments: CMYKFormat.allCases)
    func exportsOpensPlacesAndSaves(format: CMYKFormat) async throws {
        let defaults = TestDefaults.make("cmyk-jpeg-workflow")
        let app = AppModel(swatchDefaults: defaults)
        app.preferences = GeneralPreferences(defaults: defaults)
        app.profileLibrary = ProfileLibrary(settings: ColorSettings(defaults: defaults), files: [])
        let size = IntSize(width: 16, height: 16)
        let inks = SIMD4<UInt16>(19, 63, 143, 127) &* (format == .cmyk8 ? 1 : 257)
        let color = CMYKSample(ink: inks, alpha: format.maximum)
        let original = Document(size: size, inkFormat: format, profile: try .generic(), background: color)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let jpeg = directory.appendingPathComponent("Press.jpg")
        let native = directory.appendingPathComponent("Press.chroma")
        var options = ExportOptions()
        options.quality = 1
        try DocumentActions.exportDocument(original, format: .jpeg, options: options, to: jpeg)

        let imported = try DocumentIO.read(from: jpeg)
        let opened = EditorSession(document: app.assumedProfiles.applied(to: imported), name: "Press", app: app, viewDefaults: defaults)
        opened.fileURL = jpeg
        #expect(DocumentIO.readableTypes.contains(.jpeg))
        #expect(opened.document.colorMode == .cmyk && opened.document.bitDepth == .eight)
        #expect(opened.document.cmykProfile?.bytes == original.cmykProfile?.bytes)
        #expect(!opened.canSaveInPlace && SaveFormat(url: jpeg) == nil)
        let didSave = await withCheckedContinuation { done in
            DocumentActions.write(opened, to: native, format: .chroma) { done.resume(returning: $0) }
        }
        #expect(didSave)
        #expect(opened.fileURL == native && opened.canSaveInPlace)
        let saved = try DocumentIO.read(from: native)
        #expect(saved.activeLayer?.inkRaster?.sample(at: .zero) == opened.document.activeLayer?.inkRaster?.sample(at: .zero))

        let target = Document(size: size, pixelFormat: .rgba16u)
        let destination = EditorSession(document: target, name: "Place", app: app, viewDefaults: defaults)
        let before = destination.history.current.id
        destination.placeImages(at: [jpeg], centeredAt: CGPoint(x: 8, y: 8))
        let placed = await eventually { destination.document.activeLayer?.name == "Press" }
        try #require(placed)
        let converted = try opened.document.convertedFromInksExactly(to: destination.document.colorProfile, mode: .rgb,
                                                                    depth: .sixteen, settings: app.colorSettings.conversion,
                                                                    preservesExtendedRGB: true)
        let actual = try #require(destination.document.activeLayer?.raster?.exact16Pixel(at: .zero))
        #expect(actual == converted.activeLayer?.raster?.exact16Pixel(at: .zero))
        destination.undo()
        #expect(destination.history.current.id == before)
        destination.redo()
        #expect(destination.document.activeLayer?.raster?.exact16Pixel(at: .zero) == actual)

        // Between documents with one profile the inks arrive as they are.
        opened.placeImages(at: [jpeg], centeredAt: CGPoint(x: 8, y: 8))
        try #require(await eventually { opened.document.layers.count == 2 })
        #expect(opened.document.activeLayer?.inkRaster?.sample(at: .zero) == imported.activeLayer?.inkRaster?.sample(at: .zero))
    }
}
