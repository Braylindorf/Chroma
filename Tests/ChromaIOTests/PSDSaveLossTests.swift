import ChromaCore
import Foundation
import Testing
@testable import ChromaIO

@Suite struct PSDSaveLossTests {
    private let raster = RasterContent(format: .rgba8)

    private func document(_ layers: [Layer]) -> Document {
        Document(size: IntSize(width: 8, height: 8), layers: layers)
    }

    private func reopen(_ document: Document) throws -> Document {
        var reopened: Document?
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("saved.psd")
            try DocumentIO.writePSD(document, flattened: PixelBuffer(size: document.size), to: url)
            reopened = try DocumentIO.read(from: url)
        }
        return try #require(reopened)
    }

    @Test(arguments: [8_000, 8_001])
    func layerCountIncludesGroupsOnce(count: Int) {
        let layers = (1...count).map { Layer.pixels("Layer \($0)") }
        let grouped = [Layer.group("Group", children: Array(layers.dropFirst()))]
        for tree in [layers, grouped] {
            #expect(DocumentIO.psdSaveLosses(in: document(tree)) == (count > 8_000 ? [.layerCount] : []))
        }
    }

    @Test(arguments: [10, 11, 48])
    func nestedGroupWarning(depth: Int) {
        var tree = [Layer.pixels("Top")]
        for index in 0..<depth { tree = [.group("Group \(index)", children: tree)] }
        tree[0].isVisible = false
        #expect(DocumentIO.psdSaveLosses(in: document(tree)) == (depth > 10 ? [.groupDepth] : []))
    }

    @Test func layersThatReopenAsTheyAreLoseNothing() {
        let layers = [Layer.pixels("Pixels"), .group("Group", children: [.pixels("Inside")]),
                      Layer(name: "Color", content: .solidColor(.black)),
                      Layer(name: "Gradient", content: .gradientFill(GradientFill())),
                      Layer(name: "Invert", content: .adjustment(.invert)),
                      Layer(name: "Curves", content: .adjustment(.curves(CurvesParams())))]
        #expect(DocumentIO.psdSaveLosses(in: document(layers)).isEmpty)
    }

    @Test func effectsThatFollowATranslucentColorAreListed() {
        var styles = [LayerStyle](repeating: LayerStyle(), count: 8)
        styles[0].colorOverlay = ColorOverlayEffect()
        styles[1].bevelEmboss = BevelEmbossEffect()
        styles[2].dropShadow = DropShadowEffect()
        styles[3].innerShadow = InnerShadowEffect()
        styles[4].outerGlow = OuterGlowEffect()
        styles[5].innerGlow = InnerGlowEffect()
        styles[6].satin = SatinEffect()
        styles[7].stroke = StrokeEffect()
        for (index, style) in styles.enumerated() {
            for (alpha, isOn) in [(Float(0), true), (0.5, true), (1, true), (0.5, false)] {
                var layer = Layer(name: "Color", content: .solidColor(RGBA(r: 1, g: 0, b: 0, a: alpha)))
                layer.style = style
                layer.style?.isEnabled = isOn
                let loses = index > 0 && alpha == 0.5 && isOn
                #expect(DocumentIO.psdSaveLosses(in: document([layer, layer])) == (loses ? [.translucentFills] : []), "\(index), \(alpha), \(isOn)")
            }
        }
    }

    @Test func textShapesAndUnsupportedAdjustmentsAreListedOnce() {
        var long = CurvesParams()
        long.red = (0..<20).map { CurvePoint(Float($0) / 19, Float($0) / 19) }
        let text = Layer(name: "Title", content: .text(TextContent(string: "Title"), rendered: raster))
        let shape = Layer(name: "Shape", content: .shape(ShapeContent(kind: .ellipse, rect: .zero), rendered: raster))
        let layers = [Layer.group("Group", children: [text, shape]), text,
                      Layer(name: "Curves", content: .adjustment(.curves(long))),
                      Layer(name: "Desaturate", content: .adjustment(.desaturate))]
        #expect(DocumentIO.psdSaveLosses(in: document(layers))
            == [.text, .shapes, .adjustment(.curves), .adjustment(.desaturate)])
    }

    /// The list has to agree with what the written file gives back.
    @Test func vectorMasksAreListedWhenTheFileReturnsPixelMasks() throws {
        let corners = [CGPoint(x: 1, y: 1), CGPoint(x: 7, y: 1), CGPoint(x: 7, y: 7)]
        let clip = try #require(VectorMask(path: VectorPath(name: "Clip", subpaths: [
            Subpath(anchors: corners.map { PathAnchor($0) }, isClosed: true)
        ])))
        let pixels = PixelBuffer(width: 8, height: 8, fill: .white)
        var plain = Layer.pixels("Plain", buffer: pixels)
        plain.vectorMask = clip
        var styled = Layer.pixels("Styled", buffer: pixels)
        styled.vectorMask = clip
        styled.style = LayerStyle()
        styled.style?.stroke = StrokeEffect()
        var gradient = Layer(name: "Gradient", content: .gradientFill(GradientFill()))
        gradient.vectorMask = clip
        for (layer, losses) in [(plain, [PSDSaveLoss.vectorMasks]), (styled, []), (gradient, [])] {
            let original = document([layer])
            #expect(DocumentIO.psdSaveLosses(in: original) == losses, "\(layer.name)")
            let reopened = try reopen(original)
            #expect((reopened.layers.first?.vectorMask == nil) == !losses.isEmpty, "\(layer.name)")
        }
    }

    @Test(arguments: [false, true], [false, true])
    func disabledMasksStaySeparate(vectorEnabled: Bool, paintedEnabled: Bool) throws {
        let size = IntSize(width: 8, height: 8)
        let points = [CGPoint(x: 1, y: 1), CGPoint(x: 7, y: 1), CGPoint(x: 7, y: 7)]
        let triangle = Subpath(anchors: points.map { PathAnchor($0) }, isClosed: true)
        let path = VectorPath(name: "Clip", subpaths: [triangle])
        let vector = try #require(VectorMask(path: path, isEnabled: vectorEnabled, isLinked: false))
        var pixel = LayerMask(size: size, fill: 255)
        pixel.buffer[5, 2] = 73
        pixel.isEnabled = paintedEnabled
        var layer = Layer.pixels("Paint", buffer: PixelBuffer(width: 8, height: 8, fill: .white))
        layer.vectorMask = vector
        layer.mask = pixel
        let original = document([layer])
        let restored = try #require(try reopen(original).layers.first)
        #expect(restored.mask?.value(atDocument: IntPoint(x: 5, y: 2)) == 73)
        #expect(restored.mask?.isEnabled == paintedEnabled)
        if vectorEnabled && paintedEnabled {
            #expect(restored.vectorMask == nil)
            #expect(restored.mask?.value(atDocument: .zero) == 0)
            #expect(DocumentIO.psdSaveLosses(in: original) == [.mergedMasks])
        } else {
            #expect(DocumentIO.psdSaveLosses(in: original).isEmpty)
            #expect(restored.vectorMask?.path.subpaths == path.subpaths)
            #expect(restored.vectorMask?.isEnabled == vectorEnabled)
            #expect(restored.vectorMask?.isLinked == false)
            #expect(restored.mask?.value(atDocument: .zero) == 255)
        }
    }

    /// The vector mask reader cannot reopen an empty contour, even when other contours have anchors.
    @Test func unsupportedContoursAreReportedBeforeWriting() throws {
        let triangle = Subpath(anchors: [CGPoint(x: 1, y: 1), CGPoint(x: 7, y: 1), CGPoint(x: 7, y: 7)]
            .map { PathAnchor($0) }, isClosed: true)
        for contours in [[], [triangle, Subpath()]] {
            var layer = Layer(name: "Gradient", content: .gradientFill(GradientFill()))
            let mask = try #require(VectorMask(path: VectorPath(name: "Clip", subpaths: contours), isEnabled: false))
            layer.vectorMask = mask
            let original = document([layer])
            #expect(DocumentIO.psdSaveLosses(in: original) == [.omittedVectorMasks])
            let restored = try #require(try reopen(original).layers.first)
            #expect(restored.kind == .gradientFill && restored.vectorMask == nil)
        }
    }

    @Test func patternFillsAreListedWhenTheFileReturnsPixels() throws {
        let fill = PatternFill(pattern: Pattern(name: "Tile", width: 1, height: 1, rgba8: Data([255, 0, 0, 255])))
        let stretched = fill.applying(CGAffineTransform(scaleX: 2, y: 1))
        for (fill, losses) in [(fill, []), (stretched, [PSDSaveLoss.patternFills])] {
            let layer = Layer(name: "Fill", content: .patternFill(fill))
            let original = document([layer])
            #expect(DocumentIO.psdSaveLosses(in: original) == losses)
            #expect(try reopen(original).layers.first?.kind == (losses.isEmpty ? .patternFill : .pixels))
        }
    }

    @Test func bitmapFilesMergeLayers() {
        var bitmap = document([.pixels("Background")])
        bitmap.colorMode = .bitmap
        #expect(DocumentIO.psdSaveLosses(in: bitmap).isEmpty)
        bitmap.layers.append(.pixels("Second"))
        #expect(DocumentIO.psdSaveLosses(in: bitmap) == [.layers])
    }

    /// A Bitmap file returns one plain layer, so whatever a single layer carries is merged too.
    @Test func bitmapFilesMergeWhatASingleLayerCarries() throws {
        let path = VectorPath(name: "Clip", subpaths: [
            Subpath(anchors: [CGPoint(x: 1, y: 1), CGPoint(x: 7, y: 1), CGPoint(x: 7, y: 7)].map { PathAnchor($0) }, isClosed: true)
        ])
        let clip = try #require(VectorMask(path: path))
        var style = LayerStyle()
        style.stroke = StrokeEffect()
        let changes: [(String, (inout Layer) -> Void)] = [
            ("mask", { $0.mask = LayerMask(size: IntSize(width: 8, height: 8)) }),
            ("vector mask", { $0.vectorMask = clip }),
            ("effects", { $0.style = style }),
            ("hidden", { $0.isVisible = false }),
            ("opacity", { $0.opacity = 0.5 }),
            ("fill opacity", { $0.fillOpacity = 0.5 }),
            ("blend mode", { $0.blendMode = .multiply }),
            ("past the canvas", { $0 = .pixels("Background", buffer: PixelBuffer(width: 8, height: 8, fill: .white), at: IntPoint(x: 4, y: 0)) })
        ]
        var bitmap = document([.pixels("Background", buffer: PixelBuffer(width: 8, height: 8, fill: .white))])
        bitmap.colorMode = .bitmap
        bitmap.bitDepth = .one
        #expect(DocumentIO.psdSaveLosses(in: bitmap).isEmpty)
        #expect(DocumentIO.psdSaveLosses(in: try reopen(bitmap)).isEmpty)
        var new = Document(size: IntSize(width: 300, height: 200), background: .white)
        new.convertLegacyColorMode(to: .bitmap, depth: .one)
        #expect(new.colorMode == .bitmap && DocumentIO.psdSaveLosses(in: new).isEmpty)
        for (name, change) in changes {
            var changed = bitmap
            change(&changed.layers[0])
            #expect(DocumentIO.psdSaveLosses(in: changed) == [.layers], "\(name)")
        }
    }
}
