import ChromaCore
import ChromaTools
import CoreGraphics
@testable import ChromaUI
import Testing

@MainActor @Suite struct Exact16TransformTests {
    private typealias Reference = Exact16ResamplingReference
    private let bounds = IntRect(x: 4, y: 5, width: 22, height: 16)

    @Test func fractionalTransformCancelsRestoresIdentityAndSettlesBeforeAnotherCommand() throws {
        let session = fixture()
        let start = try #require(session.document.activeLayer?.raster)
        let mask = try #require(session.document.activeLayer?.mask)
        let coord = TileCoord(x: 0, y: 0)
        let from = ToolEvent(location: CGPoint(x: 14, y: 13), modifiers: .control)
        let to = ToolEvent(location: CGPoint(x: 14.625, y: 13.25), modifiers: .control)
        let entry = session.history.current.id
        #expect(session.inkReason(.freeTransform) == nil)
        SelectionTools.beginFreeTransform(session)
        let tool = session.activeTool
        try #require(tool.hasPendingState)
        tool.mouseDown(from, session)
        tool.mouseDragged(to, session)
        #expect(session.transformPreview?.linkedMaskBounds != nil)
        #expect(session.document.activeLayer?.raster?.surface.tiles[coord]?.storage === start.surface.tiles[coord]?.storage)
        #expect(tool.keyDown(.escape, modifiers: [], session))
        #expect(session.transformPreview == nil)
        #expect(session.history.current.id == entry)
        #expect(session.document.activeLayer?.mask?.wordBuffer == mask.wordBuffer)

        SelectionTools.beginFreeTransform(session)
        tool.mouseDown(from, session)
        tool.mouseDragged(to, session)
        tool.mouseUp(from, session)
        #expect(session.transformPreview?.isIdentity == true)
        #expect(tool.keyDown(.return, modifiers: [], session))
        #expect(session.history.current.id == entry)
        #expect(session.document.activeLayer?.raster?.surface.tiles[coord]?.version == start.surface.tiles[coord]?.version)

        SelectionTools.beginFreeTransform(session)
        tool.mouseDown(from, session)
        tool.mouseUp(to, session)
        // Canvas Size resolves the pending transform, then takes its own snapshot.
        session.resizeCanvas(to: .init(width: 340, height: 50), anchor: .topLeft, fill: nil)
        #expect(!tool.hasPendingState)
        #expect(session.transformPreview == nil)
        #expect(session.history.entries.count == 3)
        let output = try #require(session.document.activeLayer?.raster)
        let outputMask = try #require(session.document.activeLayer?.mask)
        let inverse = { (x: Double, y: Double) in CGPoint(x: x - 0.625, y: y - 0.25) }
        for y in bounds.minY...bounds.maxY {
            for x in bounds.minX...bounds.maxX {
                let p = IntPoint(x: x, y: y)
                let sample = Reference.sample(p, from: bounds, interpolation: .bilinear, inverse: inverse) { sx, sy in
                    Reference.associated(start.exact16Pixel(at: .init(x: sx, y: sy)) ?? .zero)
                }
                try verify(output, at: p, equals: Reference.encoded(sample))
                let maskRect = IntRect(origin: mask.origin, size: mask.size)
                let coverage = Reference.sample(p, from: maskRect, interpolation: .bilinear, inverse: inverse) { sx, sy in
                    SIMD4(Double(mask.code(atDocument: .init(x: sx, y: sy))) / 65535, 0, 0, 1)
                }
                let code = Reference.code(coverage.x + Double(mask.defaultValue) / 255 * (1 - coverage.w))
                #expect(abs(Int(outputMask.code(atDocument: p)) - Int(code)) <= 1)
            }
        }
        session.undo()
        #expect(session.history.current.name == "Free Transform")
        #expect(session.document.activeLayer?.raster?.surface.tiles[coord]?.storage === output.surface.tiles[coord]?.storage)
        session.undo()
        #expect(session.history.current.id == entry)
        #expect(session.document.activeLayer?.raster?.surface.tiles[coord]?.storage === start.surface.tiles[coord]?.storage)
        session.redo()
        #expect(session.document.activeLayer?.mask?.wordBuffer == outputMask.wordBuffer)
    }

