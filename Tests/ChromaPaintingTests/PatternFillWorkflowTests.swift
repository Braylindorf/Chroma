import AppKit
import ChromaCore
@testable import ChromaTestSupport
import Foundation
@testable import ChromaTools
@testable import ChromaUI
import Testing

@MainActor
@Test func patternFillNudgeUndoRedoAndLockedNoOp() throws {
    let pattern = Pattern(name: "Cells", width: 2, height: 1, rgba8: Data([255, 0, 0, 255, 0, 0, 255, 255]))
    let fill = PatternFill(pattern: pattern)
    var layer = Layer(name: "Pattern", content: .patternFill(fill))
    layer.mask = LayerMask(size: IntSize(width: 4, height: 3), fill: 255)
    let defaults = TestDefaults.make("pattern-fill")
    let app = AppModel(swatchDefaults: defaults)
    let doc = Document(size: IntSize(width: 12, height: 6), layers: [layer])
    let session = EditorSession(document: doc, name: "Pattern Fill", app: app, viewDefaults: defaults)
    session.setActiveTool(.move)
    let first = session.history.current.id
    #expect(session.activeTool.keyDown(.right, modifiers: [], session))
    let moved = session.history.current.id
    #expect(moved != first)
    guard case .patternFill(let edited)? = session.document.layer(layer.id)?.content else {
        Issue.record("Nudge should retain a live fill")
        return
    }
    #expect(edited.offset == SIMD2(1, 0))
    #expect(edited.storage === fill.storage)
    #expect(session.document.layer(layer.id)?.mask?.origin.x == 1)
    session.undo()
    #expect(session.history.current.id == first)
    session.redo()
    #expect(session.history.current.id == moved)
    session.setLocks(layer.id, [.position])
    let locked = session.history.current.id
    #expect(session.activeTool.keyDown(.right, modifiers: [], session))
    #expect(session.history.current.id == locked)
}

/// Rasterize and Apply Layer Mask keep the pixels on the canvas, in the document's depth.
@MainActor
@Test(arguments: [PixelFormat.rgba8, .rgba16u, .rgba32f])
func patternFillRasterizesAndAppliesItsMask(format: PixelFormat) throws {
    let pattern = Pattern(name: "Cells", width: 3, height: 1, rgba8: Data([255, 0, 0, 255, 0, 128, 255, 200, 9, 9, 9, 0]))
    var layer = Layer(name: "Pattern", content: .patternFill(PatternFill(pattern: pattern, scale: 1.5, angle: 20)))
    let size = IntSize(width: 24, height: 13)
    layer.mask = LayerMask(size: size, fill: 137)
    let defaults = TestDefaults.make("pattern-fill")
    let session = EditorSession(document: Document(size: size, pixelFormat: format, layers: [layer]), name: "Pattern Fill",
                                app: AppModel(swatchDefaults: defaults), viewDefaults: defaults)
    let before = CPUComposite(session.document)
    let tolerance: Float = format == .rgba8 ? 0.008 : 0.00003
    func check() {
        let now = CPUComposite(session.document)
        for point in [IntPoint(x: 0, y: 0), IntPoint(x: 11, y: 7), IntPoint(x: 23, y: 12)] {
            let a = now.pixel(at: point), b = before.pixel(at: point)
            #expect((0..<4).allSatisfy { abs(a[$0] - b[$0]) <= tolerance })
        }
    }
    let row = try #require(session.layerRows.row(layer.id))
    let titles = LayerMenus.layer(row, session: session, rename: {}).items.map(\.title)
    #expect(titles.contains("Rasterize Layer") && titles.contains("Apply Layer Mask"))
    session.rasterizeLayer(layer.id)
    #expect(session.document.layer(layer.id)?.raster?.surface.format == format)
    check()
    session.undo()
    session.applyMask(layer.id)
    #expect(session.document.layer(layer.id)?.raster?.surface.format == format)
    #expect(session.document.layer(layer.id)?.mask == nil)
    check()
    session.undo()
    session.setLocks(layer.id, [.pixels])
    #expect(session.availability.rasterize(for: layer.id) == "Unlock pixels and transparency to rasterize the pattern fill.")
}

@MainActor
private func patternSession(_ fill: PatternFill, size: IntSize) -> (EditorSession, LayerID) {
    let layer = Layer(name: "Pattern", content: .patternFill(fill))
    let app = AppModel(swatchDefaults: TestDefaults.make("pattern-fill"))
    return (EditorSession(document: Document(size: size, layers: [layer]), name: "Pattern Fill", app: app,
                          viewDefaults: TestDefaults.make("pattern-fill-view")), layer.id)
}

