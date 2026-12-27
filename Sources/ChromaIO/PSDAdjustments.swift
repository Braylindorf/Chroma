import ChromaCore
import Foundation
import PrismColorApple

enum PSDAdjustments {
    static let keys: Set<String> = ["SoCo", "brit", "CgEd", "levl", "curv", "expA", "vibA", "hue2", "hue ",
                                    "blnc", "blwh", "phfl", "mixr", "selc", "nvrt", "post", "thrs", "grdm",
                                    "GdFl", "PtFl", "clrL"]

    struct Context {
        var mode: ColorMode = .rgb
        var profile: WorkingColorProfile = .sRGB
        var conversion = InkConversionSettings()
    }

    static func read(_ key: String, from data: inout ByteReader, context: Context = .init(),
                     onLoss: () -> Void = {}) throws -> LayerContent? {
        if key == "SoCo" {
            let descriptor = try PSDDescriptor.readVersioned(&data)
            return descriptor.object("Clr ").flatMap(rgb).map(LayerContent.solidColor)
        }
        if key == "GdFl" {
            let descriptor = try PSDDescriptor.readVersioned(&data)
            return PSDEffects.gradientFill(descriptor).map(LayerContent.gradientFill)
        }
        let adjustment: Adjustment
        switch key {
        case "brit":
            var p = BrightnessContrastParams(brightness: Float(try data.i16()), contrast: Float(try data.i16()))
            p.useLegacy = true
            adjustment = .brightnessContrast(p)
        case "CgEd":
            let descriptor = try PSDDescriptor.readVersioned(&data)
            guard let brightness = descriptor.number("Brgh"), let contrast = descriptor.number("Cntr") else { return nil }
            var p = BrightnessContrastParams(brightness: brightness, contrast: contrast)
            p.useLegacy = descriptor.boolean("useLegacy") ?? false
            adjustment = .brightnessContrast(p)
        case "levl":
            guard try data.u16() == 2 else { return nil }
            let records = try (0..<4).map { _ in try level(&data) }
            for _ in 4..<29 where try !level(&data).isIdentity { return nil }
            if data.remaining >= 8 {
                guard try data.tag() == "Lvls", try data.u16() == 3 else { return nil }
                let count = try data.u16()
                guard count >= 29, count - 29 <= data.remaining / 10 else { return nil }
                for _ in 29..<count where try !level(&data).isIdentity { return nil }
            }
            guard try readPadding(&data),
                  let channels = modelChannels(records, mode: context.mode, identity: LevelsChannel()) else { return nil }
            var p = LevelsParams()
            (p.rgb, p.red, p.green, p.blue) = (channels[0], channels[1], channels[2], channels[3])
            adjustment = .levels(p)
        case "curv":
            guard try data.u8() == 0, try data.u16() == 1 else { return nil }
            var probe = data
            // The short encoding has a 16-bit mask of 15 and exactly four complete RGB curves.
            let legacy = try probe.u16() == 15
            let mask = try legacy ? data.u16() : data.u32()
            guard (1...15).contains(mask) else { return nil }
            var records = Array(repeating: CurvePoint.identity, count: 4)
            for index in records.indices where mask & (1 << index) != 0 {
                guard let points = try curve(&data) else { return nil }
                records[index] = points
            }
            if legacy {
                guard data.remaining == 0 else { return nil }
                if context.mode != .rgb { onLoss() }
            } else {
                if data.remaining >= 10 {
                    // The optional indexed copy must agree with the bitmap and point lists.
                    guard try data.tag() == "Crv ", [3, 4].contains(try data.u16()) else { return nil }
                    let count = try data.u32()
                    guard count <= 4 else { return nil }
                    var seen = Set<Int>()
                    for _ in 0..<count {
                        let index = try data.u16()
                        guard index < 4, mask & (1 << index) != 0, seen.insert(index).inserted,
                              try curve(&data) == records[index] else { return nil }
                    }
                }
                guard try readPadding(&data) else { return nil }
            }
            guard let curves = modelChannels(records, mode: legacy ? .rgb : context.mode,
                                             identity: CurvePoint.identity) else { return nil }
            var p = CurvesParams()
            (p.rgb, p.red, p.green, p.blue) = (curves[0], curves[1], curves[2], curves[3])
            adjustment = .curves(p)
        case "expA":
            guard try data.u16() == 1 else { return nil }
            var p = ExposureParams()
            p.exposure = try float32(&data)
            p.offset = try float32(&data)
            p.gamma = try float32(&data)
            guard p.gamma > 0 else { return nil }
            adjustment = .exposure(p)
        case "vibA":
            let descriptor = try PSDDescriptor.readVersioned(&data)
            var p = VibranceParams()
            p.vibrance = descriptor.number("vibrance") ?? 0
            p.saturation = descriptor.number("Strt") ?? 0
            adjustment = .vibrance(p)
        case "hue2":
            guard try data.u16() == 2 else { return nil }
            var p = HueSaturationParams()
            p.colorize = try data.u8() != 0
            try data.skip(1)
            let colorize = try triple(&data)
            let master = try triple(&data)
            (p.hue, p.saturation, p.lightness) = p.colorize ? (colorize.x, colorize.y, colorize.z) : (master.x, master.y, master.z)
            for range in HueSaturationRange.allCases {
                var edit = HueSaturationRangeEdit(range)
                let defaultStart = edit.boundaries.x
                let start = try data.i16(), fullStart = try data.i16()
                let fullEnd = try data.i16(), end = try data.i16()
                edit.boundaries = SIMD4(Float(start), Float(fullStart), Float(fullEnd), Float(end))
                (edit.hue, edit.saturation, edit.lightness) = (Float(try data.i16()), Float(try data.i16()), Float(try data.i16()))
                // Chroma 1.0.0 writes these placeholder angles for unedited ranges.
                if edit.isIdentity, edit.boundaries == SIMD4(defaultStart, defaultStart + 15,
                    (defaultStart + 45).truncatingRemainder(dividingBy: 360),
                    (defaultStart + 60).truncatingRemainder(dividingBy: 360)) { continue }
                guard edit.relativeBoundaries != nil, (-180...180).contains(edit.hue),
                      (-100...100).contains(edit.saturation), (-100...100).contains(edit.lightness) else { return nil }
                p[range] = edit
            }
            adjustment = .hueSaturation(p)
        case "blnc":
            var p = ColorBalanceParams()
            p.shadows = try triple(&data)
            p.midtones = try triple(&data)
            p.highlights = try triple(&data)
            p.preserveLuminosity = try data.u8() != 0
            adjustment = .colorBalance(p)
        case "blwh":
            let d = try PSDDescriptor.readVersioned(&data)
            var p = BlackWhiteParams()
            p.reds = d.number("Rd  ") ?? p.reds
            p.yellows = d.number("Yllw") ?? p.yellows
            p.greens = d.number("Grn ") ?? p.greens
            p.cyans = d.number("Cyn ") ?? p.cyans
            p.blues = d.number("Bl  ") ?? p.blues
            p.magentas = d.number("Mgnt") ?? p.magentas
            if d.itemCounts["useTint"] != nil {
                guard d.itemCounts["useTint"] == 1, let enabled = d.boolean("useTint") else { return nil }
                if enabled {
                    guard d.itemCounts["tintColor"] == 1, let color = d.object("tintColor"),
                          ["Rd  ", "Grn ", "Bl  "].allSatisfy({ key in
                              color.itemCounts[key] == 1 && (0...255).contains(color.scalar(key) ?? -1)
                          }), let tint = rgb(color) else { return nil }
                    p.tint = tint
                }
            }
            adjustment = .blackAndWhite(p)
        case "phfl":
            guard [17, 20].contains(data.remaining), try data.u16() == 2 else { return nil }
            let color = try color10(&data) { lab in
                // The editable filter holds device components. Saving it replaces the Lab swatch.
                onLoss()
                let transform = try LabConversion(profile: context.profile.apple, direction: .labToDevice,
                                                  options: context.conversion.options())
                let device = try transform.convert(lab)
                let red = RasterIO.unit(Float(device.x))
                if transform.outputChannels == 1 { return RGBA(white: red) }
                return RGBA(r: red, g: RasterIO.unit(Float(device.y)), b: RasterIO.unit(Float(device.z)))
            }
            guard let color else { return nil }
            var p = PhotoFilterParams()
            p.color = color
            p.density = Float(try data.u32())
            let preserve = try data.u8()
            guard p.density <= 100, preserve <= 1 else { return nil }
            p.preserveLuminosity = preserve == 1
            try data.skip(data.remaining)
            adjustment = .photoFilter(p)
        case "mixr":
            guard try data.u16() == 1 else { return nil }
            var p = ChannelMixerParams()
            let mono = try data.u16()
            guard mono <= 1, data.remaining == 40 || (mono == 1 && data.remaining == 20) else { return nil }
            p.monochrome = mono == 1
            p.red = try mixerRow(&data)
            if !p.monochrome {
                p.green = try mixerRow(&data)
                p.blue = try mixerRow(&data)
            }
            try data.skip(data.remaining) // Inactive output rows.
            adjustment = .channelMixer(p)
        case "selc":
            guard try data.u16() == 1 else { return nil }
            var p = SelectiveColorParams()
            p.absolute = try data.u16() != 0
            try data.skip(8)
            for range in SelectiveColorRange.allCases {
                let v = try triple(&data)
                let values = SIMD4(v.x, v.y, v.z, Float(try data.i16()))
                if values != .zero { p.ranges[range] = values }
            }
            adjustment = .selectiveColor(p)
        case "nvrt": adjustment = .invert
        case "post": adjustment = .posterize(levels: clamp(try data.u16(), 2, 255))
        case "thrs": adjustment = .threshold(level: RasterIO.unit(Float(try data.u16()) / 255))
        case "grdm":
            guard let p = try gradient(&data) else { return nil }
            adjustment = .gradientMap(p)
        default: return nil
        }
        return .adjustment(adjustment)
    }

