import ChromaCore
import ChromaIO
import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Foundation
import Testing

@MainActor @Suite struct Exact16RedEyeTests {
    private let pupil = IntPoint(x: 22, y: 23)
    private let hidden = IntPoint(x: 23, y: 23)
    private let catchlight = IntPoint(x: 21, y: 23)
    private let input = SIMD4<UInt16>(44017, 29413, 24019, 7)
    private let hiddenWords = SIMD4<UInt16>(60457, 5723, 41, 0)
    private let highlightWords = SIMD4<UInt16>(61713, 62117, 62411, 27197)
    private let strength: UInt8 = 183

    @Test func boxAndReleasedSaveKeepNativeWordPrecision() async throws {
        let s = makeSession()
        let before = try #require(s.document.activeLayer?.raster)
        let tool = s.activeTool
        #expect(tool.id == .redEye)
        let start = event(IntPoint(x: 14, y: 15)), end = event(IntPoint(x: 30, y: 31))
        tool.mouseDown(start, s)
        // Repeated drags only update the bounds. They never apply the effect.
        for i in 0..<120 { tool.mouseDragged(i.isMultiple(of: 2) ? end : start, s) }
        #expect(s.document.activeLayer?.raster?.surface.storageRevision == before.surface.storageRevision)
        tool.mouseUp(end, s)
        try #require(tool.hasPendingState)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).chroma")
        defer { try? FileManager.default.removeItem(at: url) }
        let saved = await withCheckedContinuation { continuation in
            DocumentActions.write(s, to: url, format: .chroma) { continuation.resume(returning: $0) }
        }
        try #require(saved)
        let reopened = try DocumentIO.read(from: url)
        let after = try #require(s.document.activeLayer?.raster)
        let actual = try #require(after.exact16Pixel(at: pupil))
        let expected = reference(input)
        for channel in 0..<4 { #expect(abs(Int(actual[channel]) - Int(expected[channel])) <= 1) }
        #expect(reopened.activeLayer?.raster?.exact16Pixel(at: pupil) == actual)
        #expect(after.exact16Pixel(at: hidden) == hiddenWords)
        #expect(after.exact16Pixel(at: catchlight) == highlightWords)
        let other = TileCoord(x: 1, y: 0)
        #expect(after.surface.tiles[other]?.version == before.surface.tiles[other]?.version)
        #expect(after.surface.tiles[other]?.storage === before.surface.tiles[other]?.storage)
        #expect(s.history.entries.count == 2)
        s.undo()
        #expect(s.document.activeLayer?.raster?.exact16Pixel(at: pupil) == input)
        s.redo()
        #expect(s.document.activeLayer?.raster?.exact16Pixel(at: pupil) == actual)
    }

    @Test func escapeAndCommandsDiscardTheUnreleasedBox() throws {
        let s = makeSession()
        let tool = s.activeTool
        let start = event(IntPoint(x: 14, y: 15)), end = event(IntPoint(x: 30, y: 31))
        let before = try #require(s.document.activeLayer?.raster)
        tool.mouseDown(start, s)
        tool.mouseDragged(end, s)
        #expect(tool.hasPendingState)
        #expect(tool.keyDown(.escape, modifiers: [], s))
        #expect(s.history.entries.count == 1)
        tool.mouseDown(start, s)
        tool.mouseDragged(end, s)
        s.newLayer()
        #expect(!tool.hasPendingState)
        #expect(s.history.entries.count == 2)
        #expect(s.document.layers.compactMap(\.raster).contains { $0.surface.storageRevision == before.surface.storageRevision })
    }

    private func makeSession() -> EditorSession {
        let size = IntSize(width: 270, height: 48)
        var raster = RasterContent(format: .rgba16u)
        raster.editExact16(in: IntRect(size: size)) { p, _ in
            if p == pupil { return input }
            if p == hidden { return hiddenWords }
            return highlightWords
        }
        let layer = Layer(name: "Exact pixels", content: .pixels(raster))
        var doc = Document(size: size, pixelFormat: .rgba16f, layers: [layer])
        var mask = GrayBuffer(size: size)
        mask[pupil.x, pupil.y] = strength
        doc.selection = Selection(mask: mask)
        let s = EditorSession(document: doc, name: "Red Eye", app: AppModel())
        s.setActiveTool(.redEye)
        s.options.paint.redEyeDarkenAmount = 0.37
        return s
    }

    private func reference(_ original: SIMD4<UInt16>) -> SIMD4<UInt16> {
        let straight = SIMD4<Double>(original) / 65535
        let excess = straight.x - max(straight.y, straight.z)
        let dominance = excess / straight.x
        let weight = min(1, (dominance - 0.24) * 6) * min(1, (excess - 0.08) * 10)
        let k = weight * Double(strength) / 255
        let gray = (0.5 * (straight.y + straight.z) + 0.1 * excess) * (1 - 0.37)
        let color = straight * (1 - k) + SIMD4(gray, gray, gray, straight.w) * k
        return SIMD4<UInt16>(clamping: SIMD4<Int>((color * 65535).rounded(.toNearestOrAwayFromZero)))
    }

    private func event(_ point: IntPoint) -> ToolEvent { ToolEvent(location: point.cgPoint) }
}
