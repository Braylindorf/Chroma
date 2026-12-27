import ChromaCore
import Foundation
import PrismColorApple
import Testing
@testable import ChromaIO

@Suite struct PSDAdjustmentRecordTests {
    /// One adjustment with an independent, following lock block. No pixel channels on the layer.
    private func open(_ key: String, _ body: Data, mode: UInt16 = 3, depth: UInt16 = 8) throws
        -> (adjustment: Adjustment?, canSave: Bool) {
        var extra = Data(count: 12)
        extra.append(contentsOf: "8BIM\(key)".utf8)
        extra.appendBE(UInt32(body.count))
        extra.append(body)
        if !body.count.isMultiple(of: 2) { extra.append(0) }
        extra.append(contentsOf: "8BIMlspf".utf8)
        extra.append(contentsOf: [0, 0, 0, 4, 0, 0, 0, 2])
        var layers = Data([0, 1]) + Data(count: 18)
        layers.append(contentsOf: "8BIMnorm".utf8)
        layers.append(contentsOf: [255, 0, 24, 0])
        try layers.appendSized(extra)
        var section = Data()
        try section.appendSized(layers)
        section.appendBE(UInt32(0))
        let planes: UInt16 = mode == 1 ? 1 : mode == 4 ? 4 : 3
        var file = Data("8BPS".utf8)
        for word: UInt16 in [1, 0, 0, 0, planes, 0, 1, 0, 1, depth, mode, 0, 0, 0, 0] { file.appendBE(word) }
        try file.appendSized(section)
        file.append(Data(count: 2 + Int(planes * depth / 8)))
        let input = try PSDReader.readForEditing(file, labProfile: { _ in .sRGB }, labConversion: .init())
        let layer = try #require(input.document.layers.first)
        #expect(layer.locks == .pixels)
        if case .adjustment(let adjustment) = layer.content { return (adjustment, input.canSaveInPlace) }
        return (nil, input.canSaveInPlace)
    }

    /// Check the declared length, payload and exact start of the next tag in the layered file.
    private func checkWrite(_ adjustment: Adjustment, _ key: String, _ expected: Data, mode: ColorMode = .rgb) throws {
        let pixels = PixelBuffer(width: 4, height: 4, fill: .white)
        var layer = Layer(name: "Edit", content: .adjustment(adjustment))
        let triangle = Subpath(anchors: [CGPoint.zero, CGPoint(x: 3, y: 1), CGPoint(x: 2, y: 3)].map { PathAnchor($0) }, isClosed: true)
        layer.vectorMask = VectorMask(path: VectorPath(name: "Clip", subpaths: [triangle]), isEnabled: false)
        var document = Document(size: pixels.size, layers: [.pixels("Base", buffer: pixels), layer])
        document.colorMode = mode
        try withIOTestDirectory { directory in
            for (depth, ext) in [(BitDepth.eight, "psd"), (.sixteen, "psd"), (.thirtyTwo, "psb")] where mode.supportedDepths.contains(depth) {
                document.bitDepth = depth
                let url = directory.appendingPathComponent("edit.\(ext)")
                try DocumentIO.writePSD(document, flattened: pixels, to: url)
                let file = try Data(contentsOf: url)
                let tag = try #require(file.range(of: Data("8BIM\(key)".utf8)))
                var bytes = ByteReader(file[tag.upperBound...])
                #expect(try bytes.u32() == expected.count)
                #expect(try bytes.bytes(expected.count) == expected)
                try bytes.skip(expected.count % 2)
                #expect(try bytes.bytes(8) == Data("8BIMvmsk".utf8))
            }
        }
    }

    @Test func photoFilterLength() throws {
        let short = Data([0, 2, 0, 0, 255, 255, 0, 0, 0, 0, 0, 0, 0, 0, 0, 25, 1])
        let full = short + Data(count: 3)
        var p = PhotoFilterParams()
        p.color = RGBA(r: 1, g: 0, b: 0)
        for bytes in [short, full] {
            let input = try open("phfl", bytes)
            #expect(input.adjustment == .photoFilter(p))
            #expect(input.canSave)
        }
        try checkWrite(.photoFilter(p), "phfl", full)
    }

    @Test func mixerRows() throws {
        let row = Data([0, 41, 0, 42, 0, 43, 0, 0, 255, 212])
        let mono = Data([0, 1, 0, 1]) + row + Data(count: 30)
        var p = ChannelMixerParams()
        p.monochrome = true
        p.red = SIMD4(41, 42, 43, -44)
        for bytes in [mono, mono.prefix(24)] {
            let input = try open("mixr", bytes)
            #expect(input.adjustment == .channelMixer(p))
            #expect(input.canSave)
        }
        try checkWrite(.channelMixer(p), "mixr", mono)
        p.monochrome = false
        let color = Data([0, 1, 0, 0]) + row
            + Data([0, 0, 0, 100, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 100, 0, 0, 0, 0]) + Data(count: 10)
        #expect(try open("mixr", color).adjustment == .channelMixer(p))
        try checkWrite(.channelMixer(p), "mixr", color)
        #expect(try !open("mixr", mono.prefix(22)).canSave)
    }

