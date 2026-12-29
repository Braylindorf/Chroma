import ChromaCore
import Foundation
import ImageIO
import Testing
@testable import ChromaIO

@Suite struct PSDTests {
    @Test(arguments: [false, true])
    func layeredRoundTrip(sixteenBit: Bool) throws {
        let size = IntSize(width: 13, height: 10)
        let flattened = PixelBuffer(width: size.width, height: size.height, fill: RGBA(r: 0.65, g: 0.3, b: 0.11, a: 0.64))
        let placed = IntPoint(x: -2, y: 4)
        var pixels = PixelBuffer(width: 5, height: 3, fill: RGBA(r: 0.91, g: 0.2, b: 0.1, a: 0.61))
        pixels.setPixel(0, 0, SIMD4(0.03, 0.5, 0.07, 0.8))
        var layer = Layer.pixels("Éclat 🎨", buffer: pixels, at: placed)
        layer.blendMode = .vividLight
        layer.opacity = 0.74
        layer.fillOpacity = 0.39
        layer.isVisible = false
        layer.isClippingMask = true
        layer.locks = [.transparency, .position]
        var mask = LayerMask(size: IntSize(width: 3, height: 2), fill: 255, origin: IntPoint(x: -3, y: 7))
        mask.buffer.data = [0, 71, 128, 200, 255, 18]
        mask.isEnabled = false
        mask.isLinked = sixteenBit
        layer.mask = mask
        let solid = Layer(name: "Fill", content: .solidColor(RGBA(r: 0.33, g: 0.49, b: 0.79)))
        let nested = Layer(name: "Nested", content: .group(GroupContent(children: [solid], isExpanded: true)))
        var group = Layer(name: "房間", content: .group(GroupContent(children: [nested, layer], isExpanded: false)))
        var groupMask = mask
        groupMask.isLinked = false
        group.mask = groupMask
        let base = Layer.pixels("base", buffer: flattened)
        let edit = Layer(name: "Invert", content: .adjustment(.invert))
        let raster = RasterContent(buffer: pixels, at: placed)
        let rendered = Layer(name: "Text", content: .text(TextContent(string: "Text"), rendered: raster))
        let document = Document(size: size, resolution: 240.5, colorProfile: .displayP3, layers: [base, group, edit, rendered])
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("layered.psd")
            var options = ExportOptions()
            options.sixteenBit = sixteenBit
            try DocumentIO.export(document: document, flattened: flattened, format: .psd, options: options, to: url)
            let result = try DocumentIO.read(from: url)
            #expect(result.size == size)
            #expect(result.resolution == 240.5)
            #expect(result.colorProfile.digest == WorkingColorProfile.displayP3.digest)
            #expect(result.layers.map(\.name) == ["base", "房間", "Invert", "Text"])
            let actualGroup = try #require(result.layers.first { $0.name == group.name })
            #expect(actualGroup.blendMode == .passThrough)
            if sixteenBit {
                #expect(actualGroup.mask?.wordBuffer?.data == groupMask.buffer.data.map { UInt16($0) * 257 })
            } else {
                #expect(actualGroup.mask?.buffer == groupMask.buffer)
            }
            guard case .group(let contents) = actualGroup.content else {
                Issue.record("Expected a PSD group")
                return
            }
            #expect(!contents.isExpanded)
            #expect(contents.children.map(\.name) == ["Nested", layer.name])
            let actual = try #require(contents.children.last)
            #expect(actual.blendMode == layer.blendMode)
            #expect(actual.locks == layer.locks)
            #expect(abs(actual.opacity - layer.opacity) <= 1 / 255)
            #expect(abs(actual.fillOpacity - layer.fillOpacity) <= 1 / 255)
            #expect(actual.isVisible == layer.isVisible)
            #expect(actual.isClippingMask == layer.isClippingMask)
            if sixteenBit {
                #expect(actual.mask?.wordBuffer?.data == mask.buffer.data.map { UInt16($0) * 257 })
            } else {
                #expect(actual.mask?.buffer == mask.buffer)
            }
            #expect(actual.mask?.origin == mask.origin)
            #expect(actual.mask?.defaultValue == mask.defaultValue)
            #expect(actual.mask?.isLinked == mask.isLinked)
            #expect(actual.mask?.isEnabled == mask.isEnabled)
            let actualRaster = try #require(actual.raster)
            #expect(actualRaster.offset == placed)
            let actualPixels = actualRaster.read(documentRect: IntRect(origin: placed, size: pixels.size))
            let tolerance: Float = sixteenBit ? 0.0006 : 1 / 255
            for y in 0..<pixels.height {
                for x in 0..<pixels.width { expectPixel(actualPixels.pixel(x, y), pixels.pixel(x, y), tolerance: tolerance) }
            }
            let solidRead = try #require(contents.children.first?.children?.first?.content)
            if case .solidColor(let actual) = solidRead, case .solidColor(let expected) = solid.content {
                expectPixel(actual.simd, expected.simd, tolerance: 0.0001)
            } else {
                Issue.record("Expected a solid color fill")
            }
            if case .adjustment(.invert) = try #require(result.layers.first { $0.name == "Invert" }).content {} else {
                Issue.record("Expected an invert adjustment")
            }
            #expect(result.layers.last?.kind == .pixels)
            let textRaster = try #require(result.layers.last?.raster)
            expectPixel(textRaster.pixel(atDocument: placed), pixels.pixel(0, 0), tolerance: tolerance)

