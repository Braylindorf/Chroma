import AppKit
import ChromaCore
import ChromaIO
@testable import ChromaTestSupport
@testable import ChromaUI
import Testing

@MainActor @Suite struct Exact16CopyMergedTests {
    @Test(arguments: [ColorMode.rgb, .lab])
    func copyMergedWeightsFinalCoverageBeforeEncoding(mode: ColorMode) throws {
        let size = IntSize(width: 520, height: 7)
        let point = IntPoint(x: 10, y: 2)
        let clear = IntPoint(x: 12, y: 2)
        let hidden = SIMD4<UInt16>(56117, 52331, 9337, 0)
        let behind = SIMD4<UInt16>(41903, 63137, 8131, 12737)
        let front = SIMD4<UInt16>(64001, 9181, 55113, 31137)
        let rect = IntRect(origin: point, size: IntSize(width: 1, height: 1))
        var lower = RasterContent(format: .rgba16u)
        lower.editExact16(in: rect) { _, _ in behind }
        lower.editExact16(in: IntRect(origin: clear, size: rect.size)) { _, _ in hidden }
        var upper = RasterContent(format: .rgba16u)
        upper.editExact16(in: rect) { _, _ in front }
        let base = Layer(name: "Below", content: .pixels(lower))
        var top = Layer(name: "Above", content: .pixels(upper))
        top.opacity = 0.69327
        var document = Document(size: size, pixelFormat: .rgba16f, layers: [base, top])
        document.colorMode = mode
        var mask = GrayBuffer(size: size)
        mask[point.x, point.y] = 143
        mask[clear.x, clear.y] = 255
        document.selection = Selection(mask: mask)
        let defaults = TestDefaults.make(#function)
        let session = EditorSession(document: document, name: "Copy Merged", app: AppModel(swatchDefaults: defaults), viewDefaults: defaults)
        let entry = session.history.current.id
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        #expect(session.inkReason(.copyMerged) == nil)
        session.copy(merged: true, to: board)
        try #require(board.string(forType: EditorSession.exact16ClipboardType) != nil)
        let png = try #require(board.data(forType: .png))
        let decoded = try #require(try DocumentIO.decodeExact16Clipboard(png))
        #expect(decoded.size == IntSize(width: 3, height: 1))
        let raster = try #require(decoded.activeLayer?.raster)
        let encoded = try #require(raster.exact16Pixel(at: .zero))
        let a = Double(front.w) / 65535 * Double(top.opacity)
        let rest = Double(behind.w) / 65535 * (1 - a)
        for c in 0..<3 {
            let expected = (Double(front[c]) * a + Double(behind[c]) * rest) / (a + rest)
            #expect(abs(Int(encoded[c]) - Int(expected.rounded())) <= 1)
        }
        #expect(abs(Int(encoded.w) - Int(((a + rest) * (143.0 / 255) * 65535).rounded())) <= 1)
        #expect(raster.exact16Pixel(at: IntPoint(x: 1, y: 0)) == .zero)
        #expect(raster.exact16Pixel(at: IntPoint(x: 2, y: 0)) == .zero)
        let coord = TileCoord(x: 0, y: 0)
        let kept = try #require(session.document.layer(base.id)?.raster?.surface.tiles[coord])
        #expect(kept.storage === lower.surface.tiles[coord]?.storage)
        #expect(kept.version == lower.surface.tiles[coord]?.version)
        #expect(session.document.layer(base.id)?.raster?.exact16Pixel(at: clear) == hidden)
        #expect(session.history.current.id == entry)
    }
}
