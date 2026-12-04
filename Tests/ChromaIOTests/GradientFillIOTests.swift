import ChromaCore
import CoreGraphics
import Foundation
import Testing
@testable import ChromaIO

@Test func gradientFillNativeFeatureAndDamage() throws {
    try withIOTestDirectory { directory in
        let url = directory.appendingPathComponent("Gradient.chroma")
        let fill = GradientFill(gradient: .twoColor(.clear, RGBA(r: 3.123456, g: -0.25, b: 1)), style: .angle,
                                angle: 30, scale: 0.625, reverse: true, dither: true,
                                offset: SIMD2(0.25, -0.125), alignWithLayer: false)
        let layer = Layer(name: "Gradient Fill", content: .gradientFill(fill))
        let document = Document(size: IntSize(width: 12, height: 20), pixelFormat: .rgba32f,
                                layers: [Layer.group("Group", children: [layer])])
        try DocumentIO.writeNative(document, to: url)
        let manifest = try NativeAnnotationsTests.manifest(url)
        #expect(manifest["features"] as? [String] == ["gradient-fills"])
        let opened = try DocumentIO.read(from: url)
        guard case .gradientFill(let actual)? = opened.layer(layer.id)?.content else {
            Issue.record("Expected an editable gradient fill")
            return
        }
        #expect(actual == fill)
        let bytes = try Data(contentsOf: url)
        var reader = ByteReader(bytes)
        try reader.skip(12)
        let offset = try reader.u64(), length = try reader.u64()
        let json = String(decoding: bytes[offset..<offset + length], as: UTF8.self)
        for damaged in [
            json.replacingOccurrences(of: "gradient-fills", with: "cubic-shapes"),
            json.replacingOccurrences(of: #""scale":0.625"#, with: #""scale":0"#),
            json.replacingOccurrences(of: #""location":1"#, with: #""location":2"#)
        ] {
            #expect(damaged != json)
            var broken = Data(bytes.prefix(20))
            broken.appendBE(UInt64(damaged.utf8.count))
            broken.append(bytes[28..<offset])
            broken.append(contentsOf: damaged.utf8)
            broken.append(bytes[(offset + length)...])
            #expect(throws: IOError.self) { try NativeDocument.read(broken) }
        }
        var plain = document
        plain.updateLayer(layer.id) { $0.content = .solidColor(.white) }
        try DocumentIO.writeNative(plain, to: url)
        #expect(try NativeAnnotationsTests.manifest(url)["features"] == nil)
    }
}

@Test(arguments: ["psd", "psb"])
func gradientFillPSDAndPSBRoundTrip(fileExtension: String) throws {
    let stops = Gradient(stops: [
        .init(location: 0, color: .clear, midpoint: 0.25),
        .init(location: 0.5, color: RGBA(r: 0.25, g: 0.5, b: 1, a: 0.4), midpoint: 0.75),
        .init(location: 1, color: .white)
    ])
    let fill = GradientFill(gradient: stops, style: .diamond, angle: 45, scale: 0.75, reverse: true,
                            dither: true, offset: SIMD2(-0.125, 0.25))
    var layer = Layer(name: "Gradient Fill", content: .gradientFill(fill))
    layer.mask = LayerMask(size: IntSize(width: 7, height: 2), fill: 80, origin: IntPoint(x: 3, y: 2))
    let subpath = Subpath(anchors: [CGPoint(x: 3, y: 1), CGPoint(x: 9, y: 1), CGPoint(x: 9, y: 4), CGPoint(x: 3, y: 4)]
        .map { PathAnchor($0) }, isClosed: true)
    layer.vectorMask = try #require(VectorMask(path: VectorPath(name: "Clip", subpaths: [subpath]), isLinked: false))
    let doc = Document(size: IntSize(width: 12, height: 5), layers: [layer])
    try withIOTestDirectory { directory in
        let url = directory.appendingPathComponent("gradient").appendingPathExtension(fileExtension)
        let cpu = CPUComposite(doc)
        var flat = PixelBuffer(width: doc.size.width, height: doc.size.height)
        for y in 0..<flat.height {
            for x in 0..<flat.width { flat.setPixel(x, y, cpu.pixel(at: IntPoint(x: x, y: y))) }
        }
        try DocumentIO.writePSD(doc, flattened: flat, to: url)
        let data = try Data(contentsOf: url)
        #expect(data.range(of: Data("GdFl".utf8)) != nil)
        #expect(data[5] == (fileExtension == "psb" ? 2 : 1))
        let opened = try DocumentIO.read(from: url)
        let openedLayer = try #require(opened.layers.first)
        guard case .gradientFill(let actual) = openedLayer.content else {
            Issue.record("Expected an editable PSD gradient fill")
            return
        }
        #expect(actual == fill)
        #expect(openedLayer.mask?.value(atDocument: IntPoint(x: 4, y: 2)) == 80)
        #expect(openedLayer.vectorMask?.isLinked == false)
        #expect(actual.bounds(in: doc.bounds, for: openedLayer) == fill.bounds(in: doc.bounds, for: layer))
        #expect(LayerCoverage(openedLayer).revealsPixel(at: IntPoint(x: 4, y: 2)))
        #expect(!LayerCoverage(openedLayer).revealsPixel(at: .zero))
    }
}

@Test func gradientFillReadsHandWrittenPSDDescriptorAndSkipsNoise() throws {
    // Descriptor bytes use independent builders for the four-character IDs and OSType payloads.
    func code(_ tag: String) -> Data { Data(tag.utf8) }
    func word(_ n: UInt32) -> Data { withUnsafeBytes(of: n.bigEndian) { Data($0) } }
    func id(_ tag: String) -> Data { word(0) + code(tag) }
    func doubled(_ n: Double) -> Data { withUnsafeBytes(of: n.bitPattern.bigEndian) { Data($0) } }
    func object(_ tag: String, _ entries: [(String, Data)]) -> Data {
        entries.reduce(word(0) + id(tag) + word(UInt32(entries.count))) { $0 + id($1.0) + $1.1 }
    }
    func enumeration(_ kind: String, _ value: String) -> Data { code("enum") + id(kind) + id(value) }
    func unit(_ type: String, _ n: Double) -> Data { code("UntF") + code(type) + doubled(n) }
    func flag(_ on: Bool) -> Data { code("bool") + Data([on ? 1 : 0]) }
    func stop(_ position: UInt32, _ value: Double) -> Data {
        code("Objc") + object("Clrt", [
            ("Lctn", code("long") + word(position)),
            ("Clr ", code("Objc") + object("RGBC", ["Rd  ", "Grn ", "Bl  "].map { ($0, code("doub") + doubled(value)) }))
        ])
    }
    func bytes(_ form: String) -> Data {
        let colors = code("VlLs") + word(2) + stop(0, 0) + stop(4096, 255)
        let gradient = object("Grdn", [("GrdF", enumeration("GrdF", form)), ("Clrs", colors)])
        let offset = object("Pnt ", [("Hrzn", unit("#Prc", -25)), ("Vrtc", unit("#Prc", 12.5))])
        return word(16) + object("null", [
            ("Grad", code("Objc") + gradient), ("Type", enumeration("GrdT", "Rflc")),
            ("Angl", unit("#Ang", 35)), ("Scl ", unit("#Prc", 80)),
            ("Rvrs", flag(true)), ("Algn", flag(false)), ("Ofst", code("Objc") + offset)
        ])
    }
    var source = ByteReader(bytes("CstS"))
    guard case .gradientFill(let fill)? = try PSDAdjustments.read("GdFl", from: &source) else {
        Issue.record("Could not decode independent gradient bytes")
        return
    }
    #expect(fill == GradientFill(gradient: .twoColor(.black, .white), style: .reflected, angle: 35, scale: 0.8,
                                reverse: true, offset: SIMD2(-0.25, 0.125), alignWithLayer: false))
    var noise = ByteReader(bytes("ClNs"))
    #expect(try PSDAdjustments.read("GdFl", from: &noise) == nil)
    var truncated = ByteReader(Data(bytes("CstS").dropLast()))
    #expect(throws: IOError.self) { try PSDAdjustments.read("GdFl", from: &truncated) }
}
