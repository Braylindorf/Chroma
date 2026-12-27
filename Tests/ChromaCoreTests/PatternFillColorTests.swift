import ChromaCore
import Foundation
import Testing

@Test func patternFillDepthProjectionKeepsStraightCodesAndCoverage() throws {
    let size = IntSize(width: 3, height: 1)
    let pattern = Pattern(name: "Cells", width: 3, height: 1, rgba8: Data([
        42, 85, 167, 177, 123, 195, 63, 0, 193, 193, 193, 255
    ]))
    let layer = Layer(name: "Pattern", content: .patternFill(PatternFill(pattern: pattern)))
    var doc = Document(size: size, layers: [layer])
    doc.convertPixelFormat(to: .rgba16u)
    guard case .patternFill(let words)? = doc.layers.first?.content else { Issue.record("Missing pattern fill"); return }
    let widened = try #require(words.pattern.rgba16)
    let expected = pattern.rgba8.map { UInt16($0) * 257 }
    #expect(widened.withUnsafeBytes { Array($0.bindMemory(to: UInt16.self)) } == expected)
    doc.convertPixelFormat(to: .rgba8)
    guard case .patternFill(let bytes)? = doc.layers.first?.content else { Issue.record("Missing pattern fill"); return }
    #expect(bytes.pattern == pattern)
    doc.convertColorMode(to: .bitmap, depth: .one)
    #expect(doc.layers.first?.kind == .patternFill)
    let cpu = CPUComposite(doc)
    #expect(cpu.pixel(at: IntPoint(x: 1, y: 0)) == .zero)
    #expect(cpu.pixel(at: IntPoint(x: 2, y: 0)) == .one)
}

@Test func patternFillIsRefusedByNativeCMYK() throws {
    let profile = try PressFixtures.profile()
    let size = IntSize(width: 4, height: 3)
    let pattern = Pattern.builtInPresets[0]
    var layer = Layer(name: "Pattern Fill", content: .patternFill(PatternFill(pattern: pattern)))
    layer.isVisible = false
    let rgb = Document(size: size, layers: [layer])
    #expect(throws: CMYKDocumentError.self) { try rgb.convertedInks(profile: profile, format: .cmyk8) }
    var inks = Document(size: size, inkFormat: .cmyk8, profile: profile)
    inks.layers.append(layer)
    #expect(throws: CMYKDocumentError.self) { try inks.validateInkStack() }
}

