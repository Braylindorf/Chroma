import ChromaCore
import CoreGraphics
import Foundation
import Testing
@testable import ChromaIO

@Suite struct NativeBooleanPathTests {
    /// Paths alone need the feature, so a reader that would draw them differently refuses the file.
    @Test(arguments: [false, true]) func aDocumentPathDeclaresItsOperations(saved: Bool) throws {
        try withIOTestDirectory { directory in
            var doc = Document(size: IntSize(width: 32, height: 32), layers: [.pixels("Paint")])
            let path = VectorPath(name: "Cutout", subpaths: [
                Subpath(anchors: [PathAnchor(CGPoint(x: 4, y: 4)), PathAnchor(CGPoint(x: 20, y: 9))], operation: .exclude)
            ])
            if saved { doc.paths = [path] } else { doc.workPath = path }
            let url = directory.appendingPathComponent("path.chroma")
            try DocumentIO.writeNative(doc, to: url)
            #expect(try NativeAnnotationsTests.manifest(url)["features"] as? [String] == ["path-operations"])
            let reopened = try DocumentIO.read(from: url)
            #expect((saved ? reopened.paths.first : reopened.workPath) == path)
        }
    }

    @Test func roundTripsDocumentPathsShapeAndMask() throws {
        try withIOTestDirectory { directory in
            let size = IntSize(width: 32, height: 32)
            var doc = Document(size: size)
            let subpath = Subpath(anchors: [CGPoint(x: 4, y: 4), CGPoint(x: 20, y: 4), CGPoint(x: 20, y: 20)]
                .map { PathAnchor($0) }, isClosed: true, operation: .subtract, fillRule: .evenOdd)
            let path = VectorPath(name: "Cutout", subpaths: [subpath])
            let outline = try #require(CubicOutline(subpaths: path.subpaths))
            var shape = ShapeContent(kind: .cubicPath(outline), rect: .zero, fill: .white)
            shape.initialPathFillBounds = doc.bounds.cgRect
            let pixels = ShapeRenderer.render(shape, colorSpace: doc.colorSpace, format: doc.pixelFormat)
            var layer = Layer(name: "Cutout", content: .shape(shape, rendered: pixels))
            layer.vectorMask = try #require(VectorMask(path: path))
            doc.layers = [layer]
            doc.editPath(path)
            let url = directory.appendingPathComponent("components.chroma")
            try DocumentIO.writeNative(doc, to: url)
            let manifest = try NativeAnnotationsTests.manifest(url)
            #expect(Set(manifest["features"] as? [String] ?? []) == ["path-operations", "vector-masks", "cubic-shapes"])
            let reopened = try DocumentIO.read(from: url)
            #expect(reopened.activePath == path)
            guard case .shape(let loadedShape, _)? = reopened.layers.first?.content else {
                Issue.record("Expected an editable cubic shape")
                return
            }
            #expect(loadedShape == shape)
            #expect(reopened.layers.first?.vectorMask == layer.vectorMask)
            #expect(reopened.layers.first?.raster?.pixel(atDocument: .zero).w == 1)
        }
    }
}