private let bars = Pattern(name: "Bars", width: 2, height: 1, rgba8: Data([255, 0, 0, 255, 0, 0, 255, 255]))

@MainActor
@Test func aPatternDragOnlySimplifiesTheCanvasUntilRelease() throws {
    let original = PatternFill(pattern: bars, scale: 0.75, angle: 30)
    let (session, id) = patternSession(original, size: IntSize(width: 640, height: 480))
    session.viewport.zoom = 0.25
    func stored(in document: Document) -> PatternFill? {
        guard case .patternFill(let fill) = document.layer(id)?.content else { return nil }
        return fill
    }
    var displayed: PatternFill?
    session.onInvalidate = { [weak session] _ in
        if case .patternFill(let fill) = session?.canvasDocument.layer(id)?.content { displayed = fill }
    }
    var edited = original
    edited.scale = 0.8
    session.updatePatternFill(id, edited, commit: false)
    let draft = try #require(displayed)
    #expect(!draft.sampler(footprint: 4).averages && draft.sampler().turn == nil)
    #expect(draft.storage === original.storage && draft.scale == edited.scale)
    #expect(stored(in: session.document) == edited)
    #expect(stored(in: session.committedDocument) == original)
    session.updatePatternFill(id, edited, commit: true)
    #expect(displayed == edited)
    #expect(stored(in: session.committedDocument) == edited)
    session.undo()
    #expect(displayed == original)
}

@MainActor
@Test func patternFillUnlinkedHasNothingToMove() {
    let (session, _) = patternSession(PatternFill(pattern: bars, linkWithLayer: false), size: IntSize(width: 12, height: 6))
    session.setActiveTool(.move)
    _ = session.activeTool.keyDown(.right, modifiers: [], session)
    #expect(session.history.entries.count == 1)
}

@MainActor
@Test func patternFillTurnsWithItsLayer() throws {
    let (session, id) = patternSession(PatternFill(pattern: bars, scale: 3), size: IntSize(width: 18, height: 18))
    let before = CPUComposite(session.document)
    session.turnActiveLayer(.clockwise90)
    #expect(session.document.layer(id)?.kind == .patternFill)
    let after = CPUComposite(session.document)
    for point in [IntPoint(x: 1, y: 4), IntPoint(x: 4, y: 1), IntPoint(x: 10, y: 16)] {
        let a = after.pixel(at: IntPoint(x: 17 - point.y, y: point.x)), b = before.pixel(at: point)
        #expect((0..<4).allSatisfy { abs(a[$0] - b[$0]) < 0.0001 })
    }
    #expect(after.pixel(at: IntPoint(x: 1, y: 4)) != before.pixel(at: IntPoint(x: 1, y: 4)))
}

@MainActor
@Test func patternFillWandPicksItsBars() {
    let (session, _) = patternSession(PatternFill(pattern: bars, scale: 4, offset: SIMD2(1, 0)), size: IntSize(width: 17, height: 5))
    session.options.selection.wandTolerance = 10
    session.options.selection.antiAlias = false
    session.setActiveTool(.magicWand)
    let click = ToolEvent(location: CGPoint(x: 1, y: 2))
    session.activeTool.mouseDown(click, session)
    session.activeTool.mouseUp(click, session)
    // An enlarged tile shows its red texel in column 1. The neighbors are already part blue.
    #expect(session.document.selection?.bounds == IntRect(x: 1, y: 0, width: 1, height: 5))
}

/// The Layers panel draws the pattern as it lies on the canvas, and draws it again when it changes.
@MainActor
@Test func patternFillShowsInItsRow() async throws {
    let (session, id) = patternSession(PatternFill(pattern: bars, scale: 10), size: IntSize(width: 40, height: 20))
    func key() throws -> ThumbnailKey { try #require(session.layerRows.row(id)?.thumbnails.layer, "no picture") }
    let row = try #require(session.layerRows.row(id)), first = try key()
    let image = try #require(await ThumbnailRenderer.render(layer: row.layer, key: first, colorSpace: row.colorSpace))
    let picture = NSBitmapImageRep(cgImage: image)
    // Columns 10 and 20 of the canvas show the blue and the red texel.
    let blue = try #require(picture.colorAt(x: image.width / 4, y: 2)), red = try #require(picture.colorAt(x: image.width / 2, y: 2))
    #expect(red.redComponent > 0.8 && red.blueComponent < 0.3 && blue.blueComponent > 0.8 && blue.redComponent < 0.3)
    session.perform("Scale") { $0.updateLayer(id) { $0.content = .patternFill(PatternFill(pattern: bars, scale: 5)) } }
    #expect(try key() != first)
}
