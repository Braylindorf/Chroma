import ChromaCore
import Foundation
import PrismColorApple
import Testing
@testable import ChromaIO

@Suite struct PSDAdjustmentRecordTests {
    /// One adjustment with an independent, following lock block. No pixel channels on the layer.
    private func open(_ key: String, _ body: Data, mode: UInt16 = 3, depth: UInt16 = 8) throws
        -> (adjustment: Adjustment?, canSave: Bool) {
        try open([(key, body)], mode: mode, depth: depth)
    }

    private func open(_ blocks: [(String, Data)], mode: UInt16, depth: UInt16) throws
        -> (adjustment: Adjustment?, canSave: Bool) {
        var extra = Data(count: 12)
        for (key, body) in blocks {
            extra.append(contentsOf: "8BIM\(key)".utf8)
            extra.appendBE(UInt32(body.count))
            extra.append(body)
            if !body.count.isMultiple(of: 2) { extra.append(0) }
        }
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
                let reopened = try PSDReader.read(file)
                guard case .adjustment(let result) = reopened.layers.last?.content else {
                    Issue.record("Missing \(key) in \(depth)-bit \(ext)")
                    continue
                }
                #expect(result == adjustment)
            }
        }
    }

    @Test func adjustmentPadding() throws {
        for (key, adjustment, short, length) in shortRecords {
            let full = short + Data(count: length - short.count)
            for body in [short, full] {
                let input = try open(key, body)
                #expect(input.canSave)
                #expect(input.adjustment == adjustment)
            }
            try checkWrite(adjustment, key, full)
        }
    }

    private var shortRecords: [(String, Adjustment, Data, Int)] {
        var exposure = ExposureParams()
        exposure.exposure = 0.25
        let exp = Data([0, 1, 62, 128, 0, 0, 0, 0, 0, 0, 63, 128, 0, 0])
        var balance = ColorBalanceParams()
        balance.midtones = SIMD3(-4, 12, -10)
        let colors = Data(count: 6) + Data([255, 252, 0, 12, 255, 246]) + Data(count: 6) + Data([1])

        let header = Data([0, 0, 0, 16, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0]) + Data("null".utf8)
        var vibrance = VibranceParams()
        vibrance.vibrance = 43
        vibrance.saturation = -17
        var vivid = header + Data([0, 0, 0, 2, 0, 0, 0, 8]) + Data("vibrancelong".utf8)
        vivid.append(contentsOf: [0, 0, 0, 43, 0, 0, 0, 0])
        vivid.append(contentsOf: "Strtlong".utf8)
        vivid.append(contentsOf: [255, 255, 255, 239])

        var mono = BlackWhiteParams()
        mono.tint = .white
        let tinted = blackWhiteRecord(enabled: true, rgb: [255, 255, 255])
        return [("expA", .exposure(exposure), exp, 16), ("blnc", .colorBalance(balance), colors, 20),
                ("vibA", .vibrance(vibrance), vivid, 60), ("blwh", .blackAndWhite(mono), tinted, 244)]
    }

    private func blackWhiteRecord(enabled: Bool, rgb: [Double]) -> Data {
        let header = Data([0, 0, 0, 16, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0]) + Data("null".utf8)
        var tinted = header + Data([0, 0, 0, 8])
        for (key, value) in [("Rd  doub", 40), ("Yllwlong", 60), ("Grn doub", 40),
                             ("Cyn long", 60), ("Bl  doub", 20), ("Mgntlong", 80)] {
            tinted.appendBE(UInt32(0))
            tinted.append(contentsOf: key.utf8)
            if key.hasSuffix("doub") { tinted.appendBE(Double(value).bitPattern) }
            else { tinted.appendBE(Int32(value)) }
        }
        tinted.appendBE(UInt32(7))
        tinted.append(contentsOf: "useTintbool".utf8)
        tinted.append(contentsOf: [enabled ? 1 : 0, 0, 0, 0, 9])
        tinted.append(contentsOf: "tintColorObjc".utf8)
        tinted.append(contentsOf: [0, 0, 0, 1, 0, 0, 0, 0, 0, 0])
        tinted.append(contentsOf: "RGBC".utf8)
        tinted.appendBE(UInt32(3))
        for (key, component) in zip(["Rd  doub", "Grn doub", "Bl  doub"], rgb) {
            tinted.appendBE(UInt32(0))
            tinted.append(contentsOf: key.utf8)
            tinted.appendBE(component.bitPattern)
        }
        return tinted
    }

    @Test func inactiveBlackWhiteTintSurvivesNativeAndPSDSaves() throws {
        let block = blackWhiteRecord(enabled: false, rgb: [63.75, 127.5, 191.25]) + Data(count: 3)
        let input = try open("blwh", block)
        #expect(input.canSave)
        let adjustment = try #require(input.adjustment)
        guard case .blackAndWhite(let p) = adjustment else {
            Issue.record("Missing Black & White")
            return
        }
        #expect(p.tint == nil)
        #expect(try PSDAdjustments.write(adjustment).first?.1 == block)

        let layer = Layer(name: "Renamed", content: .adjustment(adjustment))
        let document = Document(size: IntSize(width: 4, height: 4), layers: [layer])
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("tint.chroma")
            try DocumentIO.writeNative(document, to: url)
            let reopened = try DocumentIO.read(from: url)
            guard case .adjustment(.blackAndWhite(var settings)) = reopened.layers.first?.content else {
                Issue.record("Missing Black & White after native save")
                return
            }
            #expect(settings == p)
            try checkWrite(.blackAndWhite(settings), "blwh", block)
            settings.tintEnabled = true
            #expect(settings.tint == RGBA(r: 0.25, g: 0.5, b: 0.75))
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
        #expect(try !open("blwh", tint(true, nil), depth: 16).canSave)
        #expect(try open("blwh", tint(false, nil), depth: 16).canSave)
        #expect(try !open("blwh", tint(false, "Lab "), depth: 16).canSave)
        for enabled in [true, false] {
            let gray = try open("blwh", tint(enabled, "Grsc"), depth: 16)
            #expect(!gray.canSave)
            var swatch = BlackWhiteParams()
            swatch.tint = RGBA(white: 0.5)
            swatch.tintEnabled = enabled
            #expect(gray.adjustment == .blackAndWhite(swatch))

            let input = try open("blwh", tint(enabled, "RGBC"), depth: 16)
            #expect(input.canSave)
            var p = BlackWhiteParams()
            p.tint = .white
            p.tintEnabled = enabled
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
        for enabled in [true, false] {
            p.tintEnabled = enabled
            let layer = Layer(name: "Tint", content: .adjustment(.blackAndWhite(p)))
            let document = Document(size: IntSize(width: 1, height: 1), layers: [layer])
            #expect(DocumentIO.psdSaveLosses(in: document) == [.adjustment(.blackAndWhite)])
        }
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

    private let neutralSet = Data([0, 0, 0, 255, 0, 0, 0, 255, 0, 100])
    private let editedSet = Data([0, 0, 0, 255, 0, 0, 0, 120, 0, 100])

    private func levelsRecord(_ channels: [Data], extended: Bool = false) -> Data {
        var body = Data([0, 2])
        for i in 0..<29 { body.append(i < channels.count ? channels[i] : neutralSet) }
        if extended {
            body.append(contentsOf: "Lvls".utf8)
            body.append(contentsOf: [0, 3, 0, 62])
            for _ in 29..<62 { body.append(neutralSet) }
            body.append(contentsOf: [0, 0])
        }
        return body
    }

    /// Fixed records for every kind the legacy writer could store as a layer.
    @Test(arguments: [UInt16(1), 3, 9], [UInt16(8), 16])
    func legacyAdjustmentLayers(mode: UInt16, depth: UInt16) throws {
        var kinds = Set<AdjustmentKind>()
        func check(_ expected: Adjustment, _ blocks: [(String, Data)]) throws {
            kinds.insert(expected.kind)
            let input = try open(blocks, mode: mode, depth: depth)
            #expect(input.adjustment == expected, "Legacy \(expected.kind) in mode \(mode) at \(depth) bits")
        }
        for (key, adjustment, short, _) in shortRecords { try check(adjustment, [(key, short)]) }
        let brightness = PSDDescriptor(type: "null", entries: [
            ("Vrsn", .number(1)), ("Brgh", .number(20)), ("Cntr", .number(-10)), ("means", .number(127)),
            ("Lab ", .boolean(false)), ("useLegacy", .boolean(false)), ("Auto", .boolean(false))
        ]).versionedBytes()
        try check(.brightnessContrast(.init(brightness: 20, contrast: -10)),
                  [("brit", Data([0, 0, 0, 0, 0, 127, 0, 0])), ("CgEd", brightness + Data(count: (4 - brightness.count % 4) % 4))])
        var levels = LevelsParams()
        levels.rgb.outputWhite = 120.0 / 255
        levels.green = levels.rgb
        try check(.levels(levels), [("levl", levelsRecord([editedSet, neutralSet, editedSet]))])
        var curves = Data([0, 0, 1, 0, 15])
        for _ in 0..<4 { curves.append(contentsOf: [0, 2, 0, 0, 0, 0, 0, 255, 0, 255]) }
        try check(.curves(.init()), [("curv", curves)])
        var hue = Data()
        for word: UInt16 in [2, 0, 0, 25, 0, 0, 0, 0] { hue.appendBE(word) }
        for start: UInt16 in [315, 15, 75, 135, 195, 255] {
            for step: UInt16 in [0, 30, 60, 90] { hue.appendBE((start + step) % 360) }
            hue.append(Data(count: 6))
        }
        var master = HueSaturationParams()
        master.inactiveValues = SIMD3(0, 25, 0)
        try check(.hueSaturation(master), [("hue2", hue)])
        var filter = PhotoFilterParams()
        filter.color = .white
        try check(.photoFilter(filter), [("phfl", Data([0, 2, 0, 0, 255, 255, 255, 255, 255, 255, 0, 0, 0, 0, 0, 25, 1]))])
        var mixer = ChannelMixerParams()
        mixer.monochrome = true
        try check(.channelMixer(mixer), [("mixr", Data([0, 1, 0, 1, 0, 100]) + Data(count: 18))])
        try check(.selectiveColor(.init()), [("selc", Data([0, 1]) + Data(count: 82))])
        try check(.invert, [("nvrt", Data())])
        try check(.posterize(levels: 4), [("post", Data([0, 4, 0, 0]))])
        try check(.threshold(level: 128.0 / 255), [("thrs", Data([0, 128, 0, 0]))])
        var gradient = Data([0, 1, 0, 0])
        gradient.appendUnicode("Black, White\0")
        for word: UInt16 in [2, 0, 0, 0, 50, 0, 0, 0, 0, 0, 0, 4096, 0, 50, 0, 65535, 65535, 65535, 0,
                             2, 0, 0, 0, 50, 100, 0, 4096, 0, 50, 100, 2, 4096, 32] { gradient.appendBE(word) }
        gradient.append(Data(count: 32))
        try check(.gradientMap(.init()), [("grdm", gradient)])
        #expect(kinds == Set(AdjustmentKind.allCases.filter(\.supportsLayer)))
    }

    @Test func levelsExtensions() throws {
        let base = levelsRecord([editedSet])
        let short = Data([0x6c, 0x73, 0, 3, 0, 33]) + neutralSet + neutralSet + neutralSet
        let normal = Data("Lvls".utf8) + Data([0, 3, 0, 33]) + neutralSet + neutralSet + neutralSet + neutralSet
        var p = LevelsParams()
        p.rgb.outputWhite = 120.0 / 255
        for tail in [short, normal] {
            let input = try open("levl", base + tail)
            #expect(input.adjustment == .levels(p))
            #expect(input.canSave)
        }
        let unknown = base + Data("????".utf8) + Data(count: 4)
        let extraEdit = base + normal.dropLast(10) + editedSet
        for bytes in [base.prefix(42), base.prefix(43), base + short.dropLast(10), base + normal.dropLast(10),
                      unknown, extraEdit, levelsRecord([editedSet, neutralSet, neutralSet, neutralSet, editedSet])] {
            let input = try open("levl", bytes)
            #expect(input.adjustment == .levels(p))
            #expect(!input.canSave)
        }
        #expect(try !open("levl", base.prefix(41)).canSave)
    }

    @Test func legacyGrayLevels() throws {
        var p = LevelsParams()
        p.rgb.outputWhite = 120.0 / 255
        let single = try open("levl", levelsRecord([neutralSet, editedSet]), mode: 1)
        #expect(single.adjustment == .levels(p))
        #expect(single.canSave)
        p.red = p.rgb
        let mixed = try open("levl", levelsRecord([editedSet, editedSet]), mode: 1)
        #expect(mixed.adjustment == .levels(p))
        #expect(!mixed.canSave)
        try checkLoss(.levels(p), modes: [.grayscale])
    }

    @Test func levelsChannels() throws {
        let neutral = Data([0, 0, 0, 255, 0, 0, 0, 255, 0, 100])
        let edit = Data([0, 0, 0, 255, 0, 0, 0, 120, 0, 100])
        func levels(_ channels: [Data]) -> Data {
            var body = Data([0, 2])
            for i in 0..<27 { body.append(i < channels.count ? channels[i] : neutral) }
            body.append(Data(count: 20))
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
        let fullGray = levelsRecord([neutral, edit], extended: true)
        #expect(fullGray.count == 632)
        #expect(try open("levl", fullGray, mode: 1).canSave)
        try checkWrite(.levels(p), "levl", fullGray, mode: .grayscale)
        p.red = p.rgb
        let both = levels([edit, edit])
        #expect(try open("levl", both).adjustment == .levels(p))
        try checkWrite(.levels(p), "levl", levelsRecord([edit, edit], extended: true))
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

    @Test func levelsReservedSets() throws {
        let neutral = Data([0, 0, 0, 255, 0, 0, 0, 255, 0, 100])
        var prefix = Data([0, 2, 0, 8, 0, 241, 0, 0, 0, 255, 0, 125])
        for _ in 1..<27 { prefix.append(neutral) }
        let extra = Data("Lvls".utf8) + Data([0, 3, 0, 30]) + neutral
        var p = LevelsParams()
        p.rgb.inputBlack = 8.0 / 255
        p.rgb.inputWhite = 241.0 / 255
        p.rgb.gamma = 1.25
        for reserved in [Data(count: 20), neutral + neutral, Data(repeating: 255, count: 20)] {
            for tail in [Data(), extra] {
                let input = try open("levl", prefix + reserved + tail)
                #expect(input.adjustment == .levels(p))
                #expect(input.canSave)
            }
        }
        #expect(try !open("levl", prefix + Data(count: 19)).canSave)
        #expect(try !open("levl", prefix.dropLast(10) + Data(count: 30)).canSave)
        try checkWrite(.levels(p), "levl", levelsRecord([prefix[2..<12]], extended: true))
    }

    @Test func legacyLabLevels() throws {
        let neutral = Data([0, 0, 0, 255, 0, 0, 0, 255, 0, 100])
        let edit = Data([0, 0, 0, 255, 0, 0, 0, 120, 0, 140])
        var legacy = Data([0, 2]) + edit + neutral + edit + neutral
        for _ in 4..<29 { legacy.append(neutral) }
        var p = LevelsParams()
        p.rgb.gamma = 1.4
        p.rgb.outputWhite = 120.0 / 255
        p.green = p.rgb
        for depth: UInt16 in [8, 16] {
            let input = try open("levl", legacy, mode: 9, depth: depth)
            #expect(input.adjustment == .levels(p))
            #expect(!input.canSave)
        }
        try checkLoss(.levels(p), modes: [.lab])
        let extended = legacy + Data("Lvls".utf8) + Data([0, 3, 0, 29])
        let lab = try open("levl", extended, mode: 9)
        #expect(lab.adjustment == nil)
        #expect(!lab.canSave)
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

    @Test func emptyCurvesBitmap() throws {
        let short = Data([0, 0, 1, 0, 0, 0, 0])
        let full = short + Data("Crv ".utf8) + Data([0, 4, 0, 0, 0, 0])
        for mode: UInt16 in [3, 1, 9] {
            for body in [short, short + Data([0]), full, full + Data(count: 3)] {
                let input = try open("curv", body, mode: mode)
                #expect(input.adjustment == .curves(CurvesParams()))
                #expect(input.canSave)
            }
        }
        #expect(try !open("curv", short + Data([1])).canSave)
        #expect(try !open("curv", full + Data([0, 0, 0, 1])).canSave)
    }

    @Test func legacyLabIdentityCurves() throws {
        let straight = Data([0, 2, 0, 0, 0, 0, 0, 255, 0, 255])
        let body = Data([0, 0, 1, 0, 15]) + straight + straight + straight + straight
        for depth: UInt16 in [8, 16] {
            let input = try open("curv", body, mode: 9, depth: depth)
            #expect(input.adjustment == .curves(CurvesParams()))
            #expect(input.canSave)
        }
        let full = Data([0, 0, 1, 0, 0, 0, 2]) + straight + Data(count: 3)
        try checkWrite(.curves(.init()), "curv", full, mode: .lab)
    }

    @Test func legacyGrayCurves() throws {
        let header = Data([0, 0, 1, 0, 15])
        let straight = Data([0, 2, 0, 0, 0, 0, 0, 255, 0, 255])
        let invert = Data([0, 2, 0, 255, 0, 0, 0, 0, 0, 255])
        let shared = header + invert + straight + straight + straight
        var p = CurvesParams()
        p.rgb = [CurvePoint(0, 1), CurvePoint(1, 0)]
        let input = try open("curv", shared, mode: 1)
        #expect(input.adjustment == .curves(p))
        #expect(input.canSave)
        try checkWrite(.curves(p), "curv", Data([0, 0, 1, 0, 0, 0, 2]) + invert + Data(count: 3), mode: .grayscale)
        #expect(try !open("curv", shared, mode: 9).canSave)
        let individual = header + straight + invert + straight + straight
        let red = try open("curv", individual, mode: 1)
        p.red = p.rgb
        p.rgb = CurvePoint.identity
        #expect(red.adjustment == .curves(p))
        #expect(!red.canSave)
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
        for bad in [legacy + Data([1]), green + extra + straight,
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

    /// Two stops at one position make a hard edge, also when the other list has different positions.
    @Test(arguments: [(true, false), (false, true), (true, true)])
    func gradientMapKeepsHardEdges(color: Bool, opacity: Bool) throws {
        let edge = [0, 2048, 2048, 4096], ramp = [0, 1024, 4096]
        var data = Data([0, 1, 0, 0])
        data.appendUnicode("X\0")
        let colors = color ? edge : ramp, alphas = opacity ? edge + [4096] : [0, 1024, 3072, 4096]
        func isHigh(_ index: Int, _ hard: Bool) -> Bool { hard ? index >= 2 : index > 0 }
        data.appendBE(UInt16(colors.count))
        for (i, location) in colors.enumerated() {
            data.appendBE(UInt32(location))
            data.appendBE(UInt32(50))
            let code: UInt16 = isHigh(i, color) ? .max : 0
            for word in [0, code, code, code, 0, 0] { data.appendBE(word) }
        }
        data.appendBE(UInt16(alphas.count))
        for (i, location) in alphas.enumerated() {
            data.appendBE(UInt32(location))
            data.appendBE(UInt32(50))
            data.appendBE(UInt16(isHigh(i, opacity) ? 255 : 0))
        }
        for word: UInt16 in [2, 4096, 32] { data.appendBE(word) }
        data.append(Data(count: 34))
        let input = try open("grdm", data)
        #expect(!input.canSave)
        guard case .gradientMap(let map) = input.adjustment else {
            Issue.record("Missing gradient map")
            return
        }
        #expect(map.gradient.stops.map(\.location) == map.gradient.stops.map(\.location).sorted())
        #expect(map.gradient.stops.filter { $0.location == 0.5 }.count == 2)
        for t: Float in [0.125, 0.499, 0.501, 0.75] {
            let sample = map.gradient.color(at: t)
            func expected(_ hard: Bool) -> Float { hard ? (t < 0.5 ? 0 : 1) : min(1, 4 * t) }
            #expect(abs(sample.r - expected(color)) < 1e-5 && abs(sample.a - expected(opacity)) < 1e-5, "at \(t): \(sample)")
        }
    }

    @Test func gradientMapLayout() throws {
        // "X" followed by its terminator. The first opacity count is at offset 54.
        let header = Data([0, 1, 1, 0, 0, 0, 0, 2, 0, 88, 0, 0, 0, 2])
        let red = Data([0, 0, 0, 0, 0, 0, 0, 25, 0, 0, 255, 255, 0, 0, 0, 0, 0, 0])
        let blue = Data([0, 0, 16, 0, 0, 0, 0, 50, 0, 0, 0, 0, 0, 0, 255, 255, 0, 0])
        let pad = Data([0, 0])
        let colors = header + red + pad + blue + pad
        let opacity = Data([0, 2, 0, 0, 0, 0, 0, 0, 0, 25, 0, 64, 0, 0, 16, 0, 0, 0, 0, 50, 0, 191])
        let expansionHeader = Data([0, 2, 16, 0, 0, 32])
        let expansion = expansionHeader + Data(count: 10)
            + Data([0, 0, 8, 0, 0, 3]) + Data(count: 8) + Data([128, 0, 128, 0, 128, 0, 128, 0])
        let full = colors + opacity + expansion + pad
        #expect(colors.count == 54 && full.count == 116)
        var p = GradientMapParams()
        p.reverse = true
        p.gradient = Gradient(name: "X", stops: [
            .init(location: 0, color: RGBA(r: 1, g: 0, b: 0, a: 64.0 / 255), midpoint: 0.25),
            .init(location: 1, color: RGBA(r: 0, g: 0, b: 1, a: 191.0 / 255))
        ])
        let standard = try #require(PSDAdjustments.write(.gradientMap(.init())).first?.1)
        #expect(standard.count == 140)
        #expect(standard.suffix(42) == expansion + Data(count: 4))
        let input = try open("grdm", full)
        #expect(input.adjustment == .gradientMap(p))
        #expect(input.canSave)
        try checkWrite(.gradientMap(p), "grdm", full)
        var percent = opacity
        percent[11] = 25
        percent[21] = 75
        let legacy = header + red + blue + percent + expansionHeader + Data(count: 32)
        p.gradient.stops[0].color.a = 0.25
        p.gradient.stops[1].color.a = 0.75
        #expect(try open("grdm", legacy).adjustment == .gradientMap(p))
        #expect(try !open("grdm", legacy.dropLast()).canSave)
        let incomplete = try open("grdm", full.dropLast(2))
        #expect(incomplete.adjustment == input.adjustment)
        #expect(!incomplete.canSave)
        var mismatched = full
        mismatched[63] = 50 // First opacity midpoint differs from its color midpoint.
        #expect(try !open("grdm", mismatched).canSave)
        var invalid = full
        invalid[64] = 1 // Opacity greater than 255.
        #expect(try !open("grdm", invalid).canSave)
        invalid = full
        invalid[83] = 1 // Noise gradient.
        #expect(try !open("grdm", invalid).canSave)

        let green = Data([0, 0, 4, 0, 0, 0, 0, 75, 0, 0, 0, 0, 255, 255, 0, 0, 0, 0, 0, 0])
        var three = full
        three[13] = 3
        three.insert(contentsOf: green, at: 34)
        let unequal = try open("grdm", three)
        #expect(!unequal.canSave)
        guard case .gradientMap(let map) = unequal.adjustment else {
            Issue.record("Missing unequal stop lists")
            return
        }
        let stops = map.gradient.stops
        #expect(stops.map(\.location) == [0, 0.25, 1])
        #expect(stops.map(\.midpoint) == [0.25, 0.75, 0.5])
        #expect(stops[1].color.g == 1 && abs(stops[1].color.a - 0.5) < 0.001)
        three[75] = 3 // Three opacity stops.
        three.insert(contentsOf: [0, 0, 4, 0, 0, 0, 0, 75, 0, 128], at: 86)
        three.append(pad) // 146 bytes including dummy, rounded to 148.
        let matched = try open("grdm", three)
        #expect(matched.canSave)
        try checkWrite(try #require(matched.adjustment), "grdm", three)
    }
}
