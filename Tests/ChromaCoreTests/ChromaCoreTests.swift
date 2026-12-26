import CoreGraphics
import Testing
@testable import ChromaCore

@Suite struct TiledSurfaceTests {
    @Test func writeReadRoundTripAcrossTilesAndNegativeCoords() {
        var buf = PixelBuffer(width: 300, height: 270)
        for y in 0..<buf.height { for x in 0..<buf.width {
            buf.setPixel(x, y, SIMD4(Float(x % 7) / 7, Float(y % 5) / 5, 0.25, 1))
        } }
        var s = TiledSurface()
        s.write(buf, at: IntPoint(x: -100, y: -10))
        #expect(s.tiles.count == 6) // x tiles -1,0,1 × y tiles -1,0
        let back = s.read(IntRect(x: -100, y: -10, width: 300, height: 270))
        #expect(back == buf)
        #expect(s.pixel(at: IntPoint(x: -100, y: -10)) == buf.pixel(0, 0))
    }

    @Test func transparentWritesDoNotAllocate() {
        var s = TiledSurface()
        s.write(PixelBuffer(width: 512, height: 512), at: .zero)
        #expect(s.isEmpty)
    }

    @Test func copyOnWriteSharesUntouchedTilesAndBumpsVersion() {
        var a = TiledSurface(buffer: PixelBuffer(width: 512, height: 256, fill: .white))
        let snapshot = a
        let v0 = a.tiles[TileCoord(x: 0, y: 0)]!.version
        a.modify(IntRect(x: 0, y: 0, width: 4, height: 4)) { $0.fill(.black) }
        #expect(a.tiles[TileCoord(x: 0, y: 0)]!.version > v0)
        #expect(snapshot.pixel(at: .zero) == RGBA.white.premultiplied)
        #expect(a.pixel(at: .zero) == RGBA.black.premultiplied)
        #expect(a.tiles[TileCoord(x: 1, y: 0)]!.version == snapshot.tiles[TileCoord(x: 1, y: 0)]!.version)
    }

    /// The search for the edges skips columns that can't widen what it found, and still finds a pixel in any of them.
    @Test(arguments: PixelFormat.allCases)
    func contentBoundsHoldPixelsInAnyOrder(format: PixelFormat) {
        let points: [[IntPoint]] = [
            [IntPoint(x: 0, y: 0)], [IntPoint(x: 255, y: 255)], [IntPoint(x: 128, y: 7)],
            [IntPoint(x: 100, y: 3), IntPoint(x: 20, y: 90), IntPoint(x: 230, y: 91), IntPoint(x: 101, y: 200)],
            [IntPoint(x: 255, y: 0), IntPoint(x: 0, y: 128)], [IntPoint(x: 254, y: 40), IntPoint(x: 1, y: 40)],
        ]
        for set in points {
            var surface = TiledSurface(format: format)
            for point in set { surface.fill(premultiplied: SIMD4(0.25, 0, 0, 0.5), in: IntRect(x: point.x, y: point.y, width: 1, height: 1)) }
            let x = set.map(\.x), y = set.map(\.y)
            let expected = IntRect(x: x.min()!, y: y.min()!, width: x.max()! - x.min()! + 1, height: y.max()! - y.min()! + 1)
            #expect(surface.contentBounds() == expected)
        }
    }

