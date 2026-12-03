import ChromaCore
import Testing
@testable import ChromaRender

@Suite struct ArtboardCompositeTests {
    private let red = RGBA(r: 1, g: 0, b: 0)
    private let blue = RGBA(r: 0, g: 0, b: 1)

    @Test func displayAndCPUClipChildrenAndPlaceBackground() throws {
        let size = IntSize(width: 64, height: 48)
        let rect = IntRect(x: 16, y: 12, width: 24, height: 20)
        let paint = Layer.pixels("Spilling", buffer: PixelBuffer(width: 32, height: 16, fill: red),
                                 at: IntPoint(x: 8, y: 24), format: .rgba8)
        var board = Layer.artboard("Board", Artboard(rect: rect, background: .color(blue)),
                                  children: [.group("Child group", children: [paint])])
        board.blendMode = .passThrough
        let compositor = Compositor()
        var doc = Document(size: size, layers: [board])

        let cpu = CPUComposite(doc)
        let flattened = compositor.flatten(doc)
        #expect(flattened.pixel(17, 14) == blue.premultiplied)
        #expect(flattened.pixel(19, 26) == red.premultiplied)
        #expect(flattened.pixel(15, 26) == .zero)
        #expect(flattened.pixel(19, 32) == .zero)
        for point in [IntPoint(x: 17, y: 14), IntPoint(x: 19, y: 26), IntPoint(x: 15, y: 26), IntPoint(x: 19, y: 32)] {
            #expect(flattened.pixel(point.x, point.y) == cpu.pixel(at: point))
        }
        let subset = compositor.flatten(doc, only: [paint.id])
        #expect(subset.pixel(17, 14) == .zero)
        #expect(subset.pixel(19, 26) == red.premultiplied)
        #expect(subset.pixel(15, 26) == .zero)

        let grid = DisplayGrid(factor: 4)
        let target = CanvasTarget(rect: doc.bounds, grid: grid)
        func display(_ dirty: IntRect? = nil) throws -> PixelBuffer {
            let texture = try compositor.renderForDisplay(doc, dirty: dirty, target: target)
            return try readPrivateDrawable(texture, compositor: compositor)
        }

        let fit = try display()
        #expect(fit.pixel(4, 3) == blue.premultiplied)
        #expect(fit.pixel(4, 6) == red.premultiplied)
        #expect(fit.pixel(3, 6) == .zero)
        // A geometry-only change invalidates the old part of the artboard too.
        doc.updateLayer(board.id) { $0.artboard?.rect.x += 8 }
        let changed = try display(IntRect(x: 24, y: 12, width: 2, height: 2))
        #expect(changed.pixel(4, 6) == .zero)
        #expect(changed.pixel(6, 3) == blue.premultiplied)
        #expect(changed.pixel(11, 3) == blue.premultiplied)
    }

    @Test func adjustmentsStayInsideBoardAndBelowSiblingsStayIndependent() throws {
        let size = IntSize(width: 30, height: 20)
        let rect = IntRect(x: 8, y: 6, width: 10, height: 9)
        let outside = Layer(name: "Separate", content: .solidColor(red))
        let invert = Layer(name: "Invert", content: .adjustment(.invert))
        var board = Layer.artboard("Board", Artboard(rect: rect), children: [invert])
        board.blendMode = .passThrough
        var doc = Document(size: size, layers: [outside, board])
        let compositor = Compositor()
        let inside = IntPoint(x: 9, y: 7)
        let sample = try compositor.sample(doc, in: doc.bounds)
        #expect(sample.pixel(inside.x, inside.y) == SIMD4(0, 0, 0, 1))
        #expect(sample.pixel(7, 7) == red.premultiplied)
        #expect(CPUComposite(doc).pixel(at: inside) == SIMD4(0, 0, 0, 1))

        doc.updateLayer(board.id) { $0.artboard?.background = .transparent }
        let clear = try compositor.sample(doc, in: doc.bounds)
        #expect(clear.pixel(inside.x, inside.y) == red.premultiplied)
    }

    @Test func float32BandKeepsDocumentOriginAndPrecisionAcrossChunks() throws {
        let size = IntSize(width: 2400, height: 760)
        let rect = IntRect(x: 80, y: 90, width: 2130, height: 560)
        let precise = SIMD4<Float>(0.451537, 1.345678, -0.01571, 1)
        let at = IntPoint(x: rect.x + 2080, y: rect.y + 538)
        var paint = Layer.pixels("Precise", format: .rgba32f)
        paint.withPixels { $0.writeFloatPixels([precise], in: IntRect(origin: at, size: IntSize(width: 1, height: 1)), selection: nil) }
        let board = Layer.artboard("Board", Artboard(rect: rect, background: .transparent), children: [paint])
        let outside = Layer(name: "Separate", content: .solidColor(red))
        let doc = Document(size: size, pixelFormat: .rgba32f, layers: [outside, board])

        let source = try Compositor.exportArtboard(board.id, in: doc)
        #expect(source.size == rect.size)
        try source.withBand(containing: 538) { band in
            #expect(band.format == .rgba32f)
            #expect(band.pixel(x: 2080, y: 538) == precise)
            #expect(band.pixel(x: 2079, y: 538) == .zero)
        }
        let merged = try Compositor.exportSource(for: doc)
        try merged.withBand(containing: at.y) { band in
            #expect(band.pixel(x: at.x, y: at.y) == precise)
            #expect(band.pixel(x: at.x - 1, y: at.y) == red.premultiplied)
        }
    }
}
