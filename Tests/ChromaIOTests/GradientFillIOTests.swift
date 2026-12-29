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
        #expect(manifest["features"] as? [String] == ["gradient-fills", "layer-effect-drawing"])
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
            json.replacingOccurrences(of: "layer-effect-drawing", with: "cubic-shapes"),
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

/// A mask that starts full and subtracts an area clips the gradient outside that area. It has no finite bounds,
/// so the gradient keeps the canvas as its reference, and a PSD keeps the mask's contours.
@Test(arguments: [true, false])
func gradientFillKeepsAVectorMaskWithContourOperations(startsFilled: Bool) throws {
    func rect(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ operation: PathOperation?) -> Subpath {
        Subpath(anchors: [CGPoint(x: x, y: y), CGPoint(x: x + w, y: y), CGPoint(x: x + w, y: y + h), CGPoint(x: x, y: y + h)]
            .map { PathAnchor($0) }, isClosed: true, operation: operation)
    }
    let hole = rect(6, 2, 4, 4, .subtract)
    let path = VectorPath(name: "Clip", subpaths: startsFilled ? [hole] : [rect(2, 1, 12, 6, nil), hole])
    let fill = GradientFill(angle: 0)
    var layer = Layer(name: "Gradient Fill", content: .gradientFill(fill))
    layer.vectorMask = try #require(VectorMask(path: path))
    let doc = Document(size: IntSize(width: 20, height: 8), layers: [layer])
    #expect(fill.bounds(in: doc.bounds, for: layer)
        == (startsFilled ? doc.bounds : IntRect(x: 2, y: 1, width: 12, height: 6)))
    let cpu = CPUComposite(doc)
    #expect(cpu.pixel(at: IntPoint(x: 4, y: 3)).w == 1)
    #expect(cpu.pixel(at: IntPoint(x: 7, y: 3)).w == 0)
    #expect(cpu.pixel(at: IntPoint(x: 18, y: 3)).w == (startsFilled ? 1 : 0))
    var flat = PixelBuffer(width: doc.size.width, height: doc.size.height)
    for y in 0..<flat.height {
        for x in 0..<flat.width { flat.setPixel(x, y, cpu.pixel(at: IntPoint(x: x, y: y))) }
    }
    try withIOTestDirectory { directory in
        let url = directory.appendingPathComponent("cutout.psd")
        try DocumentIO.writePSD(doc, flattened: flat, to: url)
        let opened = try DocumentIO.read(from: url)
        let mask = try #require(opened.layers.first?.vectorMask)
        #expect(opened.layers.first?.kind == .gradientFill)
        #expect(mask.path.subpaths.map(\.operation) == path.subpaths.map(\.operation))
        #expect(mask.path.startsFilled == startsFilled)
        let again = CPUComposite(opened)
        for y in 0..<doc.size.height {
            for x in 0..<doc.size.width {
                let point = IntPoint(x: x, y: y)
                #expect(again.pixel(at: point) == cpu.pixel(at: point))
            }
        }
    }
}

/// The vector mask record's invert flag and unknown operations have no editable counterpart here.
@Test func psdVectorMaskRecordsChromaDoesNotDefineAreRefused() throws {
    let square = Subpath(anchors: [CGPoint(x: 1, y: 1), CGPoint(x: 5, y: 1), CGPoint(x: 5, y: 5)].map { PathAnchor($0) },
                         isClosed: true)
    let size = IntSize(width: 8, height: 8)
    let mask = try #require(VectorMask(path: VectorPath(name: "Clip", subpaths: [square])))
    let data = try #require(try PSDPathResources.writeVectorMask(mask, size: size))
    func read(_ offset: Int?, _ value: UInt8) throws -> VectorMask? {
        var changed = data
        if let offset { changed[offset] = value }
        var reader = ByteReader(changed)
        return try PSDPathResources.vectorMask(&reader, size: size)
    }
    // An 8-byte header, two 26-byte records, then the length record: selector, count, operation, rule.
    let length = 8 + 2 * 26
    #expect(try read(nil, 0) != nil)
    #expect(try read(7, 1) == nil)
    #expect(try read(length + 5, 4) == nil)
    #expect(try read(length + 7, 3) == nil)
    #expect(try read(8 + 26 + 3, 2) == nil)
}

