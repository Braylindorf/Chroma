import ChromaCore
@testable import ChromaIO
import ChromaTools
import Testing

@Test func transformedAngleExportsStandardWinding() throws {
    for reverse in [false, true] {
        let fill = GradientFill(style: .angle, angle: 17, scale: 0.75, reverse: reverse)
        let layer = Layer(name: "Angle", content: .gradientFill(fill))
        let doc = Document(size: .init(width: 41, height: 30), layers: [layer])
        let crop = ImageOps.crop(doc, to: .init(x: 3, y: 2, width: 29, height: 22))
        for (image, mirrored) in [(doc, false), (crop, false), (ImageOps.flipCanvas(crop, horizontal: true), true),
                                 (ImageOps.rotateCanvas(crop, .clockwise90), false)] {
            guard case .gradientFill(let value) = image.layers[0].content else {
                Issue.record("Expected a live fill")
                continue
            }
            var bytes = ByteReader(PSDEffects.writeGradientFill(value))
            let fields = try PSDDescriptor.readVersioned(&bytes).entries.filter { !$0.0.hasPrefix("chroma") }
            let standard = PSDDescriptor(type: "null", entries: fields)
            #expect(standard.boolean("Rvrs") == (reverse != mirrored))
            #expect(standard.enumeration("Type") == "Angl")
            let external = try #require(PSDEffects.gradientFill(standard) { Issue.record("Unrepresentable fill") })
            #expect(external.reverse == (reverse != mirrored))
            var reopened = image
            reopened.updateLayer(layer.id) { $0.content = .gradientFill(external) }
            let a = CPUComposite(image), b = CPUComposite(reopened)
            for p in [IntPoint(x: 3, y: 8), IntPoint(x: 4, y: 16), IntPoint(x: 21, y: 7)] {
                #expect(abs(a.pixel(at: p).x - b.pixel(at: p).x) < 0.00001)
            }
        }
    }
}
