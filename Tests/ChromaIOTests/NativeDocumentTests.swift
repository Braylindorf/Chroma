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
    enum Plane: CaseIterable { case selection, byteMask, wordMask }

    @Test(arguments: Plane.allCases)
    func nativeSaveIdentifiesOversizedCoverage(_ plane: Plane) throws {
        let word = plane == .wordMask
        let size = IntSize(width: 17, height: 8)
        let bytes = size.area * (word ? 2 : 1)
        let format: PixelFormat = word ? .rgba16u : .rgba8
        let leaf = Layer.pixels("Highlights", format: format)
        try withIOTestDirectory { directory in
            let url = directory.appending(path: "Poster.chroma")
            let plain = Document(size: size, pixelFormat: format, layers: [leaf])
            try DocumentIO.writeNative(plain, to: url)
            var edited = plain
            if plane == .selection {
                edited.selection = .all(size)
            } else {
                var mask = LayerMask(size: size)
                if word { mask.setWordBuffer(GrayMask16(size: size, value: 41_234)) }
                edited.layers[0].mask = mask
                for _ in 0..<6 { edited.layers = [.group("Folder", children: edited.layers)] }
            }
            for limit in [bytes + 1, bytes, bytes - 1] {
                try GrayBuffer.$maximumMaskBytes.withValue(limit) {
                    if limit < bytes {
                        let previous = try Data(contentsOf: url)
                        do {
                            try DocumentIO.writeNative(edited, to: url)
                            Issue.record("Saved an oversized \(plane)")
                        } catch IOError.writeFailed(let reason) {
                            if plane == .selection {
                                #expect(reason.contains("selection") && reason.contains("Deselect"))
                            } else {
                                #expect(reason.contains("Highlights") && reason.contains("mask") && reason.contains("Remove"))
                                #expect(reason.contains("16-bit") == word)
                            }
                        }
                        #expect(try Data(contentsOf: url) == previous)
                        try DocumentIO.writeNative(plain, to: url)
                        let recovered = try DocumentIO.read(from: url)
                        #expect(recovered.selection == nil && recovered.layers.first?.mask == nil)
                    } else {
                        try DocumentIO.writeNative(edited, to: url)
                        let opened = try DocumentIO.read(from: url)
                        #expect(opened.selection?.mask == edited.selection?.mask)
                        let mask = opened.layer(leaf.id)?.mask
                        #expect(mask?.buffer == edited.layer(leaf.id)?.mask?.buffer)
                        #expect(mask?.wordBuffer == edited.layer(leaf.id)?.mask?.wordBuffer)
                    }
                }
            }
        }
    }

    @Test func deepNativeTreesWithCompactLeavesRemainWritable() throws {
        try withIOTestDirectory { directory in
            let url = directory.appending(path: "Groups.chroma")
            let leaves: [Layer] = [.group("Empty group"), .pixels("Blank"),
                                   Layer(name: "Fill", content: .solidColor(.white)),
                                   Layer(name: "Invert", content: .adjustment(.invert))]
            var layers = leaves
            for _ in 0..<126 { layers = [.group("Group", children: layers)] }
            let document = Document(size: .init(width: 4, height: 4), layers: layers)
            #expect(DocumentIO.nativeGroupDepthReason(document) == nil)
            try DocumentIO.writeNative(document, to: url)
            let opened = try DocumentIO.read(from: url)
            #expect(opened.allLayers.suffix(leaves.count).map(\.id) == leaves.map(\.id))
            #expect(DocumentIO.nativeGroupDepthReason(opened) == nil)
            try DocumentIO.writeNative(opened, to: url)
        }
    }

    @Test func nativeSaveChecksTheDepthOfReopenedPSDGroups() throws {
        try withIOTestDirectory { directory in
            let psd = directory.appending(path: "Groups.psd")
            let native = directory.appending(path: "Groups.chroma")
            let pixels = PixelBuffer(width: 32, height: 32, fill: .white)
            for depth in [125, 126, 127, 128, 255] {
                var layer = Layer.pixels("Top", buffer: pixels, format: .rgba8)
                for _ in 0..<depth { layer = .group("Group", children: [layer]) }
                let source = Document(size: pixels.size, pixelFormat: .rgba8, layers: [layer])
                try DocumentIO.writePSD(source, flattened: pixels, to: psd)
                var document = try DocumentIO.read(from: psd)
                let id = try #require(document.allLayers.last?.id)
                for styled in [false, true] {
                    if styled {
                        let original = document
                        document = try LayerTreeStack.run {
                            var copy = original
                            copy.updateLayer(id) { $0.style = configuredStyle() }
                            return copy
                        }
                    }
                    #expect(DocumentIO.fitsNativeGroupDepth(document) == (depth <= 125))
                    if depth <= 125 {
                        try DocumentIO.writeNative(document, to: native)
                        let opened = try DocumentIO.read(from: native)
                        #expect(opened.layerTree.map(\.depth) == Array(0...depth))
                        let leaf = try #require(opened.allLayers.last)
                        #expect(leaf.id == id && leaf.name == "Top")
                        #expect(leaf.raster?.pixel(atDocument: .zero).w == 1)
                        #expect((leaf.style != nil) == styled)
                    } else {
                        let previous = try Data(contentsOf: native)
                        do {
                            try DocumentIO.writeNative(document, to: native)
                            Issue.record("Saved past the group limit at \(depth)")
                        } catch IOError.writeFailed(let reason) {
                            #expect(reason.contains("125 nested groups") && reason.contains("PSB"), "\(depth) groups: \(reason)")
                        }
                        #expect(try Data(contentsOf: native) == previous)
                        #expect(try DocumentIO.read(from: native).allLayers.last?.name == "Top")
                    }
                }
            }
        }
    }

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
