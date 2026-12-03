import AppKit
import ChromaCore
import ChromaIO
import ChromaTools
@testable import ChromaUI
import Foundation
import PrismColorApple
import PrismColorCatalog
import PrismColorCore
import Testing

@MainActor @Suite(.serialized) struct GrayProfileCommandTests {
    private func profile(_ id: String) throws -> WorkingColorProfile {
        let entry = try #require(ProfileCatalog.entry(id: id))
        guard case .available(let icc, _) = CatalogResolver(files: []).resolve(entry).availability else {
            throw ColorError("Expected catalog working profile")
        }
        return try WorkingColorProfile(bytes: icc.bytes, origin: .embedded)
    }

    private func session(_ profile: WorkingColorProfile, background: BackgroundContents = .transparent) -> EditorSession {
        AppModel().createDocument(.init(name: "Gray", size: .init(width: 320, height: 240), resolution: 72,
                                        workingProfile: profile, background: background, colorMode: .grayscale,
                                        bitDepth: .eight, pixelAspectRatio: .square))
    }

    private func stroke(_ session: EditorSession) -> IntPoint {
        session.setActiveTool(.brush)
        let event = ToolEvent(location: CGPoint(x: 110.5, y: 90.5))
        session.options.paint.brush.diameter = 220
        session.options.paint.brush.hardness = 1
        session.activeTool.mouseDown(event, session)
        session.activeTool.mouseUp(event, session)
        return event.pixel
    }