    static func solid(_ color: RGBA) -> Data {
        PSDDescriptor(type: "null", entries: [("Clr ", .object(rgbDescriptor(color)))]).versionedBytes()
    }

    static func write(_ adjustment: Adjustment, mode: ColorMode = .rgb) throws -> [(String, Data)] {
        var body = Data()
        let key: String
        switch adjustment {
        case .brightnessContrast(let p):
            body.appendBE(integer(p.useLegacy ? p.brightness : 0))
            body.appendBE(integer(p.useLegacy ? p.contrast : 0))
            body.appendBE(UInt16(127))
            body.appendBE(UInt16(0)) // Lab-only flag and reserved byte.
            if p.useLegacy { return [("brit", body)] }
            let descriptor = PSDDescriptor(type: "null", entries: [
                ("Vrsn", .number(1)), ("Brgh", .number(Double(integer(p.brightness)))),
                ("Cntr", .number(Double(integer(p.contrast)))), ("means", .number(127)),
                ("Lab ", .boolean(false)), ("useLegacy", .boolean(false)), ("Auto", .boolean(false))
            ])
            var modern = descriptor.versionedBytes()
            modern.append(Data(count: (4 - modern.count % 4) % 4))
            return [("brit", body), ("CgEd", modern)]
        case .levels(let p):
            key = "levl"
            body.appendBE(UInt16(2))
            guard let channels = fileChannels([p.rgb, p.red, p.green, p.blue], mode: mode, identity: LevelsChannel()) else { return [] }
            for c in channels + Array(repeating: LevelsChannel(), count: 25) {
                guard (0.01...9.99).contains(c.gamma) else { return [] }
                for v in [c.inputBlack, c.inputWhite, c.outputBlack, c.outputWhite] {
                    guard (0...1).contains(v) else { return [] }
                    body.appendBE(UInt16(PSDStructure.alphaByte(v)))
                }
                body.appendBE(UInt16(clamp(integer(c.gamma * 100), 1, 999)))
            }
        case .curves(let p):
            key = "curv"
            body.append(0)
            body.appendBE(UInt16(1))
            guard let channels = fileChannels([p.rgb, p.red, p.green, p.blue], mode: mode,
                                              identity: CurvePoint.identity) else { return [] }
            let mask = mode == .rgb ? 15 : 2
            body.appendBE(UInt32(mask))
            for index in channels.indices where mask & (1 << index) != 0 {
                let points = channels[index]
                guard (2...19).contains(points.count) else { return [] }
                var previous = -1
                body.appendBE(UInt16(points.count))
                for point in points {
                    guard (0...1).contains(point.x), (0...1).contains(point.y) else { return [] }
                    let x = Int(PSDStructure.alphaByte(point.x))
                    guard x > previous else { return [] }
                    previous = x
                    body.appendBE(UInt16(PSDStructure.alphaByte(point.y)))
                    body.appendBE(UInt16(x))
                }
            }
            body.append(Data(count: (4 - body.count % 4) % 4))
        case .exposure(let p):
            key = "expA"
            body.appendBE(UInt16(1))
            for v in [p.exposure, p.offset, p.gamma] { body.appendBE(v.bitPattern) }
        case .vibrance(let p):
            return [("vibA", PSDDescriptor(type: "null", entries: [
                ("vibrance", .number(Double(integer(p.vibrance)))), ("Strt", .number(Double(integer(p.saturation))))
            ]).versionedBytes())]
        case .hueSaturation(let p):
            key = "hue2"
            body.appendBE(UInt16(2))
            body.append(p.colorize ? 1 : 0)
            body.append(0)
            let values = [p.hue, p.saturation, p.lightness].map(integer)
            for value in (p.colorize ? values : [0, 25, 0]) + (p.colorize ? [0, 0, 0] : values) {
                body.appendBE(value)
            }
            for range in HueSaturationRange.allCases {
                let edit = p[range]
                for i in edit.boundaries.indices { body.appendBE(integer(edit.boundaries[i])) }
                for value in [edit.hue, edit.saturation, edit.lightness] { body.appendBE(integer(value)) }
            }
        case .colorBalance(let p):
            key = "blnc"
            for v in [p.shadows, p.midtones, p.highlights] {
                for i in 0..<3 { body.appendBE(integer(v[i])) }
            }
            body.append(p.preserveLuminosity ? 1 : 0)
        case .blackAndWhite(let p):
            if let tint = p.tint, !canWriteColor(tint) { return [] }
            let tint = p.tint ?? RGBA(r: 0.89, g: 0.82, b: 0.68)
            let values = zip(["Rd  ", "Yllw", "Grn ", "Cyn ", "Bl  ", "Mgnt"],
                             [p.reds, p.yellows, p.greens, p.cyans, p.blues, p.magentas])
            let entries: [(String, PSDDescriptor.Value)] = values.map { ($0, .number(Double(integer($1)))) }
            return [("blwh", PSDDescriptor(type: "null", entries: entries + [
                ("useTint", .boolean(p.tint != nil)), ("tintColor", .object(rgbDescriptor(tint)))
            ]).versionedBytes())]
        case .photoFilter(let p):
            guard canWriteColor(p.color), (0...100).contains(p.density) else { return [] }
            key = "phfl"
            body.appendBE(UInt16(2))
            appendColor(p.color, to: &body)
            body.appendBE(UInt32(clamp(integer(p.density), 0, 100)))
            body.append(p.preserveLuminosity ? 1 : 0)
            body.append(Data(count: 3))
        case .channelMixer(let p):
            key = "mixr"
            body.appendBE(UInt16(1))
            body.appendBE(UInt16(p.monochrome ? 1 : 0))
            for v in p.monochrome ? [p.red, .zero, .zero, .zero] : [p.red, p.green, p.blue, .zero] {
                for value in [v.x, v.y, v.z, 0, v.w] { body.appendBE(integer(value)) }
            }
        case .selectiveColor(let p):
            key = "selc"
            body.appendBE(UInt16(1))
            body.appendBE(UInt16(p.absolute ? 1 : 0))
            body.appendBE(UInt64(0))
            for range in SelectiveColorRange.allCases {
                let value = p.ranges[range, default: .zero]
                for i in 0..<4 { body.appendBE(integer(value[i])) }
            }
        case .invert: key = "nvrt"
        case .posterize(let levels):
            key = "post"
            body.appendBE(UInt16(clamp(levels, 2, 255)))
            body.appendBE(UInt16(0))
        case .threshold(let cutoff):
            key = "thrs"
            body.appendBE(UInt16(PSDStructure.alphaByte(cutoff)))
            body.appendBE(UInt16(0))
        case .gradientMap(let p):
            key = "grdm"
            guard let encoded = writeGradient(p) else { return [] }
            body = encoded
        case .desaturate:
            return []
        }
        return [(key, body)]
    }