@Test func patternFillProfileConversionMatchesExactRasterCodes() throws {
    let size = IntSize(width: 2, height: 1)
    let words: [SIMD4<UInt16>] = [SIMD4(52241, 31004, 10301, 51561), SIMD4(1031, 44003, 23111, 0)]
    let pattern = Pattern(name: "Press patch", size: size, words: words)
    let fill = PatternFill(pattern: pattern)
    var raster = RasterContent(format: .rgba16u)
    try words.withUnsafeBytes { bytes in
        raster.writeExact16Words(in: IntRect(size: size), from: try #require(bytes.baseAddress))
    }
    #expect(raster.exact16Pixel(at: IntPoint(x: 1, y: 0)) == words[1])
    let live = Layer(name: "Pattern", content: .patternFill(fill))
    let stored = Layer(name: "Raster", content: .pixels(raster))
    let document = Document(size: size, pixelFormat: .rgba16u, layers: [live, stored])
    let converted = try document.convertingRGBProfile(to: .displayP3)
    guard case .patternFill(let actual)? = converted.layer(live.id)?.content else {
        Issue.record("Expected a live pattern")
        return
    }
    let plane = try #require(actual.pattern.rgba16)
    let actualWords = plane.withUnsafeBytes { Array($0.bindMemory(to: SIMD4<UInt16>.self)) }
    let reference = try #require(converted.layer(stored.id)?.raster)
    for i in words.indices {
        #expect(actualWords[i] == reference.exact16Pixel(at: IntPoint(x: i, y: 0)))
        #expect(actualWords[i].w == words[i].w)
    }
    #expect(actualWords != words)
}

/// Fills with the same name and identity are equal only when their pixels are.
@Test func patternFillEqualityComparesPixels() {
    let first = Pattern(name: "Cell", width: 1, height: 1, rgba8: Data([255, 0, 0, 255]))
    var second = Pattern(name: "Cell", width: 1, height: 1, rgba8: Data([0, 0, 255, 255]))
    second.id = first.id
    #expect(PatternFill(pattern: first) == PatternFill(pattern: first))
    #expect(PatternFill(pattern: first) != PatternFill(pattern: second))
}

/// A deeper pattern than its document takes the document's depth when its colors are converted.
@Test func patternFillDeeperThanItsDocumentConvertsToTheDocumentsDepth() throws {
    let size = IntSize(width: 2, height: 1)
    let words: [SIMD4<UInt16>] = [SIMD4(52428, 13107, 0, 65535), SIMD4(0, 39321, 26214, 65535)]
    let live = Layer(name: "Pattern", content: .patternFill(PatternFill(pattern: Pattern(name: "Deep", size: size, words: words))))
    var bytes = PixelBuffer(size: size)
    for (i, word) in words.enumerated() { bytes.setPixel(i, 0, SIMD4<Float>(word) / 65535) }
    let stored = Layer.pixels("Raster", buffer: bytes)
    let converted = try Document(size: size, layers: [live, stored]).convertingRGBProfile(to: .displayP3)
    guard case .patternFill(let actual)? = converted.layer(live.id)?.content else { Issue.record("Expected a live pattern"); return }
    #expect(actual.pattern.rgba16 == nil && actual.isValid)
    let reference = try #require(converted.layer(stored.id)?.raster)
    for x in 0..<2 {
        let a = actual.pattern.premultipliedPixel(atX: x, y: 0), b = reference.pixel(atDocument: IntPoint(x: x, y: 0))
        #expect((0..<4).allSatisfy { abs(a[$0] - b[$0]) < 0.006 }, "\(a) \(b)")
    }
}

/// Between two reductions the sampler blends both, so shrinking fades a pattern into its average without a jump.
@Test func patternFillBlendsItsReductions() {
    let bars = Pattern(name: "Bars", width: 2, height: 1, rgba8: Data([0, 0, 0, 255, 255, 255, 255, 255]))
    var fill = PatternFill(pattern: bars, scale: 0.5.squareRoot())
    fill.placement.usesPixelGrid = nil
    for x in 0..<9 {
        let place = ((Double(x) + 0.5) / fill.scale).truncatingRemainder(dividingBy: 2)
        let full = 1 - abs((place + 1.5).truncatingRemainder(dividingBy: 2) - 1)
        let expected = Float(full) * 0.5 + 0.25
        #expect(abs(fill.sampler().pixel(at: IntPoint(x: x, y: 0)).x - expected) < 0.0001)
    }
}

@Test func patternOverlayConvertsItsSharedPixelsAndUsesNativeCMYKEffectRules() throws {
    let size = IntSize(width: 2, height: 1)
    let tile = Pattern(name: "Patch", size: size, words: [
        SIMD4(52241, 31004, 10301, 51561), SIMD4(1031, 44003, 23111, 0)
    ])
    let fill = PatternFill(pattern: tile, angle: 23, offset: SIMD2(6, -2))
    var styled = Layer.pixels("Overlay", buffer: PixelBuffer(width: size.width, height: size.height, fill: .white), format: .rgba16u)
    styled.style = LayerStyle()
    styled.style?.patternOverlay = PatternOverlayEffect(fill: fill)
    let live = Layer(name: "Fill", content: .patternFill(fill))
    let document = Document(size: size, pixelFormat: .rgba16u, layers: [live, styled])
    let converted = try document.convertingRGBProfile(to: .displayP3)
    let overlay = try #require(converted.layer(styled.id)?.style?.patternOverlay?.fill)
    guard case .patternFill(let reference)? = converted.layer(live.id)?.content else {
        Issue.record("Expected a live pattern to compare")
        return
    }
    #expect(overlay == reference)
    #expect(overlay.pattern != tile)
    #expect(overlay.offset == fill.offset)

    let profile = try PressFixtures.profile()
    let styledOnly = Document(size: size, pixelFormat: .rgba16u, layers: [styled])
    #expect(throws: CMYKDocumentError.self) { try styledOnly.convertedInks(profile: profile, format: .cmyk16) }
    var inks = Document(size: size, inkFormat: .cmyk8, profile: profile)
    inks.layers[0].style = styled.style
    #expect(throws: CMYKDocumentError.self) { try inks.validateInkStack() }
}

/// The overlay's pixels take the document's depth and mode with the rest of the layer.
@Test func patternOverlayFollowsDepthAndMode() throws {
    var layer = Layer.pixels("Overlay")
    layer.style = LayerStyle()
    layer.style?.patternOverlay = PatternOverlayEffect(pattern: Pattern(name: "Red", width: 1, height: 1, rgba8: Data([255, 0, 0, 255])))
    var doc = Document(size: IntSize(width: 2, height: 2), layers: [layer])
    doc.convertPixelFormat(to: .rgba16u)
    #expect(doc.layers.first?.style?.patternOverlay?.pattern.rgba16?.count == 8)
    doc.convertColorMode(to: .grayscale, depth: .sixteen)
    let pixel = try #require(doc.layers.first?.style?.patternOverlay).pattern.premultipliedPixel(atX: 0, y: 0)
    #expect(pixel.x == pixel.y && pixel.y == pixel.z && pixel.x > 0.1 && pixel.x < 0.9)
}