    @Test func blackWhiteTint() throws {
        func tint(_ enabled: Bool, _ type: String?) -> Data {
            var body = Data([0, 0, 0, 16]) + Data(count: 8) + Data("null".utf8)
            body.appendBE(UInt32(type == nil ? 1 : 2))
            body.appendBE(UInt32(7))
            body.append(contentsOf: "useTintbool".utf8)
            body.append(enabled ? 1 : 0)
            guard let type else { return body }
            body.appendBE(UInt32(9))
            body.append(contentsOf: "tintColorObjc".utf8)
            body.append(Data(count: 8))
            body.append(contentsOf: type.utf8)
            let keys = type == "RGBC" ? ["Rd  ", "Grn ", "Bl  "] : ["Gry "]
            body.appendBE(UInt32(keys.count))
            for key in keys {
                body.appendBE(UInt32(0))
                body.append(contentsOf: "\(key)long".utf8)
                body.appendBE(UInt32(type == "RGBC" ? 255 : 50))
            }
            return body
        }
        for type in [nil, "Grsc"] {
            #expect(try !open("blwh", tint(true, type), depth: 16).canSave)
        }
        for enabled in [true, false] {
            let input = try open("blwh", tint(enabled, enabled ? "RGBC" : "Grsc"), depth: 16)
            #expect(input.canSave)
            var p = BlackWhiteParams()
            if enabled { p.tint = .white }
            #expect(input.adjustment == .blackAndWhite(p))
            let body = try #require(PSDAdjustments.write(.blackAndWhite(p)).first?.1)
            let flag = try #require(body.range(of: Data("useTintbool".utf8)))
            #expect(body[flag.upperBound] == (enabled ? 1 : 0))
            try checkWrite(.blackAndWhite(p), "blwh", body)
        }
    }

    @Test func translucentTintRequiresConsent() {
        var p = BlackWhiteParams()
        p.tint = RGBA(white: 1, a: 0.5)
        let layer = Layer(name: "Tint", content: .adjustment(.blackAndWhite(p)))
        let document = Document(size: IntSize(width: 1, height: 1), layers: [layer])
        #expect(DocumentIO.psdSaveLosses(in: document) == [.adjustment(.blackAndWhite)])
    }

