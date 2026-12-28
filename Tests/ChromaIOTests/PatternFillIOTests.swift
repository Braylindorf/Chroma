import ChromaCore
import Foundation
import Testing
@testable import ChromaIO

@Test func patternFillNativeSharesPixelsAndRejectsInvalidGeometry() throws {
    let pattern = Pattern(name: "Words", size: IntSize(width: 2, height: 1), words: [
        SIMD4(32769, 21012, 0, 65535), SIMD4(31312, 453, 50254, 0)
    ])
    let fill = PatternFill(pattern: pattern, scale: 0.625, angle: 24, offset: SIMD2(5, -2), linkWithLayer: false)
    var shifted = fill
    shifted.offset += SIMD2(2, 1)
    let first = Layer(name: "First", content: .patternFill(fill))
    let second = Layer(name: "Second", content: .patternFill(shifted))
    let size = IntSize(width: 12, height: 5)
    let doc = Document(size: size, pixelFormat: .rgba16u, layers: [first, Layer.group("Group", children: [second])])
    try withIOTestDirectory { directory in
        let url = directory.appendingPathComponent("pattern.chroma")
        try DocumentIO.writeNative(doc, to: url)
        let manifest = try NativeAnnotationsTests.manifest(url)
        #expect(manifest["features"] as? [String] == ["layer-effect-drawing", "pattern-fills"])
        #expect((manifest["patterns"] as? [Any])?.count == 1)
        let opened = try DocumentIO.read(from: url)
        guard case .patternFill(let a)? = opened.layer(first.id)?.content,
              case .patternFill(let b)? = opened.layer(second.id)?.content else {
            Issue.record("Expected both live fills")
            return
        }
        #expect(a == fill)
        #expect(b == shifted)
        #expect(a.storage === b.storage)
        #expect(a.pattern.rgba16 == pattern.rgba16)

        let bytes = try Data(contentsOf: url)
        var reader = ByteReader(bytes)
        try reader.skip(12)
        let offset = try reader.u64(), length = try reader.u64()
        let json = String(decoding: bytes[offset..<offset + length], as: UTF8.self)
        for damaged in [
            json.replacingOccurrences(of: "pattern-fills", with: "cubic-shapes"),
            json.replacingOccurrences(of: "layer-effect-drawing", with: "cubic-shapes"),
            json.replacingOccurrences(of: #""scale":0.625"#, with: #""scale":10.5"#),
            json.replacingOccurrences(of: #""width":2"#, with: #""width":2147483647"#)
        ] {
            #expect(damaged != json)
            var corrupt = Data(bytes.prefix(20))
            corrupt.appendBE(UInt64(damaged.utf8.count))
            corrupt.append(bytes[28..<offset])
            corrupt.append(contentsOf: damaged.utf8)
            corrupt.append(bytes[(offset + length)...])
            #expect(throws: IOError.self) { try NativeDocument.read(corrupt) }
        }
        // Without the field, tiles keep their smooth sampling, and the file doesn't need the feature.
        var earlier = doc, smooth = fill
        smooth.placement.usesPixelGrid = nil
        earlier.layers = [Layer(name: "Earlier", content: .patternFill(smooth))]
        try DocumentIO.writeNative(earlier, to: url)
        #expect(try NativeAnnotationsTests.manifest(url)["features"] as? [String] == ["pattern-fills"])
        #expect(try Data(contentsOf: url).range(of: Data("usesPixelGrid".utf8)) == nil)
        guard case .patternFill(let kept)? = try DocumentIO.read(from: url).layers.first?.content else {
            Issue.record("Expected a live fill")
            return
        }
        #expect(kept == smooth)
        // Tiles at 100% look the same either way.
        smooth.scale = 1
        smooth.angle = 0
        smooth.placement.usesPixelGrid = true
        earlier.layers = [Layer(name: "Aligned", content: .patternFill(smooth))]
        try DocumentIO.writeNative(earlier, to: url)
        #expect(try NativeAnnotationsTests.manifest(url)["features"] as? [String] == ["pattern-fills"])
        var plain = doc
        plain.layers = [Layer(name: "Solid", content: .solidColor(.white))]
        try DocumentIO.writeNative(plain, to: url)
        let legacy = try NativeAnnotationsTests.manifest(url)
        #expect(legacy["features"] == nil)
        #expect(legacy["patterns"] == nil)
    }
}

@Test(arguments: ["psd", "psb"], [false, true])
func patternFillPSDRoundTripAndCachedFallback(fileExtension: String, gray: Bool) throws {
    let pattern = Pattern(name: "Lattice", width: 3, height: 1,
                          rgba8: Data([255, 255, 255, 255, 128, 128, 128, 192, 0, 0, 0, 0]))
    let fill = PatternFill(pattern: pattern, scale: 1.5, angle: 90, offset: SIMD2(-1, 2), linkWithLayer: false)
    var layer = Layer(name: "Pattern", content: .patternFill(fill))
    layer.mask = LayerMask(size: IntSize(width: 4, height: 3), fill: 120)
    let size = IntSize(width: 11, height: 6)
    var doc = Document(size: size, layers: [layer])
    if gray { doc.convertColorMode(to: .grayscale, depth: .eight) }
    let cpu = CPUComposite(doc)
    var flat = PixelBuffer(width: size.width, height: size.height)
    for y in 0..<size.height {
        for x in 0..<size.width { flat.setPixel(x, y, cpu.pixel(at: IntPoint(x: x, y: y))) }
    }
    try withIOTestDirectory { directory in
        let url = directory.appendingPathComponent("pattern.\(fileExtension)")
        try DocumentIO.writePSD(doc, flattened: flat, to: url)
        let opened = try DocumentIO.read(from: url)
        guard case .patternFill(let actual)? = opened.layers.first?.content,
              case .patternFill(let expected)? = doc.layers.first?.content else {
            Issue.record("Expected live PSD pattern")
            return
        }
        #expect(actual.pattern == expected.pattern)
        #expect(abs(actual.angle - expected.angle) < 1e-9)
        #expect(abs(actual.scale - expected.scale) < 1e-9)
        #expect(actual.offset == expected.offset)
        #expect(actual.linkWithLayer == expected.linkWithLayer)
        #expect(opened.layers.first?.mask?.buffer == layer.mask?.buffer)
        var bytes = try Data(contentsOf: url)
        let range = try #require(bytes.range(of: Data("8BIMPatt".utf8)))
        let pt = try #require(bytes.range(of: Data("8BIMPtFl".utf8)))
        #expect(pt.lowerBound < range.lowerBound)
        bytes.replaceSubrange((range.lowerBound + 4)..<range.upperBound, with: Data("Pat2".utf8))
        try bytes.write(to: url)
        #expect(try DocumentIO.read(from: url).layers.first?.kind == .patternFill)
        bytes.replaceSubrange((range.lowerBound + 4)..<range.upperBound, with: Data("Pat3".utf8))
        try bytes.write(to: url)
        #expect(try DocumentIO.read(from: url).layers.first?.kind == .patternFill)
        // Keep the container length intact but set an unsupported pattern version.
        bytes[range.upperBound + 11] = 9
        try bytes.write(to: url)
        let fallback = try DocumentIO.read(from: url)
        #expect(fallback.layers.first?.kind == .pixels)
        #expect(fallback.layers.first?.raster?.surface.isEmpty == false)
        for y in 0..<size.height {
            for x in 0..<size.width {
                let point = IntPoint(x: x, y: y)
                let a = CPUComposite(fallback).pixel(at: point), b = cpu.pixel(at: point)
                #expect((0..<4).allSatisfy { abs(a[$0] - b[$0]) < 0.008 })
            }
        }
    }
}

/// Assemble a Grayscale virtual memory record independently of the resource writer.
@Test func patternFillReadsIndependentGrayPatternRecord() throws {
    func word(_ value: UInt32) -> Data {
        withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }
    let rect = word(0) + word(0) + word(1) + word(2)
    let channel = word(8) + rect + Data([0, 8, 0, 31, 207])
    let list = rect + word(1) + word(1) + word(UInt32(channel.count)) + channel + word(0) + word(0)
    let pattern = word(1) + word(1) + word(0) + word(1) + Data([0, 65, 1, 66])
        + word(3) + word(UInt32(list.count)) + list
    let padding = Data(count: (4 - pattern.count % 4) % 4)
    var data = ByteReader(word(UInt32(pattern.count)) + pattern + padding)
    var resources = PSDPatterns.Reader()
    resources.read(&data)
    let ref = PSDDescriptor(type: "Ptrn", entries: [("Idnt", .text("B"))])
    let descriptor = PSDDescriptor(type: "null", entries: [("Ptrn", .object(ref))])
    var block = ByteReader(descriptor.versionedBytes())
    let fill = try #require(try resources.fill(&block, gray: nil))
    #expect(fill.pattern.rgba8 == Data([31, 31, 31, 255, 207, 207, 207, 255]))
}

/// A placement or depth the descriptor can't hold is written as pixels that look the same. The rest stays live.
@Test func patternFillPSDKeepsWhatTheDescriptorHolds() throws {
    let size = IntSize(width: 24, height: 18)
    let cells = Pattern(name: "Cells", width: 2, height: 1, rgba8: Data([255, 0, 0, 255, 0, 0, 255, 255]))
    let base = PatternFill(pattern: cells, scale: 3)
    let triangle = Subpath(anchors: [CGPoint(x: 2, y: 2), CGPoint(x: 22, y: 3), CGPoint(x: 12, y: 16)].map { PathAnchor($0) }, isClosed: true)
    let deep = Pattern(name: "Deep", size: IntSize(width: 1, height: 1), words: [SIMD4(30001, 20002, 10003, 65535)])
    let cases: [(String, PatternFill, LayerKind)] = [
        ("Turned", base.applying(CGAffineTransform(rotationAngle: 0.4).scaledBy(x: 1.5, y: 1.5)), .patternFill),
        ("Stretched", base.applying(CGAffineTransform(scaleX: 2, y: 1)), .pixels),
        ("Mirrored", base.applying(CGAffineTransform(scaleX: -1, y: 1)), .pixels),
        ("Bounded", base.bounded(to: IntRect(x: 3, y: 3, width: 12, height: 9)), .pixels),
        ("Deep", PatternFill(pattern: deep), .pixels)
    ]
    try withIOTestDirectory { directory in
        for (name, fill, kind) in cases {
            var layer = Layer(name: name, content: .patternFill(fill))
            if kind == .patternFill { layer.vectorMask = VectorMask(path: VectorPath(name: "Clip", subpaths: [triangle])) }
            let doc = Document(size: size, layers: [layer]), cpu = CPUComposite(doc)
            var flat = PixelBuffer(size: size)
            for y in 0..<size.height { for x in 0..<size.width { flat.setPixel(x, y, cpu.pixel(at: IntPoint(x: x, y: y))) } }
            let url = directory.appendingPathComponent(name + ".psd")
            try DocumentIO.writePSD(doc, flattened: flat, to: url)
            let opened = try DocumentIO.read(from: url)
            #expect(opened.layers.first?.kind == kind, "\(name)")
            #expect((opened.layers.first?.vectorMask != nil) == (kind == .patternFill), "\(name)")
            let again = CPUComposite(opened)
            for y in 0..<size.height {
                for x in 0..<size.width {
                    let a = again.pixel(at: IntPoint(x: x, y: y)), b = cpu.pixel(at: IntPoint(x: x, y: y))
                    #expect((0..<4).allSatisfy { abs(a[$0] - b[$0]) < 0.01 }, "\(name) \(x) \(y)")
                }
            }
        }
    }
}

/// Indexed pattern records carry interleaved RGB triples, then the palette size and transparent index.
@Test func patternFillReadsIndexedPatternRecord() throws {
    func word(_ value: UInt32) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }
    func read(_ depth: UInt32, count: UInt16 = 256) throws -> PatternFill? {
        let rect = word(0) + word(0) + word(1) + word(3)
        let plane = word(depth) + rect + Data([0, UInt8(depth), 0, 2, 1, 255])
        let list = rect + word(1) + word(1) + word(UInt32(plane.count)) + plane + word(0) + word(0)
        var pattern = word(1) + word(2) + word(0) + word(1) + Data([0, 65, 1, 66])
        pattern.append(Data([0, 0, 0, 31, 73, 64, 209, 18, 95]) + Data(count: 3 * 253))
        pattern.appendBE(count)
        pattern.appendBE(UInt16(255))
        pattern.append(word(3) + word(UInt32(list.count)) + list)
        var patterns = Data()
        try PSDStructure.appendTaggedBlock("Patt", word(UInt32(pattern.count)) + pattern, to: &patterns, alignment: 4)
        let ref = PSDDescriptor(type: "Ptrn", entries: [("Idnt", .text("B"))])
        let descriptor = PSDDescriptor(type: "null", entries: [("Ptrn", .object(ref))])
        let result = try PSDLayerRecordTests().open(blocks: [("PtFl", descriptor.versionedBytes())], patterns: patterns)
        #expect(!result.canSaveInPlace)
        guard case .patternFill(let fill)? = result.document.layers.first?.content else { return nil }
        return fill
    }
    let fill = try #require(try read(8))
    #expect(fill.pattern.rgba8 == Data([209, 18, 95, 255, 31, 73, 64, 255, 0, 0, 0, 0]))
    #expect(try read(16) == nil)
    #expect(try read(8, count: 2) == nil)
}