    /// PSD channel zero is the composite and one is the first document channel.
    /// Gray has a single editable transfer. Lab channels have no RGB equivalent.
    private static func modelChannels<T: Equatable>(_ records: [T], mode: ColorMode, identity: T) -> [T]? {
        switch mode {
        case .rgb: return records
        case .grayscale:
            guard records[2] == identity, records[3] == identity,
                  records[0] == identity || records[1] == identity else { return nil }
            return [records[0] == identity ? records[1] : records[0], identity, identity, identity]
        case .lab: return records.allSatisfy { $0 == identity } ? records : nil
        default: return nil
        }
    }

    private static func fileChannels<T: Equatable>(_ channels: [T], mode: ColorMode, identity: T) -> [T]? {
        if mode == .grayscale {
            guard channels.dropFirst().allSatisfy({ $0 == identity }) else { return nil }
            return [identity, channels[0], identity, identity]
        }
        return modelChannels(channels, mode: mode, identity: identity)
    }

    private static func readPadding(_ data: inout ByteReader) throws -> Bool {
        guard data.remaining <= 3 else { return false }
        return try data.bytes(data.remaining).allSatisfy { $0 == 0 }
    }

    private static func curve(_ data: inout ByteReader) throws -> [CurvePoint]? {
        let count = try data.u16()
        guard (2...19).contains(count), count <= data.remaining / 4 else { return nil }
        var points: [CurvePoint] = []
        var previous = -1
        for _ in 0..<count {
            let y = try data.u16(), x = try data.u16()
            guard y <= 255, x <= 255, x > previous else { return nil }
            previous = x
            points.append(CurvePoint(Float(x) / 255, Float(y) / 255))
        }
        return points
    }

