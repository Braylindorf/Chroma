import ChromaCore
import CoreGraphics
import Foundation
import Testing
@testable import ChromaIO

func withIOTestDirectory(_ body: (URL) throws -> Void) throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    try body(directory)
}

func expectPixel(_ actual: SIMD4<Float>, _ expected: SIMD4<Float>, tolerance: Float = 1 / 255) {
    for index in 0..<4 { #expect(abs(actual[index] - expected[index]) <= tolerance) }
}

@Suite struct NativeDocumentTests {
    @Test func roundTrip() throws {
        let size = IntSize(width: 13, height: 11)
        var surface = TiledSurface()
        var halfs = [Float16](repeating: 0, count: Tile.componentCount)
        halfs[0] = Float16(bitPattern: 0x8000)
        halfs[1] = Float16(bitPattern: 0x7e25)
        halfs[2] = Float16(bitPattern: 0x0001)
        halfs[3] = 0.75
        surface.setTile(Tile(pixels: halfs), at: TileCoord(x: -2, y: 1))
        surface.setTile(Tile(), at: TileCoord(x: 0, y: -3))
        let raster = RasterContent(surface: surface, offset: IntPoint(x: 7, y: -8))
        var pixel = Layer(name: "透明 🎨", content: .pixels(raster))
        pixel.opacity = 0.735
        pixel.fillOpacity = 0.421
        pixel.blendMode = .linearLight
        pixel.locks = .all
        pixel.isClippingMask = true
        pixel.isVisible = false
        var mask = LayerMask(size: IntSize(width: 2, height: 2), fill: 43, origin: IntPoint(x: -3, y: 7))
        mask.buffer.data = [0, 21, 49, 255]
        mask.isEnabled = false
        mask.isLinked = false
        pixel.mask = mask
        pixel.style = configuredStyle()

        var text = TextContent(string: "One\nDeux", fontName: "HelveticaNeue-Bold", fontSize: 41.25,
                               color: RGBA(r: 0.31, g: 0.1, b: 0.8, a: 0.6), alignment: .justified,
                               origin: CGPoint(x: -4, y: 23.5))
        text.lineSpacing = 1.5
        text.tracking = 25
        text.isUnderlined = true
        text.isStrikethrough = true
        text.antialiased = false
        text.boxSize = CGSize(width: 120, height: 40)
        text.transform = CGAffineTransform(a: 1.5, b: 1, c: -2, d: 1, tx: 3, ty: 20)
        var shape = ShapeContent(kind: .path([CGPoint(x: 1, y: 2), CGPoint(x: -2, y: 3)], closed: true),
                                 rect: CGRect(x: 1, y: 2, width: 3, height: -4), fill: nil, stroke: .white, strokeWidth: 2.1)
        shape.strokeAlignment = .outside
        shape.antialiased = false
        shape.transform = text.transform
        let textLayer = Layer(name: "text", content: .text(text, rendered: raster))
        let shapeLayer = Layer(name: "shape", content: .shape(shape, rendered: raster))
        let nested = Layer(name: "nested", content: .group(GroupContent(children: [textLayer], isExpanded: true)))
        let hidden = Layer(name: "group", content: .group(GroupContent(children: [pixel, nested, shapeLayer], isExpanded: false)))
        var selective = SelectiveColorParams()
        selective.absolute = true
        selective.ranges[.cyans] = SIMD4(1.23, -34, 45, 0.2)
        let adjust = Layer(name: "adjustment", content: .adjustment(.selectiveColor(selective)))
        let fill = Layer(name: "fill", content: .solidColor(RGBA(r: 0.33, g: 0.1, b: 0.95, a: 0.96)))
        var document = Document(size: size, resolution: 243.1875, colorProfile: .adobeRGB,
                                layers: [fill, hidden, adjust])
        var selection = Selection(size: size)
        selection.modifyMask { $0[0, 0] = 3; $0[2, 7] = 241 }
        document.selection = selection
        document.globalLight.angle = 53.25
        document.globalLight.altitude = 41.75
        document.activeLayerID = textLayer.id
        document.selectedLayerIDs = [textLayer.id, pixel.id]
        document.guides = [Guide(orientation: .vertical, position: 2.25), Guide(orientation: .horizontal, position: -0.75)]

        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("roundtrip.chroma")
            try DocumentIO.writeNative(document, to: url)
            try DocumentIO.writeNative(document, to: url) // Replacing an existing document succeeds.
            let opened = try DocumentIO.read(from: url)
            compare(document, opened)
            let bytes = try Data(contentsOf: url)
            #expect(bytes.range(of: Data([0x89, 0x50, 0x4e, 0x47, 13, 10, 26, 10])) != nil)
            try checkCorrupt(Data(bytes.dropLast()), at: url)
            var future = bytes
            future[9] = 2
            try future.write(to: url)
            #expect(throws: IOError.self) { try DocumentIO.read(from: url) }
        }
    }

    @Test func emptyLayerTreeAndSelectionPresence() throws {
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("empty.chroma")
            var original = Document(size: IntSize(width: 1, height: 1), background: nil)
            original.layers = []
            original.setActiveLayer(nil)
            for selection in [nil, Selection(size: original.size)] {
                original.selection = selection
                try DocumentIO.writeNative(original, to: url)
                compare(original, try DocumentIO.read(from: url))
            }
        }
    }

    private func compare(_ a: Document, _ b: Document) {
        #expect(a.size == b.size)
        #expect(a.resolution == b.resolution)
        #expect(a.colorProfile == b.colorProfile)
        #expect(a.selection?.mask == b.selection?.mask)
        #expect(a.selection?.bounds == b.selection?.bounds)
        #expect(a.activeLayerID == b.activeLayerID)
        #expect(a.selectedLayerIDs == b.selectedLayerIDs)
        #expect(a.guides == b.guides)
        #expect(a.globalLight == b.globalLight)
        compare(a.layers, b.layers)
    }

    private func compare(_ a: [Layer], _ b: [Layer]) {
        #expect(a.count == b.count)
        for (l, r) in zip(a, b) {
            #expect(l.id == r.id)
            #expect(l.name == r.name)
            #expect(l.style == r.style)
            #expect(l.isVisible == r.isVisible)
            #expect(l.opacity == r.opacity)
            #expect(l.fillOpacity == r.fillOpacity)
            #expect(l.blendMode == r.blendMode)
            #expect(l.locks == r.locks)
            #expect(l.isClippingMask == r.isClippingMask)
            #expect(l.mask?.buffer == r.mask?.buffer)
            #expect(l.mask?.origin == r.mask?.origin)
            #expect(l.mask?.isEnabled == r.mask?.isEnabled)
            #expect(l.mask?.isLinked == r.mask?.isLinked)
            #expect(l.mask?.defaultValue == r.mask?.defaultValue)
            switch (l.content, r.content) {
            case (.pixels, .pixels): break
            case (.text(let t, _), .text(let u, _)): #expect(t == u)
            case (.shape(let s, _), .shape(let t, _)): #expect(s == t)
            case (.group(let g), .group(let h)):
                #expect(g.isExpanded == h.isExpanded)
                compare(g.children, h.children)
            case (.adjustment(let a), .adjustment(let b)): #expect(a == b)
            case (.solidColor(let a), .solidColor(let b)): #expect(a == b)
            default: Issue.record("Layer content kinds differ")
            }
            #expect(l.raster?.offset == r.raster?.offset)
            if let source = l.raster?.surface, let target = r.raster?.surface {
                #expect(Set(source.tiles.keys) == Set(target.tiles.keys))
                for (key, tile) in source.tiles {
                    #expect(tile.pixels.map(\.bitPattern) == target.tiles[key]?.pixels.map(\.bitPattern))
                }
            }
        }
    }
}

func checkCorrupt(_ bytes: Data, at url: URL) throws {
    try bytes.write(to: url)
    do {
        _ = try DocumentIO.read(from: url)
        Issue.record("Opened a corrupt file")
    } catch IOError.corrupt {
        // The parser reports corruption through the public error contract.
    } catch {
        Issue.record("Unexpected error for a corrupt file: \(error)")
    }
}
