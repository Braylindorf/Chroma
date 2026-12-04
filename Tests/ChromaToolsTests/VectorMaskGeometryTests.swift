import ChromaCore
import CoreGraphics
import Testing
@testable import ChromaTools

@Suite struct VectorMaskGeometryTests {
    private func fixture(linked: Bool = true) throws -> (Document, Layer) {
        var layer = Layer.pixels("Paint", buffer: PixelBuffer(width: 20, height: 12, fill: .white))
        let path = VectorPath(name: "Clip", subpaths: [
            Subpath(anchors: [CGPoint(x: 2, y: 3), CGPoint(x: 8, y: 3), CGPoint(x: 8, y: 7), CGPoint(x: 2, y: 7)]
                .map { PathAnchor($0) }, isClosed: true)
        ])
        let mask: VectorMask = try #require(VectorMask(path: path, isLinked: linked))
        layer.vectorMask = mask
        return (Document(size: IntSize(width: 20, height: 12), layers: [layer]), layer)
    }

    @Test(arguments: [false, true])
    func imageAndLayerGeometry(linked: Bool) throws {
        let (base, layer) = try fixture(linked: linked)
        let id = layer.id
        let initial = try #require(layer.vectorMask)
        func check(_ doc: Document, _ bounds: IntRect) {
            #expect(doc.layer(id)?.vectorMask?.path == initial.path)
            #expect(doc.layer(id)?.vectorMask?.bounds == bounds)
        }
        check(ImageOps.resizeImage(base, to: IntSize(width: 40, height: 24), interpolation: .nearestNeighbor),
              IntRect(x: 4, y: 6, width: 12, height: 8))
        check(ImageOps.resizeCanvas(base, to: IntSize(width: 24, height: 16), anchor: .center, fill: nil),
              IntRect(x: 4, y: 5, width: 6, height: 4))
        check(ImageOps.crop(base, to: IntRect(x: 1, y: 2, width: 10, height: 9)),
              IntRect(x: 1, y: 1, width: 6, height: 4))
        check(ImageOps.trim(base), IntRect(x: 0, y: 0, width: 6, height: 4))
        check(ImageOps.flipCanvas(base, horizontal: true), IntRect(x: 12, y: 3, width: 6, height: 4))
        check(ImageOps.rotateCanvas(base, .clockwise90), IntRect(x: 5, y: 2, width: 4, height: 6))
        let mirrored = ImageOps.flipLayer(base, id, horizontal: true)
        check(mirrored, linked ? IntRect(x: 12, y: 3, width: 6, height: 4) : initial.bounds)
        var history = History(initial: base)
        history.record("Flip", mirrored)
        #expect(history.undo()?.layer(id)?.vectorMask == initial)
        #expect(history.redo()?.layer(id)?.vectorMask == mirrored.layer(id)?.vectorMask)
    }

    @Test func artboardTranslationCarriesItsMaskAndNestedMasks() throws {
        let (_, child) = try fixture(linked: false)
        var group = Layer.group("Artboard", children: [child])
        group.vectorMask = child.vectorMask
        let delta = IntPoint(x: 11, y: 19)
        ArtboardTools.translate(&group, by: delta)
        let expected = child.vectorMask?.bounds.offset(by: delta)
        #expect(group.vectorMask?.bounds == expected)
        #expect(group.children?.first?.vectorMask?.bounds == expected)
        #expect(group.children?.first?.vectorMask?.path == child.vectorMask?.path)
    }

    @Test func explicitRasterizationUsesWordCoverageAndRespectsLocks() throws {
        let (base, layer) = try fixture()
        var document = base
        let id = layer.id
        document.convertColorMode(to: .rgb, depth: .sixteen)
        let old = try #require(document.layer(id)?.vectorMask)
        try document.setVectorMaskEnabled(old.isEnabled, for: id)
        #expect(document.layer(id)?.vectorMask?.revision == old.revision)
        document.updateLayer(id) { $0.locks = [.pixels] }
        #expect(throws: VectorMaskError.self) { try document.rasterizeVectorMask(for: id) }
        document.updateLayer(id) { $0.locks = [] }
        try document.rasterizeVectorMask(for: id)
        let pixel = try #require(document.layer(id)?.mask)
        #expect(pixel.is16Bit)
        #expect(pixel.code(atDocument: IntPoint(x: 4, y: 4)) == 65535)
        #expect(pixel.code(atDocument: .zero) == 0)
        #expect(document.layer(id)?.vectorMask == nil)
    }

    @MainActor @Test func hitTestUsesTheVectorClipAndSelectPixelsIgnoresMasks() throws {
        var (base, layer) = try fixture()
        #expect(MoveTargeting.target(in: base.layers, at: .zero, mode: .layer) == nil)
        let inside = IntPoint(x: 3, y: 4)
        #expect(MoveTargeting.target(in: base.layers, at: inside, mode: .layer)?.id == layer.id)
        layer.mask = LayerMask(size: base.size, fill: 0)
        base.layers = [layer]
        #expect(MoveTargeting.target(in: base.layers, at: inside, mode: .layer) == nil)
        let selected = try #require(SelectionOps.fromAlpha(of: layer, canvas: base.size))
        #expect(selected.mask[0, 0] == 255)
        #expect(SelectionOps.hasCoverage(layer, canvas: base.size))
    }
}