    private static func level(_ data: inout ByteReader) throws -> LevelsChannel {
        var c = LevelsChannel()
        c.inputBlack = Float(try data.u16()) / 255
        c.inputWhite = Float(try data.u16()) / 255
        c.outputBlack = Float(try data.u16()) / 255
        c.outputWhite = Float(try data.u16()) / 255
        c.gamma = Float(try data.u16()) / 100
        guard c.inputBlack <= 1, c.inputWhite <= 1, c.outputBlack <= 1, c.outputWhite <= 1,
              (0.01...9.99).contains(c.gamma) else { throw IOError.corrupt("invalid PSD Levels channel") }
        return c
    }

    private static func float32(_ bytes: inout ByteReader) throws -> Float {
        let value = Float(bitPattern: try bytes.number(UInt32.self))
        guard value.isFinite else { throw IOError.corrupt("nonfinite PSD adjustment parameter") }
        return value
    }

    private static func triple(_ data: inout ByteReader) throws -> SIMD3<Float> {
        let a = try data.i16(), b = try data.i16(), c = try data.i16()
        return SIMD3(Float(a), Float(b), Float(c))
    }

    private static func mixerRow(_ data: inout ByteReader) throws -> SIMD4<Float> {
        let v = try triple(&data)
        try data.skip(2) // Fourth (CMYK black) input.
        return SIMD4(v.x, v.y, v.z, Float(try data.i16()))
    }