    @Test func moveControlsScaleFeatheredSelectionWithoutReencodingTheRemainder() throws {
        let session = fixture()
        let selected = IntRect(x: 8, y: 8, width: 12, height: 10)
        let distant = IntPoint(x: 304, y: 9)
        session.perform("Add distant sample") { d in
            if let id = d.activeLayerID {
                d.updateLayer(id) { layer in
                    layer.withPixels { raster in
                        raster.editExact16(in: IntRect(origin: distant, size: .init(width: 1, height: 1))) { _, _ in
                            SIMD4(45557, 21221, 119, 0)
                        }
                    }
                }
            }
        }
        var selection = GrayBuffer(size: session.document.size)
        for y in selected.minY..<selected.maxY {
            for x in selected.minX..<selected.maxX { selection[x, y] = UInt8(31 + x * 7 + y * 3) }
        }
        session.setSelection(Selection(mask: selection), name: "Feathered selection")
        session.options.selection.showTransformControls = true
        session.setActiveTool(.move)
        let before = try #require(session.document.activeLayer?.raster)
        let originalMask = try #require(session.document.activeLayer?.mask)
        let from = ToolEvent(location: CGPoint(x: selected.maxX, y: selected.maxY), modifiers: .control)
        let to = ToolEvent(location: from.location + CGPoint(x: 6, y: 5), modifiers: .control)
        let tool = session.activeTool
        tool.mouseDown(from, session)
        tool.mouseUp(to, session)
        try #require(session.transformPreview != nil)
        #expect(tool.keyDown(.return, modifiers: [], session))
        let after = try #require(session.document.activeLayer?.raster)
        #expect(session.document.activeLayer?.mask?.revision == originalMask.revision)
        let inverse = { (x: Double, y: Double) in
            CGPoint(x: Double(selected.x) + (x - Double(selected.x)) / 1.5,
                    y: Double(selected.y) + (y - Double(selected.y)) / 1.5)
        }
        for y in bounds.minY...25 {
            for x in bounds.minX...28 {
                let point = IntPoint(x: x, y: y)
                let words = before.exact16Pixel(at: point) ?? .zero
                let alpha = Double(words.w) / 65535
                let lifted = alpha * Double(selection[x, y]) / 255
                let retained = (alpha - lifted) / (1 - lifted)
                let front = Reference.sample(point, from: selected, interpolation: .bilinear, inverse: inverse) { sx, sy in
                    Reference.associated(before.exact16Pixel(at: .init(x: sx, y: sy)) ?? .zero) * (Double(selection[sx, sy]) / 255)
                }
                let a = retained * (1 - front.w)
                let rgb = SIMD4<Double>(words) / 65535
                var result = Reference.encoded(front + SIMD4(rgb.x * a, rgb.y * a, rgb.z * a, a))
                if result.w == 0 { result = SIMD4(words.x, words.y, words.z, 0) }
                try verify(after, at: point, equals: result)
            }
        }
        let coord = TileCoord(x: 1, y: 0)
        #expect(after.surface.tiles[coord]?.version == before.surface.tiles[coord]?.version)
        #expect(after.surface.tiles[coord]?.storage === before.surface.tiles[coord]?.storage)
        session.undo()
        #expect(session.document.activeLayer?.raster?.surface.tiles[.init(x: 0, y: 0)]?.storage ===
                before.surface.tiles[.init(x: 0, y: 0)]?.storage)
        session.redo()
        #expect(session.document.activeLayer?.raster?.surface.tiles[.init(x: 0, y: 0)]?.storage ===
                after.surface.tiles[.init(x: 0, y: 0)]?.storage)
    }

    private func verify(_ raster: RasterContent, at point: IntPoint, equals expected: SIMD4<UInt16>) throws {
        let words = try #require(raster.exact16Pixel(at: point))
        for c in 0..<4 { #expect(abs(Int(words[c]) - Int(expected[c])) <= 1, "\(point), channel \(c)") }
    }

    private func fixture() -> EditorSession {
        var raster = RasterContent(format: .rgba16u)
        raster.declaredExtent = bounds
        raster.editExact16(in: bounds) { p, _ in
            let alpha: UInt16 = if p.y < 9 { 3 } else if p.x.isMultiple(of: 7) { 0 } else { UInt16(8997 + p.y * 1799) }
            return SIMD4(UInt16(50173 + 417 * p.x), UInt16(721 + 1001 * p.y), UInt16(57139 - 1273 * p.x), alpha)
        }
        var layer = Layer(name: "Exact", content: .pixels(raster))
        let maskSize = IntSize(width: 9, height: 7)
        var mask = LayerMask(size: .zero, fill: 137, origin: .init(x: 8, y: 8))
        mask.setWordBuffer(GrayMask16(size: maskSize, data: (0..<maskSize.area).map { UInt16(3411 + 972 * $0) }))
        layer.mask = mask
        let document = Document(size: .init(width: 330, height: 40), pixelFormat: .rgba16f, layers: [layer])
        let session = EditorSession(document: document, name: "Transform", app: AppModel())
        session.viewport = Viewport(zoom: 8, center: CGPoint(x: 18, y: 15))
        session.options.selection.interpolation = .bilinear
        return session
    }
}