    /// Zero alpha is empty whatever its color or sign, and an alpha that isn't a number is something.
    @Test func contentBoundsGoByStoredAlpha() {
        func bounds(_ format: PixelFormat, _ pixel: [UInt8], alone: Bool) -> IntRect? {
            var surface = TiledSurface(format: format)
            if !alone { surface.fill(premultiplied: SIMD4(0.5, 0, 0, 1), in: IntRect(x: 90, y: 80, width: 2, height: 3)) }
            _ = surface.editTileBytes(at: TileCoord(x: 0, y: 0)) { tile in
                for index in [5 * Tile.size + 7, 200 * Tile.size + 240] {
                    pixel.withUnsafeBytes { (tile + index * pixel.count).copyMemory(from: $0.baseAddress!, byteCount: pixel.count) }
                }
                return true
            }
            return surface.contentBounds()
        }
        func half(_ r: Float16, _ a: Float16) -> [UInt8] { withUnsafeBytes(of: SIMD4(r, 0, 0, a)) { Array($0) } }
        func float(_ r: Float, _ a: Float) -> [UInt8] { withUnsafeBytes(of: SIMD4(r, 0, 0, a)) { Array($0) } }
        let empty: [(PixelFormat, [UInt8])] = [
            (.rgba8, [200, 100, 50, 0]), (.rgba16u, [9, 9, 8, 8, 7, 7, 0, 0]),
            (.rgba16f, half(0.5, 0)), (.rgba16f, half(0, -0.0)), (.rgba16f, half(0.5, -0.0)),
            (.rgba32f, float(0.5, 0)), (.rgba32f, float(0, -0.0)), (.rgba32f, float(0.5, -0.0)),
        ]
        for (format, pixel) in empty {
            #expect(bounds(format, pixel, alone: true) == nil, "\(format) \(pixel)")
            #expect(bounds(format, pixel, alone: false) == IntRect(x: 90, y: 80, width: 2, height: 3), "\(format) \(pixel)")
        }
        for (format, pixel) in [(PixelFormat.rgba16f, half(0, .nan)), (.rgba32f, float(0, .nan))] {
            #expect(bounds(format, pixel, alone: false) == IntRect(x: 7, y: 5, width: 234, height: 196), "\(format)")
        }
    }

    @Test func contentBoundsIsTight() {
        var s = TiledSurface()
        s.write(PixelBuffer(width: 3, height: 2, fill: .black), at: IntPoint(x: 260, y: 5))
        #expect(s.contentBounds() == IntRect(x: 260, y: 5, width: 3, height: 2))
    }
}

@Suite struct PixelBufferCGTests {
    @Test func cgContextDrawsInDocumentOrientation() {
        var buf = PixelBuffer(width: 10, height: 10)
        let space = ColorProfile.sRGB.cgColorSpace
        let ok = buf.withCGContext(colorSpace: space) { ctx in
            ctx.setFillColor(RGBA.black.cgColor(in: space))
            ctx.fill(CGRect(x: 0, y: 0, width: 10, height: 2)) // top two rows in y-down space
            return true
        }
        #expect(ok == true)
        #expect(buf.pixel(5, 0).w == 1)
        #expect(buf.pixel(5, 9).w == 0)
    }

    @Test func cgImageRoundTrip() throws {
        let src = PixelBuffer(width: 4, height: 3, fill: RGBA(r: 1, g: 0.5, b: 0, a: 1))
        let space = ColorProfile.sRGB.cgColorSpace
        let img = try #require(src.makeCGImage(colorSpace: space))
        let back = try #require(PixelBuffer(cgImage: img, colorSpace: space))
        #expect(abs(back.color(2, 1).g - 0.5) < 0.01)
    }
}

@Suite struct DocumentTreeTests {
    @Test func insertMoveRemoveInsideGroups() {
        var d = Document(size: IntSize(width: 64, height: 64))
        let bg = d.layers[0].id
        let g = Layer.group("G")
        d.insert(g, above: bg)
        let a = Layer.pixels("A")
        d.insert(a, intoGroup: g.id)
        let b = Layer.pixels("B")
        d.insert(b, above: a.id)
        #expect(d.indexPath(of: b.id) == [1, 1])
        #expect(d.parentID(of: a.id) == g.id)
        let moved = d.moveLayer(b.id, by: -1)
        #expect(moved)
        #expect(d.indexPath(of: b.id) == [1, 0])
        d.updateLayer(a.id) { $0.opacity = 0.5 }
        #expect(d.layer(a.id)?.opacity == 0.5)
        let removed = d.removeLayer(a.id)
        #expect(removed?.name == "A")
        #expect(d.allLayers.map(\.name) == ["Background", "G", "B"])
    }