    private static func integer(_ value: Float) -> Int16 {
        guard value.isFinite else { return 0 }
        return Int16(clamp(value.rounded(), Float(Int16.min), Float(Int16.max)))
    }

    private static func canWriteColor(_ color: RGBA) -> Bool {
        color.a == 1 && [color.r, color.g, color.b].allSatisfy { (0...1).contains($0) }
    }

    static func rgb(_ d: PSDDescriptor) -> RGBA? {
        guard d.type == "RGBC", let r = d.scalar("Rd  "), let g = d.scalar("Grn "), let b = d.scalar("Bl  ") else {
            return nil
        }
        return RGBA(r: Float(clamp(r / 255, 0, 1)), g: Float(clamp(g / 255, 0, 1)), b: Float(clamp(b / 255, 0, 1)))
    }

    static func rgbDescriptor(_ color: RGBA) -> PSDDescriptor {
        PSDDescriptor(type: "RGBC", entries: [
            ("Rd  ", .number(Double(RasterIO.unit(color.r)) * 255)),
            ("Grn ", .number(Double(RasterIO.unit(color.g)) * 255)),
            ("Bl  ", .number(Double(RasterIO.unit(color.b)) * 255))
        ])
    }

    static func color10(_ data: inout ByteReader, gray: GrayWorkingSpace? = nil,
                        lab: (SIMD4<Double>) throws -> RGBA? = { _ in nil }) throws -> RGBA? {
        let mode = try data.u16()
        let a = try data.u16(), b = try data.u16(), c = try data.u16()
        try data.skip(2)
        switch mode {
        case 0:
            let rgb = RGBA(r: Float(a) / 65535, g: Float(b) / 65535, b: Float(c) / 65535)
            return gray?.chromeColor(rgb) ?? rgb
        case 7:
            let first = Int16(bitPattern: UInt16(b)), second = Int16(bitPattern: UInt16(c))
            guard a <= 10000, (-12800...12700).contains(first), (-12800...12700).contains(second) else { return nil }
            return try lab(SIMD4(Double(a), Double(first), Double(second), 0) / 100)
        case 8 where a <= 10000: return RGBA(white: Float(a) / 10000)
        default: return nil
        }
    }

