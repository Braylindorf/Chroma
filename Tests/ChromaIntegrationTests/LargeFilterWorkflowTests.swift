import ChromaCore
import ChromaRender
import Testing
@testable import ChromaUI

@MainActor @Suite struct LargeFilterWorkflowTests {
    @Test func lastFilterGathersNativeColorAndMaskAcrossTheCanvas() throws {
        let size = IntSize(width: 16_401, height: 3)
        let left = IntPoint(x: 0, y: 1)
        let right = IntPoint(x: size.width - 1, y: 1)
        let before = SIMD4<Float>(1.231415, -0.281733, 0.1251234, 0.5)
        let from = SIMD4<Float>(2.872345, -0.981345, 0.329167, 0.75)
        var raster = RasterContent(format: .rgba32f)
        raster.writeFloatPixels([before], in: IntRect(origin: left, size: IntSize(width: 1, height: 1)), selection: nil)
        raster.writeFloatPixels([from], in: IntRect(origin: right, size: IntSize(width: 1, height: 1)), selection: nil)
        var layer = Layer(name: "Paint", content: .pixels(raster))
        var mask = LayerMask(size: size, fill: 0)
        mask.buffer[left.x, left.y] = 10
        mask.buffer[right.x, right.y] = 230
        layer.mask = mask
        let defaults = TestDefaults.make("large-filter")
        let app = AppModel(swatchDefaults: defaults)
        let document = Document(size: size, pixelFormat: .rgba32f, layers: [layer], background: nil)
        let session = EditorSession(document: document, name: "Large Filter", app: app, viewDefaults: defaults)
        var coverage = GrayBuffer(size: size)
        coverage[left.x, left.y] = 127
        session.setSelection(Selection(mask: coverage), name: "Set Selection")

        func color(_ p: IntPoint) -> SIMD4<Float>? { session.document.activeLayer?.raster?.pixel(atDocument: p) }
        func maskCode() -> UInt16? { session.document.activeLayer?.mask?.code(atDocument: left) }
        let index = session.history.currentIndex
        session.applyFilter(.offset(dx: 1, dy: 0, wrap: true))
        let blended = before + (from - before) * (Float(127) / 255)
        #expect(session.history.currentIndex == index + 1)
        #expect(color(left) == blended)
        #expect(color(right) == from)
        #expect(maskCode() == UInt16(2570))
        session.undo()
        #expect(color(left) == before)
        session.redo()
        #expect(color(left) == blended)

        session.paintTarget = .mask
        session.applyLastFilter()
        #expect(maskCode() == UInt16(30840))
        #expect(color(left) == blended)
        session.undo()
        #expect(maskCode() == UInt16(2570))
        session.redo()
        #expect(maskCode() == UInt16(30840))
    }
}
