import ChromaCore
import ChromaRender
@testable import ChromaTestSupport
import Foundation
import Testing
@testable import ChromaTools
@testable import ChromaUI

@MainActor
@Test(arguments: [true, false])
func patternOverlayMoveFollowsLinkAndHistory(linked: Bool) throws {
    let tile = Pattern(name: "Bars", width: 2, height: 1, rgba8: Data([255, 0, 0, 255, 0, 0, 255, 255]))
    let overlay = PatternOverlayEffect(pattern: tile, linkWithLayer: linked)
    var layer = Layer.pixels("Pattern", buffer: PixelBuffer(width: 5, height: 4, fill: .white))
    layer.style = LayerStyle()
    layer.style?.patternOverlay = overlay
    let defaults = TestDefaults.make("pattern-overlay-move")
    let session = EditorSession(document: Document(size: IntSize(width: 12, height: 6), layers: [layer]),
                                name: "Pattern", app: AppModel(swatchDefaults: defaults), viewDefaults: defaults)
    session.setActiveTool(.move)
    let original = session.history.current.id
    #expect(session.activeTool.keyDown(.right, modifiers: [], session))
    let moved = session.history.current.id
    #expect(moved != original)
    let shifted = try #require(session.document.layer(layer.id)?.style?.patternOverlay)
    #expect(shifted.offset == SIMD2(linked ? 1 : 0, 0))
    #expect(shifted.fill.storage === overlay.fill.storage)
    let after = CPUComposite(session.document).pixel(at: IntPoint(x: 1, y: 0))
    #expect(after == (linked ? SIMD4(1, 0, 0, 1) : SIMD4(0, 0, 1, 1)))

    session.undo()
    #expect(session.history.current.id == original)
    #expect(session.document.layer(layer.id)?.style?.patternOverlay == overlay)
    session.redo()
    #expect(session.history.current.id == moved)
    session.setLocks(layer.id, [.position])
    let locked = session.history.current.id
    _ = session.activeTool.keyDown(.right, modifiers: [], session)
    #expect(session.history.current.id == locked)
}

@MainActor
@Test(arguments: [PixelFormat.rgba8, .rgba16u, .rgba32f])
func patternOverlayRasterizesWithMaskIntoNativePixels(format: PixelFormat) throws {
    let tile = Pattern(name: "Bars", width: 2, height: 1, rgba8: Data([255, 0, 0, 255, 0, 0, 255, 137]))
    let size = IntSize(width: 13, height: 7)
    var layer = Layer.pixels("Pattern", buffer: PixelBuffer(width: 8, height: 6, fill: .white),
                             at: IntPoint(x: 3, y: 1), format: format)
    layer.fillOpacity = 0
    layer.mask = LayerMask(size: IntSize(width: 7, height: 4), fill: 100, origin: IntPoint(x: 4, y: 2))
    layer.style = LayerStyle()
    layer.style?.patternOverlay = PatternOverlayEffect(pattern: tile, scale: 1.25, angle: 15)
    let defaults = TestDefaults.make("pattern-overlay-rasterize")
    let session = EditorSession(document: Document(size: size, pixelFormat: format, layers: [layer]),
                                name: "Pattern", app: AppModel(swatchDefaults: defaults), viewDefaults: defaults)
    let compositor = Compositor()
    let before = try compositor.samplePrecise(session.document, in: session.document.bounds).colors
    #expect(before.contains { $0.w > 0 })
    #expect(session.availability.rasterize == nil)
    session.rasterizeLayer(layer.id)
    #expect(session.document.activeLayer?.style == nil)
    #expect(session.document.activeLayer?.mask == nil)
    #expect(session.document.activeLayer?.raster?.surface.format == format)
    let after = try compositor.samplePrecise(session.document, in: session.document.bounds).colors
    let tolerance: Float = format == .rgba8 ? 0.006 : 0.00005
    #expect(zip(before, after).allSatisfy { a, b in (0..<4).allSatisfy { abs(a[$0] - b[$0]) < tolerance } })
    session.undo()
    #expect(session.document.activeLayer?.style == layer.style)
    session.redo()
    #expect(session.document.activeLayer?.style == nil)
}