    private static func appendColor(_ color: RGBA, to data: inout Data) {
        data.appendBE(UInt16(0))
        for value in [color.r, color.g, color.b] {
            data.appendBE(UInt16((RasterIO.unit(value) * 65535).rounded()))
        }
        data.appendBE(UInt16(0))
    }

    private static func gradient(_ data: inout ByteReader) throws -> GradientMapParams? {
        guard try data.u16() == 1 else { return nil }
        var p = GradientMapParams()
        p.reverse = try data.u8() != 0
        p.dither = try data.u8() != 0
        let name = try data.unicode()
        let count = try data.u16()
        guard count > 0, count <= data.remaining / 18 else { return nil }
        var stops: [Gradient.Stop] = []
        for _ in 0..<count {
            let location = try data.u32(), midpoint = try data.u32()
            guard let color = try color10(&data) else { return nil }
            stops.append(Gradient.Stop(location: RasterIO.unit(Float(location) / 4096), color: color,
                                       midpoint: RasterIO.unit(Float(midpoint) / 100)))
        }

        let alphaCount = try data.u16()
        guard alphaCount <= data.remaining / 10 else { return nil }
        var alphaStops: [Gradient.Stop] = []
        for _ in 0..<alphaCount {
            let location = try data.u32(), midpoint = try data.u32(), opacity = try data.u16()
            alphaStops.append(Gradient.Stop(location: RasterIO.unit(Float(location) / 4096),
                                            color: RGBA(white: 0, a: RasterIO.unit(Float(opacity) / 100)),
                                            midpoint: RasterIO.unit(Float(midpoint) / 100)))
        }
        if !alphaStops.isEmpty {
            let rgb = Gradient(stops: stops)
            let alpha = Gradient(stops: alphaStops)
            for stop in alphaStops where !stops.contains(where: { $0.location == stop.location }) {
                stops.append(Gradient.Stop(location: stop.location, color: rgb.color(at: stop.location), midpoint: stop.midpoint))
            }
            for i in stops.indices { stops[i].color.a = alpha.color(at: stops[i].location).a }
            stops.sort { $0.location < $1.location }
        }
        p.gradient = Gradient(name: name.last == "\0" ? String(name.dropLast()) : name, stops: stops)
        return p
    }

    private static func writeGradient(_ p: GradientMapParams) -> Data? {
        let stops = p.gradient.stops.sorted { $0.location < $1.location }
        guard let count = UInt16(exactly: stops.count), count > 0 else { return nil }
        var body = Data()
        body.appendBE(UInt16(1))
        body.append(p.reverse ? 1 : 0)
        body.append(p.dither ? 1 : 0)
        body.appendUnicode(p.gradient.name + "\0")
        body.appendBE(count)
        for stop in stops {
            body.appendBE(UInt32((RasterIO.unit(stop.location) * 4096).rounded()))
            body.appendBE(UInt32((RasterIO.unit(stop.midpoint) * 100).rounded()))
            appendColor(stop.color, to: &body)
        }
        body.appendBE(count)
        for stop in stops {
            body.appendBE(UInt32((RasterIO.unit(stop.location) * 4096).rounded()))
            body.appendBE(UInt32((RasterIO.unit(stop.midpoint) * 100).rounded()))
            body.appendBE(UInt16((RasterIO.unit(stop.color.a) * 100).rounded()))
        }
        body.appendBE(UInt16(2))
        body.appendBE(UInt16(4096))
        body.appendBE(UInt16(32))
        body.append(Data(count: 32))
        return body
    }
}
