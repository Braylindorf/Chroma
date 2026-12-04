import Testing
@testable import ChromaCore

@Test func gradientFillConvertsRGBStopsAndRejectsNativeCMYK() throws {
    let start = RGBA(r: 0.94, g: 0.08, b: 0.12, a: 0.45)
    let end = RGBA(r: 0.08, g: 0.17, b: 0.91, a: 0.63)
    let fill = GradientFill(gradient: .twoColor(start, end), angle: 35, offset: SIMD2(0.2, -0.1))
    let layer = Layer(name: "Gradient Fill", content: .gradientFill(fill))
    let solid = Layer(name: "Solid", content: .solidColor(start))
    let doc = Document(size: IntSize(width: 8, height: 6), pixelFormat: .rgba8, layers: [solid, layer])
    var converted = try doc.convertingRGBProfile(to: .system(.displayP3))
    guard case .gradientFill(let current)? = converted.layer(layer.id)?.content,
          case .solidColor(let reference)? = converted.layer(solid.id)?.content else {
        Issue.record("Expected both editable fill kinds")
        return
    }
    #expect(current.gradient.stops.first?.color == reference)
    #expect(reference != start)
    #expect(current.gradient.stops.last?.color.a == end.a)
    for depth in [BitDepth.sixteen, .thirtyTwo, .eight] {
        converted.convertColorMode(to: .rgb, depth: depth)
        #expect(converted.bitDepth == depth)
        if case .gradientFill(let next)? = converted.layer(layer.id)?.content {
            #expect(next == current)
        } else {
            Issue.record("Changing channel depth should retain the live fill")
        }
    }
    var onlyFill = doc
    onlyFill.layers = [layer]
    let profile = try CMYKProfile.generic()
    #expect(throws: CMYKDocumentError.self) { try onlyFill.convertedInks(profile: profile, format: .cmyk8) }
    var inks = Document(size: doc.size, layers: [Layer.pixels("Paint", format: .rgba8)])
    inks = try inks.convertedInks(profile: profile, format: .cmyk8)
    inks.layers.append(layer)
    #expect(throws: CMYKDocumentError.self) { try inks.validateInkStack() }
}