    private func assertGray(_ session: EditorSession, at point: IntPoint, code: UInt8) throws {
        let raster = try #require(session.document.activeLayer?.raster)
        let local = point - raster.offset
        let coordinate = TiledSurface.tileCoords(covering: IntRect(origin: local, size: .init(width: 1, height: 1)))
        let tile = try #require(coordinate.first.flatMap { raster.surface.tiles[$0] })
        let origin = TiledSurface.tileRect(try #require(coordinate.first)).origin
        let offset = ((local.y - origin.y) * Tile.size + local.x - origin.x) * 4
        #expect(tile.withUnsafeBytes { Array($0[offset..<offset + 4]) } == [code, code, code, 255])
    }

    private func transform(_ from: WorkingColorProfile, _ to: WorkingColorProfile) throws -> ColorConversion {
        try ColorConversion.make(from: AppleProfile(from.icc), to: AppleProfile(to.icc),
                                 options: .init(intent: .relativeColorimetric, blackPoint: .iso18619, policy: .chroma))
    }

    @Test func paintsSwatchesAndProjectsEditedCarrierColorsAndPaste() async throws {
        let gray = try profile("gray.gain-20")
        let session = session(gray)
        let red = RGBA(r: 1, g: 0, b: 0)
        let green = RGBA(r: 0, g: 1, b: 0)
        session.app.foregroundColor = red
        let fromChrome = try ICCConversion(from: WorkingColorProfile.sRGB.icc, to: gray.icc, intent: .relativeColorimetric)
        let redCode = UInt8((fromChrome.convert(SIMD4(1, 0, 0, 0)).x * 255).rounded())
        let point = stroke(session)
        session.endPendingToolEdits()
        try assertGray(session, at: point, code: redCode)

        let neutral = Float(128) / 255
        session.fillSelection(with: RGBA(r: neutral, g: neutral, b: neutral))
        try assertGray(session, at: point, code: 128)
        let carrier = try ICCConversion(from: gray.rgbRepresentation.icc, to: gray.icc, intent: .relativeColorimetric)
        let greenCode = UInt8((carrier.convert(SIMD4(0, 1, 0, 0)).x * 255).rounded())
        session.fillSelection(with: green)
        try assertGray(session, at: point, code: greenCode)

        // Exercise the commit's changed-tile projection independently of fill's color preflight.
        let id = try #require(session.document.activeLayerID)
        session.perform("Edit carrier samples") { document in
            document.updateLayer(id) { layer in
                layer.withPixels { $0.write(PixelBuffer(width: 1, height: 1, fill: green), atDocument: point) }
            }
        }
        try assertGray(session, at: point, code: greenCode)

        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        let neutralImage = PixelBuffer(width: 1, height: 1, fill: RGBA(r: neutral, g: neutral, b: neutral))
        let same = try #require(DocumentIO.encodePNG(neutralImage, workingProfile: gray))
        session.viewport.center = point.cgPoint
        pb.setData(same, forType: .png)
        await session.paste(from: pb)?.value
        try assertGray(session, at: point, code: 128)

        let redPNG = try #require(DocumentIO.encodePNG(PixelBuffer(width: 1, height: 1, fill: red), workingProfile: .sRGB))
        pb.clearContents()
        pb.setData(redPNG, forType: .png)
        await session.paste(from: pb)?.value
        let expectedPaste = try #require(try transform(.sRGB, gray).convert8([255, 0, 0]).first)
        try assertGray(session, at: point, code: expectedPaste)
    }

    @Test func assignAndConvertWaitForPaintAndUndoAndRedo() async throws {
        let dot = try profile("gray.gain-20")
        let gamma = try profile("gray.gamma22")
        let session = session(dot)
        session.app.foregroundColor = RGBA(r: 0.5, g: 0.5, b: 0.5)
        let point = stroke(session)
        try #require(session.activeTool.hasPendingState)
        session.assignGrayProfile(gamma)
        try await waitForDocumentConversion(session)
        #expect(session.document.colorProfile == gamma.assigned())
        #expect(session.history.currentIndex == 2)
        let paint = try #require(session.document.activeLayer?.raster?.pixel(atDocument: point))
        let version = session.document.activeLayer?.raster?.surface.tiles[.init(x: 0, y: 0)]?.version
        session.undo()
        #expect(session.document.colorProfile.bytes == dot.bytes)
        #expect(session.document.activeLayer?.raster?.surface.tiles[.init(x: 0, y: 0)]?.version == version)
        session.redo()
        #expect(session.document.colorProfile.bytes == gamma.bytes)
        #expect(session.document.activeLayer?.raster?.pixel(atDocument: point) == paint)

        session.convertGrayProfile(to: dot)
        try await waitForDocumentConversion(session)
        let code = try #require(try transform(gamma, dot).convert8([UInt8((paint.x * 255).rounded())]).first)
        try assertGray(session, at: point, code: code)
        #expect(session.history.currentIndex == 3 && session.history.current.name == "Convert to Profile")
        session.undo()
        #expect(session.document.colorProfile.bytes == gamma.bytes)
        #expect(session.document.activeLayer?.raster?.pixel(atDocument: point) == paint)
        session.redo()
        try assertGray(session, at: point, code: code)
    }

    @Test func convertsRGBAndGrayWithOneHistoryEntryPerMode() async throws {
        let gray = try profile("gray.gain-20")
        let session = AppModel().createDocument(.init(size: .init(width: 320, height: 240), background: .transparent))
        session.app.foregroundColor = RGBA(r: 1, g: 0, b: 0)
        let point = stroke(session)
        try #require(session.activeTool.hasPendingState)
        session.convertGrayMode(to: .grayscale, depth: .eight, profile: gray)
        try await waitForDocumentConversion(session)
        let code = try #require(try transform(.sRGB, gray).convert8([255, 0, 0]).first)
        try assertGray(session, at: point, code: code)
        #expect(session.document.colorProfile.bytes == gray.bytes && session.history.currentIndex == 2)
        session.undo()
        #expect(session.document.colorMode == .rgb && session.history.currentIndex == 1)
        #expect(session.document.activeLayer?.raster?.pixel(atDocument: point) == SIMD4<Float>(1, 0, 0, 1))
        session.redo()
        try assertGray(session, at: point, code: code)

        session.convertGrayMode(to: .rgb, depth: .eight, profile: .displayP3)
        try await waitForDocumentConversion(session)
        #expect(session.document.colorMode == .rgb && session.document.colorProfile == .displayP3)
        let expected = try transform(gray, .displayP3).convert8([code])
        let output = SIMD4(Float(expected[0]) / 255, Float(expected[1]) / 255, Float(expected[2]) / 255, 1)
        #expect(session.document.activeLayer?.raster?.pixel(atDocument: point) == output)
        session.undo()
        try assertGray(session, at: point, code: code)
        session.redo()
        #expect(session.document.activeLayer?.raster?.pixel(atDocument: point) == output)
    }

    @Test func cancellationNewerEditsAndRefusedProfilesAreAtomic() async throws {
        let gray = try profile("gray.gain-20")
        let target = try profile("gray.gamma22")
        let session = session(gray, background: .white)
        #expect(throws: ColorError.self) { try session.document.assigningGrayProfile(.sRGB) }
        #expect(throws: ColorError.self) { try session.document.convertingGrayProfile(to: .sRGB) }
        session.assignGrayProfile(.sRGB)
        session.convertGrayProfile(to: .sRGB)
        #expect(!session.isConvertingMode && session.history.currentIndex == 0)
        #expect(session.statusMessage?.localizedCaseInsensitiveContains("gray") == true)

        session.convertGrayProfile(to: target)
        session.cancelGrayProfileConversion()
        try await waitForDocumentConversion(session)
        #expect(session.document.colorProfile.bytes == gray.bytes && session.history.currentIndex == 0)
        session.convertGrayMode(to: .rgb, depth: .eight)
        session.newLayer()
        try await waitForDocumentConversion(session)
        #expect(session.document.colorProfile.bytes == gray.bytes && session.history.currentIndex == 1)
        #expect(session.document.colorMode == .grayscale && session.document.layers.count == 2)
    }

    @Test func templatesRetainTheGrayICC() throws {
        let gray = try profile("gray.gain-20")
        var template = DocumentTemplate(name: "Gray", width: 12, height: 12, resolution: 72, colorMode: .grayscale)
        template.workingProfile = gray
        let restored = try JSONDecoder().decode(DocumentTemplate.self, from: JSONEncoder().encode(template))
        #expect(restored.workingProfile == gray)
        #expect(session(restored.workingProfile).document.colorProfile == gray)
    }
}


@MainActor func waitForDocumentConversion(_ session: EditorSession) async throws {
    let end = ContinuousClock.now + .seconds(180)
    while session.isConvertingMode && ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(5)) }
    try #require(!session.isConvertingMode)
}