    @Test func withPixelsKeepsTilesUnique() {
        var l = Layer.pixels("x", buffer: PixelBuffer(width: 256, height: 256, fill: .white))
        let before = l.raster!.surface.tiles.first!.value.version
        l.withPixels { r in r.modify(documentRect: IntRect(x: 0, y: 0, width: 1, height: 1)) { $0.fill(.black) } }
        #expect(l.raster!.surface.tiles.first!.value.version > before)
        #expect(l.raster!.pixel(atDocument: .zero) == RGBA.black.premultiplied)
    }

    @Test func historyUndoRedo() {
        var d = Document(size: IntSize(width: 8, height: 8))
        var h = History(initial: d)
        d.layers.append(.pixels("L2"))
        h.record("Add", d)
        let u = h.undo()
        #expect(u?.layers.count == 1)
        let r = h.redo()
        #expect(r?.layers.count == 2)
    }

    @Test func disjointSubtractionKeepsTheSharedMask() {
        let size = IntSize(width: 512, height: 512)
        let initial = Selection(rect: IntRect(x: 1, y: 1, width: 6, height: 8), canvas: size)
        var edit = initial
        let far = Selection(rect: IntRect(x: 490, y: 480, width: 14, height: 9), canvas: size)
        edit.combine(far, mode: .subtract)
        let shared = initial.mask.data.withUnsafeBufferPointer { old in
            edit.mask.data.withUnsafeBufferPointer { old.baseAddress == $0.baseAddress }
        }
        #expect(shared)
        #expect(edit.revision != initial.revision)
        edit.combine(far, mode: .intersect)
        #expect(edit.bounds == nil && edit.mask.nonZeroBounds() == nil)
    }

    @Test func fractionalSelectionCombinationsKeepTightBounds() {
        let a = GrayBuffer(width: 5, height: 2, data: [0, 0, 0, 0, 0, 100, 128, 255, 40, 0])
        let b = GrayBuffer(width: 5, height: 2, data: [0, 0, 0, 0, 0, 255, 128, 0, 0, 70])
        for (mode, row) in [(SelectionMode.add, [255, 128, 255, 40, 70]),
                            (.subtract, [0, 63, 255, 40, 0]), (.intersect, [100, 64, 0, 0, 0])] {
            var edit = Selection(mask: a)
            edit.combine(Selection(mask: b), mode: mode)
            #expect(edit.mask.data.suffix(5).map(Int.init) == row)
            #expect(edit.bounds == edit.mask.nonZeroBounds())
        }
    }

    @Test func selectionCombine() {
        let c = IntSize(width: 10, height: 10)
        var s = Selection(rect: IntRect(x: 0, y: 0, width: 5, height: 5), canvas: c)
        s.combine(Selection(rect: IntRect(x: 3, y: 3, width: 5, height: 5), canvas: c), mode: .add)
        #expect(s.bounds == IntRect(x: 0, y: 0, width: 8, height: 8))
        s.combine(Selection(rect: IntRect(x: 0, y: 0, width: 10, height: 4), canvas: c), mode: .subtract)
        #expect(s.bounds == IntRect(x: 0, y: 4, width: 8, height: 4))
    }

    @Test func viewportRoundTrip() {
        var v = Viewport(zoom: 2, center: CGPoint(x: 100, y: 50), rotation: 0.3)
        let size = CGSize(width: 800, height: 600)
        let p = CGPoint(x: 123, y: 456)
        let back = v.documentToView(v.viewToDocument(p, viewSize: size), viewSize: size)
        #expect(abs(back.x - p.x) < 1e-6 && abs(back.y - p.y) < 1e-6)
        let docBefore = v.viewToDocument(CGPoint(x: 10, y: 10), viewSize: size)
        v.zoom(to: 5, anchor: CGPoint(x: 10, y: 10), viewSize: size)
        let docAfter = v.viewToDocument(CGPoint(x: 10, y: 10), viewSize: size)
        #expect(abs(docBefore.x - docAfter.x) < 1e-6)
    }
}
