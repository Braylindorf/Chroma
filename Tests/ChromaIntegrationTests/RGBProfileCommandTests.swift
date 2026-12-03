import AppKit
import ChromaCore
import ChromaIO
import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Foundation
import PrismColorApple
import PrismColorCatalog
import PrismColorCore
import Testing

@MainActor @Suite(.serialized) struct RGBProfileCommandTests {
    private func catalog(_ id: String) throws -> WorkingColorProfile {
        let entry = try #require(ProfileCatalog.entry(id: id))
        guard case .available(let icc, _) = CatalogResolver(files: []).resolve(entry).availability else {
            throw ColorError("Expected catalog working profile")
        }
        return try WorkingColorProfile(bytes: icc.bytes, origin: .embedded)
    }

    private func finish(_ session: EditorSession) async throws {
        let end = ContinuousClock.now + .seconds(180)
        while session.isConvertingMode && ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(5)) }
        try #require(!session.isConvertingMode)
    }

    @Test func assignWaitsForPendingPaintAndKeepsNumbersThroughUndoRedo() async throws {
        let session = AppModel().createDocument(.init(size: .init(width: 320, height: 240), background: .transparent))
        let event = ToolEvent(location: CGPoint(x: 110.5, y: 90.5))
        session.setActiveTool(.brush)
        session.foregroundColor = RGBA(r: 0.17, g: 0.58, b: 0.79)
        session.options.paint.brush.diameter = 220
        session.activeTool.mouseDown(event, session)
        session.activeTool.mouseUp(event, session)
        try #require(session.activeTool.hasPendingState)
        let profile = try catalog("rgb.prophoto")
        session.assignRGBProfile(profile)
        try await finish(session)
        #expect(session.history.currentIndex == 2)
        #expect(session.history.current.name == "Assign Profile")
        #expect(session.document.colorProfile.digest == profile.digest)
        #expect(session.document.colorProfile.origin == .assigned)
        let tile = try #require(session.document.activeLayer?.raster?.surface.tiles[TileCoord(x: 0, y: 0)])
        #expect(session.document.activeLayer?.raster?.pixel(atDocument: event.pixel).w == 1)
        session.undo()
        #expect(session.document.colorProfile == .sRGB)
        #expect(session.document.activeLayer?.raster?.surface.tiles[TileCoord(x: 0, y: 0)]?.version == tile.version)
        session.redo()
        #expect(session.document.colorProfile.digest == profile.digest)
        #expect(session.document.activeLayer?.raster?.surface.tiles[TileCoord(x: 0, y: 0)]?.version == tile.version)
    }

    @Test func convertChangesBrushAndAuthoredColorsTogether() async throws {
        let color = RGBA(r: 0.17, g: 0.58, b: 0.79)
        let size = IntSize(width: 320, height: 240)
        let pixels = Layer.pixels("Paint", format: .rgba8)
        var fill = Layer(name: "Fill", content: .solidColor(color))
        var style = LayerStyle()
        var overlay = GradientOverlayEffect()
        overlay.gradient = .twoColor(color, color.withAlpha(0))
        style.gradientOverlay = overlay
        fill.style = style
        let group = Layer.artboard("Group", Artboard(rect: IntRect(size: size), background: .color(color)), children: [fill])
        let text = Layer(name: "Text", content: .text(.init(string: "Proof", color: color), rendered: .init(format: .rgba8)))
        let shape = Layer(name: "Shape", content: .shape(.init(kind: .rectangle(cornerRadius: 0), rect: .zero, fill: color, stroke: color),
                                                         rendered: .init(format: .rgba8)))
        var map = GradientMapParams()
        map.gradient = overlay.gradient
        let adjustment = Layer(name: "Map", content: .adjustment(.gradientMap(map)))
        let document = Document(size: size, layers: [group, text, shape, adjustment, pixels])
        let session = EditorSession(document: document, name: "Conversion", app: AppModel())
        let event = ToolEvent(location: CGPoint(x: 90.5, y: 60.5))
        session.setActiveTool(.brush)
        session.foregroundColor = color
        session.options.paint.brush.diameter = 220
        session.activeTool.mouseDown(event, session)
        session.activeTool.mouseUp(event, session)
        try #require(session.activeTool.hasPendingState)

        let target = try catalog("rgb.prophoto")
        let options = ConversionOptions(intent: .relativeColorimetric, blackPoint: .iso18619, policy: .chroma)
        #expect(try ColorConversion.preflight(from: document.colorProfile.icc, to: target.icc, options: options) == .owned(.chroma))
        let toProfile = try ColorConversion.make(from: AppleProfile(document.colorProfile.icc), to: AppleProfile(target.icc), options: options)
        let reference = try toProfile.convert([color.r, color.g, color.b])
        let expected = RGBA(r: reference[0], g: reference[1], b: reference[2])

        session.convertRGBProfile(to: target)
        try await finish(session)
        #expect(session.history.currentIndex == 2)
        #expect(session.history.current.name == "Convert to Profile")
        #expect(session.document.colorProfile.digest == target.digest)
        guard case .solidColor(let converted) = try #require(session.document.layer(fill.id)).content,
              case .text(let type, _) = try #require(session.document.layer(text.id)).content,
              case .shape(let geometry, _) = try #require(session.document.layer(shape.id)).content,
              case .adjustment(.gradientMap(let mapping)) = try #require(session.document.layer(adjustment.id)).content else {
            Issue.record("Expected editable layers after conversion")
            return
        }
        #expect(converted == expected)
        #expect(session.document.layer(group.id)?.artboard?.background == .color(expected))
        #expect(type.color == expected)
        #expect(geometry.fill == expected && geometry.stroke == expected)
        #expect(mapping.gradient.stops.last?.color == expected.withAlpha(0))
        #expect(session.document.layer(fill.id)?.style?.gradientOverlay?.gradient.stops.last?.color == expected.withAlpha(0))
        let newPixel = try #require(session.document.activeLayer?.raster?.pixel(atDocument: event.pixel))
        #expect(newPixel.w == 1)
        for c in 0..<3 { #expect(abs(newPixel[c] - expected.simd[c]) < 0.009) }
        session.undo()
        #expect(session.document.colorProfile == .sRGB && session.history.currentIndex == 1)
        #expect(session.document.activeLayer?.raster?.pixel(atDocument: event.pixel) != newPixel)
        session.redo()
        #expect(session.document.colorProfile.digest == target.digest)
        #expect(session.document.activeLayer?.raster?.pixel(atDocument: event.pixel) == newPixel)
    }

    @Test func cancellationAndNewerEditsKeepTheCurrentDocument() async throws {
        let session = AppModel().createDocument(.init(size: .init(width: 640, height: 480)))
        let target = try catalog("rgb.prophoto")
        session.convertRGBProfile(to: target)
        session.cancelRGBProfileConversion()
        try await finish(session)
        #expect(session.document.colorProfile == .sRGB && session.history.currentIndex == 0)
        session.convertRGBProfile(to: target)
        session.newLayer()
        try await finish(session)
        #expect(session.document.colorProfile == .sRGB && session.history.currentIndex == 1)
        #expect(session.document.layers.count == 2)
    }

    @Test func refusedProfilesFailInTheEngineAndAtDispatch() throws {
        let session = AppModel().createDocument(.init(size: .init(width: 8, height: 8), bitDepth: .thirtyTwo))
        let nonlinear = try catalog("rgb.prophoto")
        #expect(throws: ColorError.self) { try session.document.assigningRGBProfile(nonlinear) }
        #expect(throws: ColorError.self) { try session.document.convertingRGBProfile(to: nonlinear) }
        session.assignRGBProfile(nonlinear)
        session.convertRGBProfile(to: nonlinear)
        #expect(!session.isConvertingMode && session.history.currentIndex == 0)
        #expect(session.document.colorProfile == .sRGB)
        #expect(session.statusMessage?.contains("linear RGB") == true)
    }

    @Test func placementAndPasteConvertFromTheSourceProfile() async throws {
        let working = try catalog("rgb.prophoto")
        let patch = RGBA(r: 0.65, g: 0.43, b: 0.22)
        let image = PixelBuffer(width: 12, height: 12, fill: patch)
        let source = Document(size: image.size, colorProfile: .displayP3, background: patch)
        let destination = Document(size: .init(width: 64, height: 64), workingProfile: working, background: nil)
        let reference = try #require(patch.cgColor(in: source.colorSpace)
            .converted(to: destination.colorSpace, intent: .relativeColorimetric, options: nil)?.components)
        let session = EditorSession(document: destination, name: "Placement", app: AppModel())
        await session.placeImage(source, named: "Imported", centeredAt: CGPoint(x: 32, y: 32))?.value
        let placed = try #require(session.document.activeLayer?.raster)
        let placedPixel = placed.pixel(atDocument: .init(x: 32, y: 32))

        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        let encoded = try #require(DocumentIO.encodePNG(image, workingProfile: source.colorProfile))
        clipboard.setData(encoded, forType: .png)
        await session.paste(from: clipboard)?.value
        let pasted = try #require(session.document.activeLayer?.raster)
        let pastedPixel = pasted.pixel(atDocument: pasted.offset)
        for c in 0..<3 {
            #expect(abs(placedPixel[c] - Float(reference[c])) < 0.01)
            #expect(abs(pastedPixel[c] - Float(reference[c])) < 0.01)
        }
        #expect(placedPixel.w == 1 && pastedPixel.w == 1)
        #expect(session.document.colorProfile == working)
    }

    @Test func legacyTemplateKeepsItsNumbersAndNewTemplatesCarryExactBytes() throws {
        let fixture = try #require(Bundle.module.url(forResource: "LegacyAdobeRGB", withExtension: "json", subdirectory: "Fixtures"))
        var legacy = try JSONDecoder().decode(DocumentTemplate.self, from: Data(contentsOf: fixture))
        #expect(legacy.workingProfile == .adobeRGB)
        let expected = RGBA(r: 17.0 / 255, g: 137.0 / 255, b: 239.0 / 255)
        #expect(legacy.customBackground == expected)
        let custom = try catalog("rgb.prophoto")
        legacy.workingProfile = custom
        let restored = try JSONDecoder().decode(DocumentTemplate.self, from: JSONEncoder().encode(legacy))
        #expect(restored.workingProfile == custom)
        let spec = NewDocumentSpec(name: restored.name, size: .init(width: restored.width, height: restored.height),
                                   resolution: restored.resolution, workingProfile: restored.workingProfile,
                                   background: .custom(restored.customBackground), colorMode: .rgb, bitDepth: .eight,
                                   pixelAspectRatio: .square)
        let session = AppModel().createDocument(spec)
        #expect(session.document.colorProfile.bytes == custom.bytes)
        let painted = try #require(session.document.activeLayer?.raster?.pixel(atDocument: .zero))
        for i in 0..<4 { #expect(abs(painted[i] - expected.simd[i]) < 0.00001) }
    }
}
