import ChromaCore
import ChromaIO
import ChromaTools
@testable import ChromaUI
import Foundation
import Testing

@MainActor @Suite struct Exact16DefaultTests {
    @Test(arguments: [ColorMode.rgb, .grayscale])
    func fileOpenUsesWordStorage(mode: ColorMode) throws {
        let app = AppModel()
        let size = IntSize(width: 8, height: 8)
        let fixture = app.createDocument(NewDocumentSpec(size: size, colorMode: mode, bitDepth: .sixteen))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("exact16-open-\(UUID()).psd")
        defer { try? FileManager.default.removeItem(at: url) }
        try DocumentIO.writePSD(fixture.document, flattened: PixelBuffer(size: size), to: url)
        let opened = try app.open(url)
        #expect(opened.document.pixelFormat == .rgba16u && opened.document.colorMode == mode)
        #expect(opened.document.activeLayer?.raster?.surface.format == .rgba16u)
    }

    @Test(arguments: [ColorMode.rgb, .grayscale])
    func fileNewUsesWordStorage(mode: ColorMode) {
        let app = AppModel()
        let session = app.createDocument(NewDocumentSpec(size: IntSize(width: 8, height: 8), colorMode: mode, bitDepth: .sixteen))
        #expect(session.document.pixelFormat == .rgba16u)
        #expect(session.document.activeLayer?.raster?.surface.format == .rgba16u)
    }

    @Test(arguments: [ColorMode.rgb, .grayscale], [PixelFormat.rgba8, .rgba32f])
    func modeChangeWidensRastersAndLayerMasks(mode: ColorMode, from sourceFormat: PixelFormat) throws {
        let size = IntSize(width: 4, height: 4)
        var document = Document(size: size, pixelFormat: sourceFormat)
        let id = try #require(document.activeLayerID)
        document.updateLayer(id) { layer in
            layer.mask = LayerMask(size: size, fill: 53)
        }
        document.convertColorMode(to: mode, depth: .sixteen)
        #expect(document.colorMode == mode && document.pixelFormat == .rgba16u)
        #expect(document.activeLayer?.raster?.surface.format == .rgba16u)
        #expect(document.activeLayer?.mask?.is16Bit == true)
        #expect(document.activeLayer?.mask?.wordBuffer?.data == Array(repeating: UInt16(53) * 257, count: size.area))
    }

    @Test func compatibilityNewDocumentUsesTheDefaultForTheDepth() {
        let session = AppModel().createDocument(NewDocumentSpec(size: IntSize(width: 4, height: 4)), pixelFormat: .rgba16f)
        #expect(session.document.bitDepth == .sixteen)
        #expect(session.document.pixelFormat == .rgba16u)
        #expect(session.document.activeLayer?.raster?.surface.format == .rgba16u)
    }

    @Test func toolsAndCommandsUseActualExactRastersEvenWithHalfDefault() throws {
        let size = IntSize(width: 24, height: 25)
        var surface = TiledSurface(format: .rgba16u)
        let coord = TileCoord(x: 0, y: 0)
        _ = surface.editTileBytes(at: coord) { raw in
            raw.storeBytes(of: SIMD4<UInt16>(65535, 33, 17, 0), as: SIMD4<UInt16>.self)
            return true
        }
        let extent = IntRect(x: -4, y: -2, width: 20, height: 19)
        let layer = Layer(name: "Hidden samples", content: .pixels(.init(surface: surface, declaredExtent: extent)))
        let app = AppModel()
        let session = EditorSession(document: Document(size: size, pixelFormat: .rgba16f, layers: [layer]),
                                    name: "Mixed Raster Fixture", app: app)
        #expect(session.observedToolUnavailableReason(.patternStamp) == nil)
        let option = try ProfileOption.bytes(WorkingColorProfile.adobeRGB.bytes)
        #expect(ProfileGate.decide(option, action: .convert, subject: session.profileSubject).isAllowed)
        #expect(ProfileGate.decide(option, action: .assign, subject: session.profileSubject).isAllowed)
        #expect(session.observedToolUnavailableReason(.brush) == nil)
        #expect(session.profileCommandReason(.convert) == nil)
        #expect(session.profileCommandReason(.assign) == nil)
        #expect(session.inkReason(.clipboard) == nil)
        #expect(session.availability.needsPixelLayer == nil)
        let initial = session.history.current.id
        session.copy(merged: true)
        session.mergeVisible()
        let start = ToolEvent(location: CGPoint(x: 2, y: 2), timestamp: 0)
        let end = ToolEvent(location: CGPoint(x: 5, y: 6), timestamp: 0.1)
        session.endPendingToolEdits()
        #expect(session.history.current.id == initial)
        #expect(session.document.activeLayer?.raster?.surface.tiles[coord]?.version == surface.tiles[coord]?.version)

        #expect(PixelOps.copy(try #require(session.document.activeLayer?.raster), canvas: size, selection: nil) == nil)
        let cropped = ImageOps.crop(session.document, to: IntRect(x: 1, y: 1, width: 10, height: 10))
        #expect(cropped.activeLayer?.raster?.planeBounds() == IntRect(x: 0, y: 0, width: 10, height: 10))
        #expect(cropped.size == IntSize(width: 10, height: 10))
        #expect(cropped.activeLayer?.raster?.exact16Pixel(at: .zero) == .zero)
        let reframed = ImageOps.crop(session.document, to: IntRect(x: 1, y: 1, width: 10, height: 10), deletePixels: false)
        #expect(reframed.activeLayer?.raster?.planeBounds() == extent.offsetBy(dx: -1, dy: -1))
        #expect(reframed.activeLayer?.raster?.surface.tiles[coord]?.storage === surface.tiles[coord]?.storage)
        let move = ToolFactory.make(.move)
        move.mouseDown(start, session)
        move.mouseDragged(end, session)
        move.mouseUp(end, session)
        let translated = try #require(session.document.activeLayer?.raster)
        #expect(translated.planeBounds() == extent.offsetBy(dx: 3, dy: 4))
        #expect(translated.surface.tiles[coord]?.storage === surface.tiles[coord]?.storage)
        session.undo()
        #expect(session.document.activeLayer?.raster?.planeBounds() == extent)
    }
}