@MainActor
private func overlaySession(_ layers: [Layer], _ format: PixelFormat = .rgba8) -> EditorSession {
    let defaults = TestDefaults.make("pattern-overlay")
    return EditorSession(document: Document(size: IntSize(width: 18, height: 18), pixelFormat: format, layers: layers),
                         name: "Pattern", app: AppModel(swatchDefaults: defaults), viewDefaults: defaults)
}

private func overlaid() -> Layer {
    var layer = Layer.pixels("Pattern", buffer: PixelBuffer(width: 9, height: 9, fill: .white), at: IntPoint(x: 3, y: 3))
    layer.style = LayerStyle()
    layer.style?.patternOverlay = PatternOverlayEffect(pattern: Pattern(name: "Bars", width: 2, height: 1, rgba8: Data([255, 0, 0, 255, 0, 0, 255, 255])), scale: 3)
    return layer
}

@MainActor
@Test func patternOverlayTurnsWithItsLayer() throws {
    let layer = overlaid(), session = overlaySession([layer])
    let before = CPUComposite(session.document)
    session.turnActiveLayer(.clockwise90)
    let after = CPUComposite(session.document)
    let box = try #require(session.document.activeLayer?.raster?.planeBounds())
    for (x, y) in [(0, 2), (4, 1), (8, 7)] {
        let a = after.pixel(at: IntPoint(x: box.x + 8 - y, y: box.y + x)), b = before.pixel(at: IntPoint(x: 3 + x, y: 3 + y))
        #expect((0..<4).allSatisfy { abs(a[$0] - b[$0]) < 0.0001 }, "\(x) \(y)")
    }
}

@MainActor
@Test func patternOverlayOfAGroupMovesWithIt() throws {
    var plain = overlaid()
    let style = plain.style
    plain.style = nil
    var group = Layer.group("Group", children: [plain])
    group.style = style
    let session = overlaySession([group])
    session.selectLayer(group.id)
    session.setActiveTool(.move)
    #expect(session.activeTool.keyDown(.right, modifiers: [], session))
    #expect(session.document.layer(group.id)?.style?.patternOverlay?.offset == SIMD2(1, 0))
    #expect(session.document.layer(plain.id)?.raster?.planeBounds()?.x == 4)
}

@MainActor
@Test(arguments: [LayerLocks.pixels, .transparency])
func patternOverlayStaysLiveOnALockedLayer(locks: LayerLocks) {
    var layer = overlaid()
    layer.locks = locks
    let session = overlaySession([layer])
    #expect(session.availability.rasterize(for: layer.id) == "Unlock pixels and transparency first.")
    session.rasterizeLayer(layer.id)
    #expect(session.document.layer(layer.id)?.style == layer.style && session.history.entries.count == 1)
}

/// A colored pattern put on a layer of a Grayscale document turns gray.
@MainActor
@Test func patternOverlayAddedInGrayscaleIsGray() throws {
    var plain = overlaid()
    let overlay = plain.style?.patternOverlay
    plain.style = nil
    var document = Document(size: IntSize(width: 18, height: 18), layers: [plain])
    document.convertColorMode(to: .grayscale, depth: .eight)
    let defaults = TestDefaults.make("pattern-overlay-gray")
    let session = EditorSession(document: document, name: "Gray", app: AppModel(swatchDefaults: defaults), viewDefaults: defaults)
    session.perform("Style") { doc in
        doc.updateLayer(plain.id) { $0.style = LayerStyle(); $0.style?.patternOverlay = overlay }
    }
    let pattern = try #require(session.document.layer(plain.id)?.style?.patternOverlay).pattern
    for x in 0..<2 {
        let pixel = pattern.premultipliedPixel(atX: x, y: 0)
        #expect(pixel.x == pixel.y && pixel.y == pixel.z && pixel.w == 1, "\(pixel)")
    }
}