            let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
            let independent = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
            #expect(independent.width == size.width)
            #expect(independent.height == size.height)
            let composite = try #require(PixelBuffer(cgImage: independent, colorSpace: result.colorSpace))
            // ImageIO decodes the merged transparency channel. The stored RGB composite
            // follows PSD's white matte convention, checked directly below.
            #expect(abs(composite.pixel(0, 0).w - flattened.pixel(0, 0).w) <= 1 / 255)
            let bytes = try Data(contentsOf: url)
            var stream = ByteReader(bytes)
            try stream.skip(26)
            for _ in 0..<3 { try stream.skip(stream.u32()) }
            var compression = stream
            #expect(try compression.u16() == 1)
            let depth = sixteenBit ? 16 : 8
            let planes = try PSDChannels.decode(&stream, width: size.width, height: size.height,
                                                count: 4, depth: depth, large: false)
            let pixel = flattened.pixel(0, 0)
            for component in 0..<4 {
                let sample = PSDChannels.sample(planes[component], at: 0, depth: depth)
                let expected = component == 3 ? pixel.w : pixel[component] + 1 - pixel.w
                #expect(abs(sample - expected) <= tolerance)
            }
            try checkCorrupt(Data(bytes.dropLast()), at: url)
            try checkCorrupt(Data(bytes.prefix(25)), at: url)
        }
    }

    @Test(arguments: [0, 2, 3])
    func independentLayerChannelFixture(compression: Int) throws {
        // Zlib bytes encode [64, 192], or [64, 128] for the row's delta-coded samples.
        let data: [UInt8] = switch compression {
        case 2: [0x78, 0x9c, 0x73, 0x38, 0x00, 0x00, 0x01, 0x42, 0x01, 0x01]
        case 3: [0x78, 0x9c, 0x73, 0x68, 0x00, 0x00, 0x01, 0x02, 0x00, 0xc1]
        default: [64, 192]
        }
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("fixture.psd")
            let bytes = try fixture(compression: compression, red: data)
            try bytes.write(to: url)
            let doc = try DocumentIO.read(from: url)
            #expect(doc.layers.map(\.name) == ["Raw"])
            let raster = try #require(doc.layers.first?.raster)
            expectPixel(raster.pixel(atDocument: IntPoint(x: 0, y: 0)), SIMD4(64.0 / 255, 31.0 / 255, 0, 1))
            expectPixel(raster.pixel(atDocument: IntPoint(x: 1, y: 0)), SIMD4(192.0 / 255, 127.0 / 255, 1, 1))
        }
    }

    @Test func sixteenBitPredictionWithCarryAndLayerlessComposite() throws {
        // 0x3123, then 0x64ae added to 0x3123 gives 0x95d1.
        var bytes = makeHeader(channels: 1, depth: 16, mode: 1)
        bytes.appendBE(UInt32(0)) // No layer and mask information.
        bytes.appendBE(UInt16(3))
        bytes.append(contentsOf: [0x78, 0x9c, 0x33, 0x54, 0x4e, 0x59, 0x07, 0x00, 0x02, 0xa7, 0x01, 0x67])
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("predict.psd")
            try bytes.write(to: url)
            let doc = try DocumentIO.read(from: url)
            #expect(doc.layers.first?.name == "Background")
            let raster = try #require(doc.layers.first?.raster)
            for (x, sample) in [0x3123, 0x95d1].enumerated() {
                let value = Float(sample) / 65535
                expectPixel(raster.pixel(atDocument: IntPoint(x: x, y: 0)), SIMD4(value, value, value, 1), tolerance: 0.0005)
            }
        }
    }

    @Test func adjustmentBlocksRoundTrip() throws {
        var curves = CurvesParams()
        curves.green = [CurvePoint(0, 0), CurvePoint(128.0 / 255, 200.0 / 255), CurvePoint(1, 1)]
        var levels = LevelsParams()
        levels.red.inputBlack = 13.0 / 255
        levels.red.gamma = 1.42
        var exposure = ExposureParams()
        exposure.exposure = 0.25
        exposure.offset = 0.015
        exposure.gamma = 1.1
        var vibrance = VibranceParams()
        vibrance.vibrance = 43
        vibrance.saturation = -17
        var hue = HueSaturationParams()
        hue.colorize = true
        hue.hue = 80
        hue.saturation = 25
        var balance = ColorBalanceParams()
        balance.midtones = SIMD3(-4, 12, -10)
        var mono = BlackWhiteParams()
        mono.reds = 75
        var mixer = ChannelMixerParams()
        mixer.blue = SIMD4(2, 3, 91, 5)
        var selective = SelectiveColorParams()
        selective.ranges[.reds] = SIMD4(1, -2, 3, 4)
        selective.absolute = true
        var gradient = GradientMapParams()
        gradient.gradient.stops[0].color.a = 77.0 / 255
        gradient.dither = true
        let expected: [Adjustment] = [
            .brightnessContrast(.init(brightness: 45, contrast: -17)), .levels(levels), .curves(curves),
            .exposure(exposure), .vibrance(vibrance), .hueSaturation(hue), .colorBalance(balance),
            .blackAndWhite(mono), .channelMixer(mixer), .selectiveColor(selective), .gradientMap(gradient),
            .invert, .posterize(levels: 7), .threshold(level: 159.0 / 255)
        ]
        for adjustment in expected {
            let blocks = try PSDAdjustments.write(adjustment)
            if adjustment.kind == .brightnessContrast {
                #expect(blocks.first { $0.0 == "brit" }?.1.count == 8)
                #expect(blocks.first { $0.0 == "CgEd" }?.1.count.isMultiple(of: 4) == true)
            }
            var decoded: LayerContent?
            for (type, data) in blocks {
                var bytes = ByteReader(data)
                decoded = try PSDAdjustments.read(type, from: &bytes) ?? decoded
            }
            guard case .adjustment(let actual) = decoded else {
                Issue.record("Missing adjustment \(adjustment.kind)")
                continue
            }
            if case .blackAndWhite(var p) = adjustment {
                // A new layer without a swatch acquires the PSD writer’s default inactive color.
                p.inactiveTint = RGBA(r: 0.89, g: 0.82, b: 0.68)
                #expect(actual == .blackAndWhite(p))
            } else {
                #expect(actual == adjustment)
            }
        }
        var filter = PhotoFilterParams()
        filter.color = .white
        let block = try #require(PSDAdjustments.write(.photoFilter(filter)).first)
        var bytes = ByteReader(block.1)
        if case .adjustment(let read) = try PSDAdjustments.read(block.0, from: &bytes) {
            #expect(read == .photoFilter(filter))
        } else {
            Issue.record("Missing photo filter")
        }
    }

    @Test(arguments: [false, true])
    func hue2PreservesEditedRangesAndTheirRawAngles(extended: Bool) throws {
        for colorize in [false, true] {
            var data = Data()
            data.appendBE(UInt16(2))
            data.append(colorize ? 1 : 0)
            data.append(0)
            for value: Int16 in [-118, 45, 14, -21, 5, 9] {
                data.appendBE(value)
            }
            let records: [[Int16]] = [
                [310, 345, 21, 46, -75, 10, -5],
                [16, 30, 61, 84, 15, -20, 19],
                [75, 105, 135, 165, 0, 0, 0],
                [135, 150, 180, 195, 60, -100, 0],
                [194, 211, 243, 255, 0, 0, 0],
                [254, 272, 303, 317, 1, 2, 3],
            ]
            for record in records { for value in record { data.appendBE(value) } }
            if extended {
                for hue: UInt16 in [0, 14, 14, 344, 348, 0] {
                    for field: UInt16 in [hue, 100, 50] { data.appendBE(field) }
                }
                var partial = ByteReader(data.dropLast())
                var lost = false
                let readable = try PSDAdjustments.read("hue2", from: &partial) { lost = true }
                #expect(readable != nil && lost)
            }
            var bytes = ByteReader(data)
            guard case .adjustment(let adjustment) = try PSDAdjustments.read("hue2", from: &bytes) else {
                Issue.record("Missing Hue/Saturation adjustment")
                return
            }
            #expect(bytes.remaining == 0)
            let block = try #require(PSDAdjustments.write(adjustment).first)
            #expect(block.1 == data)

            var truncated = ByteReader(data.prefix(99))
            #expect(throws: IOError.self) { _ = try PSDAdjustments.read("hue2", from: &truncated) }
            var badShift = data
            // Red hue shift at byte 24. Replace it with +512, outside the signed degree range.
            badShift.replaceSubrange(24..<26, with: [2, 0])
            var damaged = ByteReader(badShift)
            #expect(try PSDAdjustments.read("hue2", from: &damaged) == nil)

            let pixels = PixelBuffer(width: 1, height: 1, fill: .white)
            let layer = Layer(name: "Hue/Saturation", content: .adjustment(adjustment))
            let document = Document(size: pixels.size, layers: [Layer.pixels("Base", buffer: pixels), layer])
            try withIOTestDirectory { directory in
                let native = directory.appendingPathComponent("hue.chroma")
                let psd = directory.appendingPathComponent("hue.psd")
                try DocumentIO.writeNative(document, to: native)
                try DocumentIO.writePSD(document, flattened: pixels, to: psd)
                for url in [native, psd] {
                    let reopened = try DocumentIO.read(from: url)
                    guard case .adjustment(let actual) = reopened.layers.last?.content else {
                        Issue.record("Missing Hue/Saturation layer in \(url.pathExtension)")
                        continue
                    }
                    #expect(actual == adjustment)
                    guard case .hueSaturation(var params) = actual else {
                        Issue.record("Expected Hue/Saturation")
                        continue
                    }
                    #expect(params.colorize == colorize)
                    #expect(SIMD3(params.hue, params.saturation, params.lightness) == (colorize ? SIMD3(-118, 45, 14) : SIMD3(-21, 5, 9)))
                    params.colorize.toggle()
                    #expect(SIMD3(params.hue, params.saturation, params.lightness) == (colorize ? SIMD3(-21, 5, 9) : SIMD3(-118, 45, 14)))
                    params.hue = 16
                    params.colorize.toggle()
                    var expected = data
                    let index = colorize ? 10 : 4
                    expected.replaceSubrange(index..<(index + 2), with: [0, 16])
                    #expect(try PSDAdjustments.write(.hueSaturation(params)).first?.1 == expected)
                }
            }
        }
    }

    @Test func hue2WritesStandardDefaultRangeAngles() throws {
        let block = try #require(PSDAdjustments.write(.hueSaturation(.init())).first)
        var bytes = ByteReader(block.1)
        try bytes.skip(16)
        let defaults = [
            [315, 345, 15, 45], [15, 45, 75, 105], [75, 105, 135, 165],
            [135, 165, 195, 225], [195, 225, 255, 285], [255, 285, 315, 345],
        ]
        for expected in defaults {
            let angles = try (0..<4).map { _ in try bytes.i16() }
            let shifts = try (0..<3).map { _ in try bytes.i16() }
            #expect(angles == expected)
            #expect(shifts == [0, 0, 0])
        }
        #expect(bytes.remaining == 0)
    }

    @Test func hue2AdoptsStandardEdgesOnlyForUneditedLegacyRanges() throws {
        var data = Data()
        for value: Int16 in [2, 0, 0, 25, 0, 0, 0, 0] { data.appendBE(value) }
        let oldEdges: [[Int16]] = [
            [315, 330, 0, 15], [15, 30, 60, 75], [75, 90, 120, 135],
            [135, 150, 180, 195], [195, 210, 240, 255], [255, 270, 300, 315],
        ]
        for (i, edges) in oldEdges.enumerated() {
            for value in edges { data.appendBE(value) }
            for value: Int16 in [i == 1 ? 30 : 0, 0, 0] { data.appendBE(value) }
        }
        var bytes = ByteReader(data)
        guard case .adjustment(.hueSaturation(let actual)) = try PSDAdjustments.read("hue2", from: &bytes) else {
            Issue.record("Missing Hue/Saturation adjustment")
            return
        }
        var expected = HueSaturationParams()
        expected.inactiveValues = SIMD3(0, 25, 0)
        expected[.yellows].hue = 30
        expected[.yellows].boundaries = SIMD4(15, 30, 60, 75)
        #expect(actual == expected)
        #expect(actual[.reds].boundaries == SIMD4(315, 345, 15, 45))
    }

    private func makeHeader(channels: UInt16, depth: UInt16, mode: UInt16) -> Data {
        var data = Data("8BPS".utf8)
        data.appendBE(UInt16(1))
        data.append(Data(count: 6))
        data.appendBE(channels)
        data.appendBE(UInt32(1))
        data.appendBE(UInt32(2))
        data.appendBE(depth)
        data.appendBE(mode)
        data.appendBE(UInt32(0)) // Color mode.
        data.appendBE(UInt32(0)) // Resources.
        return data
    }

    private func fixture(compression: Int, red: [UInt8]) throws -> Data {
        var data = makeHeader(channels: 3, depth: 8, mode: 3)
        var records = Data()
        records.appendBE(Int16(1))
        for edge: Int32 in [0, 0, 1, 2] { records.appendBE(edge) }
        records.appendBE(UInt16(3))
        for id: Int16 in [0, 1, 2] {
            records.appendBE(id)
            records.appendBE(UInt32(id == 0 ? red.count + 2 : 4))
        }
        records.appendTag("8BIMnorm")
        records.append(contentsOf: [255, 0, 0, 0])
        var extra = Data(count: 8) // No mask or blending ranges.
        extra.append(contentsOf: [3, 82, 97, 119])
        try records.appendSized(extra)
        records.appendBE(UInt16(compression))
        records.append(contentsOf: red)
        records.append(contentsOf: [0, 0, 31, 127, 0, 0, 0, 255])
        if records.count % 2 != 0 { records.append(0) }
        var layers = Data()
        try layers.appendSized(records)
        layers.appendBE(UInt32(0))
        try data.appendSized(layers)
        data.append(contentsOf: [0, 0, 64, 192, 31, 127, 0, 255]) // Raw merged composite.
        return data
    }
}