    @Test func labPhotoFilter() throws {
        let warm = Data([0, 2, 0, 7, 0x1a, 0x32, 0x0c, 0x80, 0x2e, 0xe0, 0, 0, 0, 0, 0, 25, 1, 0, 0, 0])
        let cool = Data([0, 2, 0, 7, 0x13, 0x88, 0xfc, 0x18, 0xf8, 0x30, 0, 0, 0, 0, 0, 70, 0, 0, 0, 0])
        let transform = try LabConversion(profile: WorkingColorProfile.sRGB.apple, direction: .labToDevice,
                                          options: InkConversionSettings().options())
        for (bytes, lab) in [(warm, SIMD4(67.06, 32, 120, 0)), (cool, SIMD4(50, -10, -20, 0))] {
            let input = try open("phfl", bytes)
            #expect(!input.canSave) // The PSD copy stores a converted RGB color.
            guard case .photoFilter(let p) = input.adjustment else {
                Issue.record("Missing editable Lab Photo Filter")
                continue
            }
            let rgb = try transform.convert(lab)
            for i in 0..<3 { #expect(abs(Double(p.color.simd[i]) - clamp(rgb[i], 0, 1)) < 0.001) }
            #expect(p.density == (bytes == warm ? 25 : 70))
            #expect(p.preserveLuminosity == (bytes == warm))
            let pixel = AdjustmentMath.apply(.photoFilter(p), to: SIMD4(0.5, 0.5, 0.5, 1))
            #expect(bytes == warm ? pixel.x > pixel.z : pixel.z > pixel.x)
            let saved = try #require(PSDAdjustments.write(.photoFilter(p)).first?.1)
            #expect(saved.prefix(4) == Data([0, 2, 0, 0]))
            #expect(saved.suffix(8) == bytes.suffix(8))
            #expect(try open("phfl", saved).canSave)
        }
        let gray = Data([0, 2, 0, 8, 0x13, 0x88, 0, 0, 0, 0, 0, 0, 0, 0, 0, 25, 1, 0, 0, 0])
        var p = PhotoFilterParams()
        p.color = RGBA(white: 0.5)
        #expect(try open("phfl", gray).adjustment == .photoFilter(p))
        #expect(try !open("phfl", warm.prefix(16)).canSave)
    }

    @Test func levelsChannels() throws {
        let neutral = Data([0, 0, 0, 255, 0, 0, 0, 255, 0, 100])
        let edit = Data([0, 0, 0, 255, 0, 0, 0, 120, 0, 100])
        func levels(_ channels: [Data]) -> Data {
            var body = Data([0, 2])
            for i in 0..<29 { body.append(i < channels.count ? channels[i] : neutral) }
            return body
        }
        let gray = levels([neutral, edit])
        var p = LevelsParams()
        p.rgb.outputWhite = 120.0 / 255
        for bytes in [gray, levels([edit])] {
            let input = try open("levl", bytes, mode: 1)
            #expect(input.canSave)
            #expect(input.adjustment == .levels(p))
            let pixel = AdjustmentMath.apply(try #require(input.adjustment), to: SIMD4(repeating: 1))
            #expect(pixel.x == pixel.y && pixel.y == pixel.z && abs(pixel.x - 120.0 / 255) < 0.001)
        }
        try checkWrite(.levels(p), "levl", gray, mode: .grayscale)
        p.red = p.rgb
        let both = levels([edit, edit])
        #expect(try open("levl", both).adjustment == .levels(p))
        try checkWrite(.levels(p), "levl", both)
        #expect(try !open("levl", both, mode: 1).canSave)
        #expect(try !open("levl", levels([neutral, neutral, neutral, neutral, edit])).canSave)
        for bytes in [gray, both, levels([edit]), levels([neutral, neutral, edit])] {
            let input = try open("levl", bytes, mode: 9)
            #expect(input.adjustment == nil)
            #expect(!input.canSave)
        }
        #expect(throws: IOError.self) { try open("levl", gray, mode: 4) }
        try checkLoss(.levels(p), modes: [.grayscale, .lab])
    }

    private func checkLoss(_ adjustment: Adjustment, modes: [ColorMode]) throws {
        var layer = Layer(name: "Edit", content: .adjustment(adjustment))
        layer.locks = .pixels
        layer.isVisible = false
        var document = Document(size: IntSize(width: 4, height: 4), layers: [layer])
        for mode in modes {
            document.colorMode = mode
            #expect(DocumentIO.psdSaveLosses(in: document) == [.adjustment(adjustment.kind)])
        }
    }

    @Test func curvesBitmap() throws {
        var inverted = Data([0, 0, 1, 0, 0, 0, 1, 0, 9])
        var points: [CurvePoint] = []
        for i in 0...8 {
            let x = i * 255 / 8
            inverted.append(contentsOf: [0, UInt8(255 - x), 0, UInt8(x)])
            points.append(CurvePoint(Float(x) / 255, Float(255 - x) / 255))
        }
        var p = CurvesParams()
        p.rgb = points
        let input = try open("curv", inverted)
        #expect(input.canSave)
        #expect(input.adjustment == .curves(p))
        let white = AdjustmentMath.apply(try #require(input.adjustment), to: SIMD4(repeating: 1))
        #expect(white == SIMD4(0, 0, 0, 1))

        let straight = Data([0, 2, 0, 0, 0, 0, 0, 255, 0, 255])
        let bend = Data([0, 3, 0, 0, 0, 0, 0, 219, 0, 128, 0, 255, 0, 255])
        let rows = straight + straight + bend + straight
        let full = Data([0, 0, 1, 0, 0, 0, 15]) + rows + Data([0])
        let legacy = Data([0, 0, 1, 0, 15]) + rows
        p = CurvesParams()
        p.green = [CurvePoint(0, 0), CurvePoint(128.0 / 255, 219.0 / 255), CurvePoint(1, 1)]
        let green = Data([0, 0, 1, 0, 0, 0, 4]) + bend
        let extra = Data("Crv ".utf8) + Data([0, 4, 0, 0, 0, 1, 0, 2])
        for body in [legacy, full, green, green + extra + bend] {
            let edit = try open("curv", body)
            #expect(edit.adjustment == .curves(p))
            #expect(edit.canSave)
        }
        try checkWrite(.curves(p), "curv", full)
        try checkLoss(.curves(p), modes: [.grayscale, .lab])
        for bad in [legacy + Data([1]), green + extra + straight, Data([0, 0, 1, 0, 0, 0, 0]),
                    Data([0, 0, 1, 0, 0, 0, 16]) + bend, Data([0, 0, 1, 0, 0, 0, 1, 0, 1, 0, 0, 0, 0]),
                    Data([0, 0, 1, 0, 0, 0, 1, 0, 2, 1, 0, 0, 0, 0, 255, 0, 255])] {
            #expect(try !open("curv", bad).canSave)
        }
        let gray = Data([0, 0, 1, 0, 0, 0, 2]) + bend + Data(count: 3)
        p.rgb = p.green
        p.green = CurvePoint.identity
        #expect(try open("curv", gray, mode: 1).adjustment == .curves(p))
        #expect(try !open("curv", gray, mode: 9).canSave)
        try checkWrite(.curves(p), "curv", gray, mode: .grayscale)
    }
}
