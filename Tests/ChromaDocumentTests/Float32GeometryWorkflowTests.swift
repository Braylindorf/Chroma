import ChromaCore
import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Testing

@MainActor
struct Float32GeometryWorkflowTests {
    private let size = IntSize(width: 120, height: 96)
    private let bounds = IntRect(x: 16, y: 12, width: 40, height: 40)
    private let sample = SIMD4<Float>(0.5003, -0.032003, 2.0005, 0.81257)

    @Test(arguments: [false, true])
    func freeTransformPreservesNativePixelsThroughCommitAndHistory(selected: Bool) throws {
        var doc = document()
        let selectedBounds = IntRect(x: 26, y: 22, width: 20, height: 20)
        if selected { doc.selection = Selection(rect: selectedBounds, canvas: size) }
        let session = makeSession(doc)
        session.options.selection.interpolation = .nearestNeighbor
        SelectionTools.beginFreeTransform(session)
        let tool = session.tool(for: .move)
        let start = ToolEvent(location: CGPoint(x: 36, y: 32), modifiers: .control)
        let end = ToolEvent(location: CGPoint(x: 78.25, y: 49.25), modifiers: .control, timestamp: 1)
        tool.mouseDown(start, session)
        tool.mouseDragged(end, session)
        tool.mouseUp(end, session)
        #expect(session.transformPreview?.isIdentity == false)
        let from = IntPoint(x: 36, y: 32)
        let to = IntPoint(x: 78, y: 49)
        #expect(pixel(session, from) == sample)
        #expect(pixel(session, to) == .zero)
        tool.commitPending(session)
        #expect(session.history.current.name == "Free Transform")
        #expect(pixel(session, from) == .zero)
        #expect(pixel(session, to) == sample)
        #expect(pixel(session, bounds.origin) == (selected ? sample : .zero))
        if selected {
            #expect(session.document.selection?.coverage(to.x, to.y) == 1)
            #expect(session.document.selection?.coverage(from.x, from.y) == 0)
        }
        session.undo()
        #expect(pixel(session, from) == sample && pixel(session, to) == .zero)
        session.redo()
        #expect(pixel(session, from) == .zero && pixel(session, to) == sample)
    }

    @Test func imageSizeAveragesNativePremultipliedComponents() throws {
        var doc = document()
        let id = try #require(doc.activeLayerID)
        let alternate = SIMD4<Float>(0.10002, -0.015601, 4.0029, 0.50017)
        let inputs = [sample, alternate, alternate, sample]
        doc.updateLayer(id) { layer in
            layer.withPixels {
                $0.writeFloatPixels(inputs, in: IntRect(origin: bounds.origin, size: IntSize(width: 2, height: 2)),
                                    selection: nil)
            }
        }
        let session = makeSession(doc)
        let half = IntSize(width: size.width / 2, height: size.height / 2)
        let at = IntPoint(x: bounds.x / 2, y: bounds.y / 2)
        let expected = inputs.reduce(SIMD4<Float>.zero) { $0 + $1 * 0.25 }
        session.transformDocument("Image Size") { ImageOps.resizeImage($0, to: half, interpolation: .bicubic) }
        #expect(session.document.size == half)
        #expect(session.document.activeLayer?.raster?.surface.format == .rgba32f)
        #expect(pixel(session, at) == expected)
        session.undo()
        #expect(session.document.size == size && pixel(session, bounds.origin) == sample)
        session.redo()
        #expect(session.document.size == half && pixel(session, at) == expected)
    }

    @Test func canvasQuarterTurnPermutesFloat32SamplesExactly() {
        let session = makeSession(document())
        session.transformDocument("Rotate Canvas") { ImageOps.rotateCanvas($0, .clockwise90) }
        let rotated = IntPoint(x: size.height - 1 - bounds.y, y: bounds.x)
        #expect(session.document.size == IntSize(width: size.height, height: size.width))
        #expect(pixel(session, rotated) == sample)
        #expect(pixel(session, bounds.origin) == .zero)
        session.undo()
        #expect(pixel(session, bounds.origin) == sample)
    }

    private func document() -> Document {
        var layer = Layer.pixels("Float32", format: .rgba32f)
        layer.withPixels { $0.surface.fill(premultiplied: sample, in: bounds) }
        return Document(size: size, pixelFormat: .rgba32f, layers: [layer])
    }

    private func makeSession(_ document: Document) -> EditorSession {
        let session = EditorSession(document: document, name: "Float32 geometry", app: AppModel())
        session.viewport.zoom = 1
        return session
    }

    private func pixel(_ session: EditorSession, _ location: IntPoint) -> SIMD4<Float>? {
        session.document.activeLayer?.raster?.pixel(atDocument: location)
    }
}
