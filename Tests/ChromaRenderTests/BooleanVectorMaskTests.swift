import ChromaCore
import CoreGraphics
import simd
import Testing
@testable import ChromaRender

@Suite struct BooleanVectorMaskTests {
    private static let modes = [ColorMode.rgb, .grayscale, .lab].flatMap { mode in
        mode.supportedDepths.map { (mode, $0) }
    }

    @Test(arguments: ["legacy", "metal4"], modes)
    func projectiveMaskAndOperationOnlyUndoUseTheSameArea(backend: String, mode: (ColorMode, BitDepth)) throws {
        let context = try MetalContext(frameBackend: backend)
        if backend == "metal4" { try #require(context.metal4Frames != nil) }
        let a = CGRect(x: 3, y: 3, width: 17, height: 16), b = CGRect(x: 10, y: 8, width: 14, height: 11)
        let path = VectorPath(name: "Overlap", subpaths: [rectangle(a), rectangle(b, operation: .exclude)])
        let matrix = simd_double3x3(SIMD3(1.1, 0.08, 0.012), SIMD3(0.1, 1.06, -0.003), SIMD3(2, 1, 1))
        let inverse = matrix.inverse
        var layer = Layer(name: "Paint", content: .solidColor(.white))
        layer.vectorMask = try #require(VectorMask(path: path)?.applying(matrix))
        var doc = Document(size: IntSize(width: 32, height: 28), background: .clear)
        doc.convertColorMode(to: mode.0, depth: mode.1)
        doc.layers = [layer]
        var history = History(initial: doc)
        let compositor = Compositor(context: context)

        func check(_ doc: Document, excludes: Bool) throws {
            let target = CanvasTarget(rect: doc.bounds, grid: .full)
            let texture = try compositor.renderForDisplay(doc, dirty: .zero, target: target)
            let destination = try context.makeTexture(width: texture.width, height: texture.height, format: texture.pixelFormat)
            let command = try context.makeFrameCommand(label: "Boolean mask readback")
            try ViewportComposite.copy(doc.bounds, from: CompositePlane(texture: texture, origin: .zero),
                                       to: CompositePlane(texture: destination, origin: .zero), command: command)
            try command.complete()
            let pixels = context.readback(destination)
            let cpu = CPUComposite(doc)
            var samples = 0
            var failures = 0
            for y in 0..<doc.size.height {
                for x in 0..<doc.size.width {
                    let mapped = inverse * SIMD3(Double(x) + 0.5, Double(y) + 0.5, 1)
                    let point = CGPoint(x: mapped.x / mapped.z, y: mapped.y / mapped.z)
                    func nearEdge(_ r: CGRect) -> Bool {
                        r.insetBy(dx: -1, dy: -1).contains(point) && !r.insetBy(dx: 1, dy: 1).contains(point)
                    }
                    guard !nearEdge(a), !nearEdge(b) else { continue }
                    let insideA = a.contains(point), insideB = b.contains(point)
                    let expected: Float = (excludes ? insideA != insideB : insideA && insideB) ? 1 : 0
                    let p = IntPoint(x: x, y: y)
                    if pixels.pixel(x, y).w != expected || cpu.pixel(at: p).w != expected { failures += 1 }
                    samples += 1
                }
            }
            #expect(samples > 400)
            #expect(failures == 0)
        }

        try check(doc, excludes: true)
        var edited = path
        edited.subpaths[1].operation = .intersect
        let replacement = try #require(VectorMask(path: edited)?.applying(matrix))
        try doc.setVectorMask(replacement, for: layer.id)
        history.record("Intersect", doc)
        try check(doc, excludes: false)
        let undone = history.undo()
        try check(try #require(undone), excludes: true)
        let redone = history.redo()
        try check(try #require(redone), excludes: false)
    }

    @Test(arguments: ["legacy", "metal4"], CMYKFormat.allCases)
    func invertedMaskClipsNativeInksAndMultipliesThePixelMask(backend: String, format: CMYKFormat) throws {
        let context = try MetalContext(frameBackend: backend)
        let size = IntSize(width: 16, height: 10)
        let inks = CMYKSample(ink: SIMD4(format.maximum, 0, 0, 0), alpha: format.maximum)
        var doc = Document(size: size, inkFormat: format, profile: try .generic(), background: inks)
        let id = try #require(doc.activeLayerID)
        let path = VectorPath(name: "Cutout", subpaths: [
            rectangle(CGRect(x: 4, y: 2, width: 5, height: 6), operation: .subtract)
        ])
        let move = CGAffineTransform(translationX: 2, y: 0)
        try doc.setVectorMask(try #require(VectorMask(path: path)?.applying(move)), for: id)
        doc.updateLayer(id) {
            $0.mask = LayerMask(size: IntSize(width: 2, height: 10), fill: 0)
            $0.mask?.defaultValue = 255
        }
        let result = context.readback(try Compositor(context: context).render(doc))
        for (x, filled) in [(0, false), (3, true), (7, false), (14, true)] {
            #expect(result.pixel(x, 5).w == (filled ? 1 : 0))
            #expect(doc.mergedInks(at: IntPoint(x: x, y: 5)).quantized(to: format).alpha == (filled ? format.maximum : 0))
        }
        try doc.rasterizeVectorMask(for: id)
        let baked = try #require(doc.layer(id)?.mask)
        #expect(baked.defaultValue == 255)
        #expect(baked.code(atDocument: IntPoint(x: 7, y: 5)) == 0)
        #expect(baked.code(atDocument: IntPoint(x: 0, y: 5)) == 0)
    }

    /// Outside a cutout the layer shows, unless a layer mask hides it there. Auto-Select asks the same question.
    @Test func aCutoutShowsItsSurroundingsUnlessTheLayerMaskHidesThem() throws {
        var layer = Layer(name: "Ink", content: .solidColor(.white))
        layer.vectorMask = VectorMask(path: VectorPath(name: "Cutout", subpaths: [
            rectangle(CGRect(x: 4, y: 2, width: 5, height: 6), operation: .subtract)
        ]))
        let far = IntPoint(x: 500, y: 5), cut = IntPoint(x: 6, y: 5), beside = IntPoint(x: 2, y: 5)
        #expect(LayerCoverage(layer).revealsPixel(at: far) && LayerCoverage(layer).revealsPixel(at: beside))
        #expect(!LayerCoverage(layer).revealsPixel(at: cut))
        #expect(try LayerCoverage(layer).rasterized(word: false)?.defaultValue == 255)
        layer.mask = LayerMask(size: IntSize(width: 16, height: 10), fill: 255)
        layer.mask?.defaultValue = 0
        let baked = try #require(try LayerCoverage(layer).rasterized(word: false))
        #expect(baked.defaultValue == 0 && baked.code(atDocument: beside) == .max && baked.code(atDocument: cut) == 0)
        #expect(baked.code(atDocument: far) == 0 && !LayerCoverage(layer).revealsPixel(at: far))
    }

    private func rectangle(_ r: CGRect, operation: PathOperation? = nil) -> Subpath {
        Subpath(anchors: [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY),
                          CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.minX, y: r.maxY)].map { PathAnchor($0) },
                isClosed: true, operation: operation)
    }
}
