import ChromaCore
@testable import ChromaRender
import CoreGraphics
import Testing

@Suite struct PaintedMaskMovementTests {
    @Test(arguments: [false, true])
    func paintThenMoveMatchesFreshFrame(nativeInks: Bool) throws {
        let size = IntSize(width: 800, height: 40)
        let context = try MetalContext()
        let canvas = IntRect(size: size)
        var document: Document
        if nativeInks {
            document = Document(size: size, inkFormat: .cmyk8, profile: try .generic(), background: .black(.cmyk8))
        } else {
            document = Document(size: size, layers: [Layer(name: "Subject", content: .solidColor(.white))])
        }
        let id = try #require(document.layers.first?.id)
        var mask = LayerMask(size: IntSize(width: 300, height: 40), fill: 255)
        mask.defaultValue = 0
        mask.adjustments = MaskAdjustments(feather: 5)
        document.updateLayer(id) { $0.mask = mask }

        let target = CanvasTarget(rect: canvas, grid: .full)
        let compositor = Compositor(context: context)
        func render(using compositor: Compositor) throws -> PixelBuffer {
            try Self.pixels(document, target: target, compositor: compositor, context: context)
        }
        let before = try render(using: compositor)
        #expect(before.pixel(240, 20).w > 0.9)
        document.updateLayer(id) { layer in
            layer.mask?.buffer[12, 20] = 0
            layer.mask?.touch(paintRect: IntRect(x: 12, y: 20, width: 1, height: 1))
            layer.mask?.origin = IntPoint(x: 400, y: 0)
        }
        let incremental = try render(using: compositor)
        let fresh = try render(using: Compositor(context: context))
        #expect(incremental.data == fresh.data)
        #expect(incremental.pixel(240, 20).w == 0)
        #expect(incremental.pixel(650, 20).w > 0.9)
    }

    /// The soft edge of an outline that moved on is drawn again where it was, also past the outline's own bounds.
    @Test(arguments: [false, true])
    func movedOutlineTakesItsFeatherAlong(nativeInks: Bool) throws {
        let size = IntSize(width: 800, height: 60), context = try MetalContext()
        var document: Document
        if nativeInks {
            document = Document(size: size, inkFormat: .cmyk8, profile: try .generic(), background: .black(.cmyk8))
        } else {
            document = Document(size: size, layers: [Layer(name: "Subject", content: .solidColor(.white))])
        }
        let id = try #require(document.layers.first?.id)
        let corners = [CGPoint(x: 60, y: 20), CGPoint(x: 240, y: 20), CGPoint(x: 240, y: 40), CGPoint(x: 60, y: 40)]
        var mask = try #require(VectorMask(path: VectorPath(name: "Clip", subpaths: [Subpath(anchors: corners.map { PathAnchor($0) }, isClosed: true)])))
        mask.adjustments = MaskAdjustments(feather: 12)
        document.updateLayer(id) { $0.vectorMask = mask }
        let target = CanvasTarget(rect: IntRect(size: size), grid: .full), compositor = Compositor(context: context)
        let before = try Self.pixels(document, target: target, compositor: compositor, context: context)
        let moved = try #require(mask.applying(CGAffineTransform(translationX: 400, y: 0)))
        document.updateLayer(id) { $0.vectorMask = moved }
        let incremental = try Self.pixels(document, target: target, compositor: compositor, context: context)
        let fresh = try Self.pixels(document, target: target, compositor: Compositor(context: context), context: context)
        #expect(before.pixel(54, 30) != fresh.pixel(54, 30), "the edge reaches past the outline")
        #expect(incremental.data == fresh.data)
    }

    private static func pixels(_ document: Document, target: CanvasTarget, compositor: Compositor, context: MetalContext) throws -> PixelBuffer {
        let texture = try compositor.renderForDisplay(document, dirty: nil, target: target)
        let copy = try context.makeTexture(width: target.rect.width, height: target.rect.height, format: texture.pixelFormat)
        let command = try context.makeFrameCommand(label: "Mask movement readback")
        try ViewportComposite.copy(target.rect, from: CompositePlane(texture: texture, origin: .zero),
                                   to: CompositePlane(texture: copy, origin: .zero), command: command)
        try command.complete()
        return context.readback(copy)
    }
}