@Test func gradientFillAngleWindingAndReleasedWriter() throws {
    let fill = GradientFill(style: .angle, angle: 17, scale: 0.75)
    var bytes = ByteReader(PSDEffects.writeGradientFill(fill))
    let descriptor = try PSDDescriptor.readVersioned(&bytes)
    #expect(descriptor.boolean("Rvrs") == false)
    #expect(descriptor.boolean("chromaReflectedAngle") == nil)
    let imported = PSDEffects.gradientFill(descriptor) { Issue.record("Unexpected loss") }
    #expect(imported == fill)
    let released = try #require(PSDEffects.gradientFill(descriptor, nativeWriter: true, keepsEarlierLook: true) {
        Issue.record("Unexpected loss")
    })
    #expect(released.usesCoverageDrawing == nil)
    #expect(!released.reflectedAngle)
    for original in [fill, released] {
        var mirrored = original
        mirrored.reflectedAngle.toggle()
        var reader = ByteReader(PSDEffects.writeGradientFill(mirrored))
        let copy = try PSDDescriptor.readVersioned(&reader)
        #expect(copy.boolean("Rvrs") == !mirrored.reflectedAngle)
        #expect((copy.boolean("chromaReflectedAngle") == true) == !mirrored.reflectedAngle)
        #expect(PSDEffects.gradientFill(copy, nativeWriter: true) { Issue.record("Unexpected loss") } == mirrored)
    }
    var releasedPlain = ByteReader(PSDEffects.writeGradientFill(released))
    let releasedCopy = try PSDDescriptor.readVersioned(&releasedPlain)
    #expect(releasedCopy.boolean("Rvrs") == true)
    #expect(releasedCopy.boolean("chromaReflectedAngle") == true)
    #expect(PSDEffects.gradientFill(releasedCopy, nativeWriter: true) { Issue.record("Unexpected loss") } == released)
    // A released writer without Version Info stored Rvrs=true + chromaReflectedAngle=true for a mirrored Angle fill.
    let legacyMirrored = try #require(PSDEffects.gradientFill(releasedCopy, nativeWriter: true, keepsEarlierLook: true) {
        Issue.record("Unexpected loss")
    })
    #expect(legacyMirrored.usesCoverageDrawing == nil && legacyMirrored.reflectedAngle && !legacyMirrored.reverse)
    let encoded = try JSONEncoder().encode(released)
    let decoded = try JSONDecoder().decode(GradientFill.self, from: encoded)
    #expect(decoded == released)
}

@Test(arguments: [false, true], [false, true])
func earlierAngleFillExportsMatchingDirectionForOtherReaders(reflected: Bool, reverse: Bool) throws {
    let size = IntSize(width: 24, height: 24)
    let ramp = Gradient(stops: [
        .init(location: 0, color: RGBA(r: 1, g: 0, b: 0)),
        .init(location: 1, color: RGBA(r: 0, g: 0, b: 1)),
    ])
    var fill = GradientFill(gradient: ramp, style: .angle, angle: 0, scale: 1, reverse: reverse)
    fill.usesCoverageDrawing = nil
    fill.reflectedAngle = reflected
    let original = Document(size: size, layers: [Layer(name: "Angle", content: .gradientFill(fill))])
    let originalImage = CPUComposite(original)

    // Strip Chroma's private descriptor keys to simulate another PSD reader.
    var bytes = ByteReader(PSDEffects.writeGradientFill(fill))
    let descriptor = try PSDDescriptor.readVersioned(&bytes)
    let foreign = PSDDescriptor(type: descriptor.type, entries: descriptor.entries.filter {
        $0.0 != "chromaReflectedAngle" && $0.0 != "chromaEarlierDrawing"
    })
    let importedForeign = try #require(PSDEffects.gradientFill(foreign) { Issue.record("Unexpected loss") })
    #expect(importedForeign.usesCoverageDrawing == true)
    let foreignDoc = Document(size: size, layers: [Layer(name: "Angle", content: .gradientFill(importedForeign))])
    let foreignImage = CPUComposite(foreignDoc)

    // Top-right (x=16, y=4) and bottom-right (x=16, y=20) lie on opposite sides of the 0° seam.
    for point in [IntPoint(x: 16, y: 4), IntPoint(x: 16, y: 20), IntPoint(x: 4, y: 12)] {
        let a = originalImage.pixel(at: point), b = foreignImage.pixel(at: point)
        #expect(abs(a.x - b.x) < 0.08 && abs(a.z - b.z) < 0.08,
                "reflected=\(reflected) reverse=\(reverse) at \(point): original=\(a) foreign=\(b)")
    }

    // Reopening the exported PSD in Chroma preserves the earlier fill unchanged.
    try withIOTestDirectory { directory in
        let url = directory.appendingPathComponent("old-angle.psd")
        try DocumentIO.writePSD(original, flattened: PixelBuffer(size: size), to: url)
        let reopened = try DocumentIO.read(from: url)
        guard case .gradientFill(let roundTripped)? = reopened.layers.first?.content else {
            Issue.record("Expected editable gradient fill")
            return
        }
        #expect(roundTripped == fill)
        let reopenedImage = CPUComposite(reopened)
        for point in [IntPoint(x: 16, y: 4), IntPoint(x: 16, y: 20), IntPoint(x: 4, y: 12)] {
            #expect(reopenedImage.pixel(at: point) == originalImage.pixel(at: point))
        }
    }
}
