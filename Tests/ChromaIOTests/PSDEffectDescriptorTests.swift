import ChromaCore
import Foundation
import Testing
@testable import ChromaIO

extension PSDLayerRecordTests {
    private func readEffect(_ key: String, _ fields: [PSDEffects.Entry], block: String = "lfx2",
                            depth: UInt16 = 16, mode: UInt16 = 3, large: Bool = false) throws -> (LayerStyle, Bool) {
        let effect = PSDDescriptor(type: key, entries: [("enab", .boolean(true))] + fields)
        let root = PSDDescriptor(type: "null", entries: [(key, .object(effect))])
        let plane = Data(count: 2 + 256 * Int(depth / 8))
        let result = try open(large: large, depth: depth, mode: mode, bottom: 16, channels: [(0, plane)],
                              blocks: [(block, Data(count: 4) + root.versionedBytes())])
        return (try #require(result.document.layers.first?.style), result.canSaveInPlace)
    }

    private func rewritten(_ style: LayerStyle, _ key: String) throws -> PSDDescriptor {
        var bytes = ByteReader(PSDEffects.write(style))
        try bytes.skip(4)
        return try #require(PSDDescriptor.readVersioned(&bytes).object(key))
    }

    @Test func gradientEffectOffsetsProtectTheSource() throws {
        for key in ["GrFl", "FrFX"] {
            for axis in ["Hrzn", "Vrtc"] {
                for value in [0.0, 25, -12.5] {
                    let point = PSDDescriptor(type: "Pnt ", entries: [(axis, .unit("#Prc", value))])
                    let (style, save) = try readEffect(key, [("Grad", Gradient.blackWhite.descriptorValue),
                                                            ("Ofst", .object(point))])
                    #expect(save == (value == 0))
                    #expect(try rewritten(style, key).object("Ofst")?.scalar(axis) == 0)
                }
            }
        }
    }

    @Test func linearGradientsUseTheLineBetweenTheFirstEdges() throws {
        let cases: [(Int, Int, Double, Double, Int, Int, Float)] = [
            // The 135° line runs from (96,64) to (32,0). At 60%, the 19 × 13
            // frame has a five-pixel horizontal and two-pixel vertical half-axis.
            (128, 64, 135, 100, 96, 32, 0.25),
            (19, 13, -27, 60, 14, 8, 1)
        ]
        for (width, height, angle, scale, x, y, expected) in cases {
            let fields: [PSDEffects.Entry] = [("Grad", Gradient.blackWhite.descriptorValue),
                                               ("Angl", .unit("#Ang", angle)), ("Scl ", .unit("#Prc", scale))]
            let (style, save) = try readEffect("GrFl", fields)
            #expect(save)
            var overlay = Layer(name: "Overlay", content: .solidColor(.white))
            overlay.style = style
            let descriptor = PSDDescriptor(type: "null", entries: fields)
            let fill = try #require(PSDEffects.gradientFill(descriptor) { Issue.record("Unexpected loss") })
            for layer in [overlay, Layer(name: "Fill", content: .gradientFill(fill))] {
                let document = Document(size: IntSize(width: width, height: height), layers: [layer])
                let value = CPUComposite(document).pixel(at: IntPoint(x: x, y: y)).x
                #expect(abs(value - expected) < 0.00001, "\(layer.name) at \(angle)°")
            }
        }
    }

    @Test(arguments: ["chroma", "psd", "psb"])
    func linearGradientDrawingSurvivesSave(_ format: String) throws {
        let fields: [PSDEffects.Entry] = [("Grad", Gradient.blackWhite.descriptorValue), ("Angl", .unit("#Ang", 135))]
        let (style, _) = try readEffect("GrFl", fields)
        let descriptor = PSDDescriptor(type: "null", entries: fields)
        let fill = try #require(PSDEffects.gradientFill(descriptor) { Issue.record("Unexpected loss") })
        var imported = Layer(name: "Imported", content: .gradientFill(fill))
        imported.style = style
        var native = Layer(name: "Native", content: .gradientFill(GradientFill(angle: 135)))
        native.style = LayerStyle()
        native.style?.gradientOverlay = GradientOverlayEffect()
        native.style?.gradientOverlay?.angle = 135
        let doc = Document(size: IntSize(width: 128, height: 64), layers: [imported, native])
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("lines." + format)
            if format == "chroma" {
                try DocumentIO.writeNative(doc, to: url)
                let features = try NativeAnnotationsTests.manifest(url)["features"] as? [String]
                #expect(features?.contains("layer-effect-drawing") == true)
            } else {
                try DocumentIO.writePSD(doc, flattened: PixelBuffer(size: doc.size), to: url)
            }
            let copy = try DocumentIO.read(from: url)
            try #require(copy.layers.count == 2)
            for (layer, expected) in zip(copy.layers, [Float(0.25), 0.328125]) {
                try #require(layer.kind == .gradientFill && layer.style?.gradientOverlay != nil)
                let point = IntPoint(x: 96, y: 32)
                var one = Document(size: doc.size, layers: [layer])
                #expect(abs(CPUComposite(one).pixel(at: point).x - expected) < 0.00001)
                one.layers[0].style = nil
                #expect(abs(CPUComposite(one).pixel(at: point).x - expected) < 0.00001)
            }
        }
    }

    @Test func gradientStrokePlacement() throws {
        let paint: [PSDEffects.Entry] = [("PntT", .enumeration("FrFl", "GrFl")), ("Grad", Gradient.blackWhite.descriptorValue)]
        let options: [PSDEffects.Entry] = [("Algn", .boolean(false)), ("Rvrs", .boolean(true)),
                                          ("Scl ", .unit("#Prc", 150)), ("Dthr", .boolean(true))]
        for changes in options.map({ [$0] }) + [options] {
            let (style, save) = try readEffect("FrFX", paint + changes, block: "lmfx")
            #expect(!save)
            #expect(style.stroke?.gradient != nil)
        }
        let (style, save) = try readEffect("FrFX", paint + [("Scl ", .unit("#Prc", 100)), ("Angl", .unit("#Ang", -36))])
        #expect(save)
        let stroke = try rewritten(style, "FrFX")
        #expect(stroke.scalar("Angl") == -36)
        #expect(stroke.boolean("Rvrs") == false)
        #expect(stroke.boolean("Algn") == true)
        #expect(stroke.scalar("Scl ") == 100)
        let (overlay, editable) = try readEffect("GrFl", [("Grad", Gradient.blackWhite.descriptorValue)] + options)
        #expect(editable)
        #expect(overlay.gradientOverlay?.scale == 1.5)
        #expect(overlay.gradientOverlay?.reverse == true)
        #expect(overlay.gradientOverlay?.alignWithLayer == false)
    }

    @Test func unsupportedGlowPaintRequiresACopy() throws {
        let noise = PSDDescriptor(type: "Grdn", entries: [("GrdF", .enumeration("GrdF", "ClNs"))])
        for key in ["OrGl", "IrGl"] {
            for value in [PSDDescriptor.Value.object(noise), .boolean(false)] {
                let (_, save) = try readEffect(key, [("Grad", value)])
                #expect(!save)
            }
            let (style, save) = try readEffect(key, [("Grad", Gradient.blackWhite.descriptorValue)])
            #expect(save)
            #expect(try rewritten(style, key).object("Grad") != nil)
            let (solid, editable) = try readEffect(key, [("Clr ", .object(PSDAdjustments.rgbDescriptor(.white)))])
            #expect(editable)
            #expect(try rewritten(solid, key).object("Clr ") != nil)
        }
    }

    @Test func contourGeometryDeterminesSaveEligibility() throws {
        let points = [(0, 0), (64, 245), (240, 20), (255, 255)].map { x, y in
            PSDDescriptor.Value.object(PSDDescriptor(type: "CrPt", entries: [
                ("Hrzn", .number(Double(x))), ("Vrtc", .number(Double(y)))
            ]))
        }
        for key in ["DrSh", "IrSh", "OrGl", "IrGl", "ebbl", "ChFX"] {
            let field = key == "ChFX" ? "MpgS" : "TrnS"
            for name in ["Custom", "Linear"] {
                let curve = PSDDescriptor(type: "ShpC", entries: [("Nm  ", .text(name)), ("Crv ", .list(points))])
                let (_, save) = try readEffect(key, [(field, .object(curve))])
                #expect(!save)
            }
            for preset in EffectContour.allCases {
                let (style, save) = try readEffect(key, [(field, preset.descriptorValue)])
                #expect(save)
                let original = PSDDescriptor(type: key, entries: [(field, preset.descriptorValue)])
                let result = try rewritten(style, key)
                let points = result.object(field)?.objects("Crv ").map { $0.versionedBytes() }
                #expect(points == original.object(field)?.objects("Crv ").map { $0.versionedBytes() })
            }
        }
    }

    @Test func middleGradientStopCannotDisappearSilently() throws {
        for type in ["RGBC", "Grsc", "unknown"] {
            let middle = type == "RGBC" ? PSDAdjustments.rgbDescriptor(RGBA(white: 0.2))
                : PSDDescriptor(type: type, entries: [("Gry ", .number(20))])
            let colors = [PSDAdjustments.rgbDescriptor(.white), middle, PSDAdjustments.rgbDescriptor(.black)]
            let stops = colors.enumerated().map { index, color in
                PSDDescriptor.Value.object(PSDDescriptor(type: "Clrt", entries: [
                    ("Lctn", .number(Double(index * 2048))), ("Clr ", .object(color))
                ]))
            }
            let gradient = PSDDescriptor(type: "Grdn", entries: [("Clrs", .list(stops))])
            let (style, save) = try readEffect("GrFl", [("Grad", .object(gradient))])
            let result = try #require(style.gradientOverlay?.gradient)
            #expect(result.stops.count == 3 || !save)
            if save {
                #expect(abs(result.color(at: 0.5).r - 0.2) < 0.000001)
                #expect(try rewritten(style, "GrFl").object("Grad")?.objects("Clrs").count == 3)
            }
            if type == "RGBC" { #expect(save) }
        }
    }

    @Test func effectColorSpacesAndIncompleteColors() throws {
        for ink in [0.0, 20, 50, 100] {
            let gray = PSDDescriptor(type: "Grsc", entries: [("Gry ", .number(ink))])
            let (overlay, save) = try readEffect("SoFi", [("Clr ", .object(gray))])
            #expect(overlay.colorOverlay?.color == RGBA(white: Float(1 - ink / 100)))
            #expect(!save)
        }
        let white = PSDDescriptor(type: "RGBC", entries: [
            ("redFloat", .double(1.00000286)), ("greenFloat", .double(0.99999887)), ("blueFloat", .double(1.00000346))
        ])
        let invalid = PSDDescriptor(type: "RGBC", entries: [("Rd  ", .number(20))])
        for key in ["SoFi", "DrSh", "IrSh", "OrGl", "IrGl", "FrFX", "ChFX", "ebbl"] {
            for field in key == "ebbl" ? ["hglC", "sdwC"] : ["Clr "] {
                let (_, save) = try readEffect(key, [(field, .object(invalid))])
                #expect(!save)
                let (style, _) = try readEffect(key, [(field, .object(white))])
                let color = try #require(try rewritten(style, key).object(field))
                for component in ["Rd  ", "Grn ", "Bl  "] {
                    #expect((color.scalar(component) ?? 0) > 254.99)
                }
                let (_, valid) = try readEffect(key, [(field, .object(PSDAdjustments.rgbDescriptor(.white)))])
                #expect(valid)
            }
        }
    }

    @Test func grayPaintUsesDeviceInkPercentages() throws {
        let gray = PSDDescriptor(type: "Grsc", entries: [("Gry ", .double(62.92646825313568))])
        let expected = Float(94.537 / 255)
        let color = PSDDescriptor.Value.object(gray)
        let solid = PSDDescriptor(type: "null", entries: [("Clr ", color)])
        let tint = PSDDescriptor(type: "null", entries: [("useTint", .boolean(true)), ("tintColor", color)])
        let cache = Data(count: 2) + Data(repeating: 128, count: 256)
        let shape = try open(mode: 1, bottom: 16, channels: [(0, cache)],
                             blocks: [("SoCo", solid.versionedBytes()), ("vmsk", try rectangle())])
        #expect(shape.document.layers.first?.kind == .pixels)
        #expect(!shape.canSaveInPlace)
        let stops = [0.0, 4096].map { position in
            PSDDescriptor.Value.object(PSDDescriptor(type: "Clrt", entries: [("Lctn", .number(position)), ("Clr ", color)]))
        }
        let paint = PSDDescriptor(type: "Grdn", entries: [("Clrs", .list(stops))])
        let fill = PSDDescriptor(type: "null", entries: [("Grad", .object(paint))])
        for mode: UInt16 in [1, 3] {
            for (key, descriptor) in [("SoCo", solid), ("GdFl", fill), ("blwh", tint)] {
                let input = try open(mode: mode, blocks: [(key, descriptor.versionedBytes())])
                #expect(!input.canSaveInPlace)
                let actual: RGBA?
                switch input.document.layers.first?.content {
                case .solidColor(let color): actual = color
                case .gradientFill(let fill): actual = fill.gradient.stops.first?.color
                case .adjustment(.blackAndWhite(let params)): actual = params.tint
                default: actual = nil
                }
                #expect(abs((actual?.r ?? -1) - expected) < 0.00001)
            }
            let (style, save) = try readEffect("FrFX", [("Clr ", color)], depth: 8, mode: mode)
            #expect(!save)
            #expect(abs((style.stroke?.color.r ?? -1) - expected) < 0.00001)
        }
    }

    @Test func legacyEffectColorsRequireReadableComponents() throws {
        for version in [0, 2] {
            for mode: UInt16 in [0, 8, 99] {
                var body = Data()
                body.appendBE(UInt32(version))
                body.appendTag("8BIMnorm")
                body.appendBE(mode)
                body.appendBE(UInt16(5000))
                body.append(Data(count: 6))
                body.append(contentsOf: [255, 1])
                if version == 2 { body.append(body[12..<22]) }
                var block = Data([0, 0, 0, 1])
                block.appendTag("8BIMsofi")
                try block.appendSized(body)
                let input = try open(bottom: 16, channels: [(0, Data(count: 258))], blocks: [("lrFX", block)])
                #expect(input.canSaveInPlace == (mode != 99))
                if mode == 8 { #expect(input.document.layers.first?.style?.colorOverlay?.color == RGBA(white: 0.5)) }
            }
        }
    }

    @Test func omittedGradientAngleIsHorizontal() throws {
        for angle in [nil, 0.0, 90, -31] {
            for reverse in [false, true] {
                var fields: [PSDEffects.Entry] = [("Grad", Gradient.blackWhite.descriptorValue), ("Rvrs", .boolean(reverse))]
                if let angle { fields.append(("Angl", .unit("#Ang", angle))) }
                let input = try open(blocks: [("GdFl", PSDDescriptor(type: "null", entries: fields).versionedBytes())])
                let layer = try #require(input.document.layers.first)
                guard case .gradientFill(let fill) = layer.content else { Issue.record("Missing fill"); return }
                #expect(fill.angle == (angle ?? 0))
                var bytes = ByteReader(PSDEffects.writeGradientFill(fill))
                #expect(try PSDDescriptor.readVersioned(&bytes).scalar("Angl") == (angle ?? 0))
                if angle == nil || angle == 0 {
                    let sampler = fill.sampler(in: input.document.bounds, for: layer)
                    let left = sampler.color(at: IntPoint(x: 2, y: 8)).r
                    let right = sampler.color(at: IntPoint(x: 13, y: 8)).r
                    #expect(reverse ? left - right > 0.5 : right - left > 0.5)
                }
            }
        }
    }

    @Test func coincidentStopsSurviveIndependentTracks() throws {
        func track(_ alpha: Bool, _ edge: Bool) -> PSDDescriptor.Value {
            let positions = edge ? [0, 2048, 2048, 4096] : [0, 4096]
            return .list(positions.enumerated().map { index, position in
                let high = index >= positions.count / 2
                let paint: PSDEffects.Entry = alpha ? ("Opct", .unit("#Prc", high || !edge ? 100 : 0))
                    : ("Clr ", .object(PSDAdjustments.rgbDescriptor(high ? .white : .black)))
                return .object(PSDDescriptor(type: alpha ? "TrnS" : "Clrt", entries: [
                    ("Lctn", .number(Double(position))), ("Mdpn", .number(!edge && !alpha ? 25 : 50)), paint
                ]))
            })
        }
        for (color, alpha) in [(true, false), (false, true), (true, true)] {
            let ramp = PSDDescriptor(type: "Grdn", entries: [("Clrs", track(false, color)), ("Trns", track(true, alpha))])
            let fill = PSDDescriptor(type: "null", entries: [("Grad", .object(ramp))])
            let input = try open(depth: 16, blocks: [("GdFl", fill.versionedBytes())])
            guard case .gradientFill(let result)? = input.document.layers.first?.content else {
                Issue.record("Missing fill"); return
            }
            var bytes = ByteReader(PSDEffects.writeGradientFill(result))
            let copy = try #require(PSDDescriptor.readVersioned(&bytes).gradient(onLoss: { Issue.record("Lost stop") }))
            for gradient in [result.gradient, copy] {
                #expect(gradient.stops.filter { $0.location == 0.5 }.count == 2)
                for t: Float in [0.25, 0.49, 0.51, 0.75] {
                    let sample = gradient.color(at: t)
                    if color { #expect(sample.r == (t < 0.5 ? 0 : 1)) }
                    else if t == 0.25 { #expect(sample.r == 0.5) }
                    #expect(sample.a == (alpha && t < 0.5 ? 0 : 1))
                }
            }
        }
    }

    @Test func gradientInterpolationRoundTripsThroughNativeAndPSD() throws {
        let colors = Gradient.twoColor(RGBA(r: 1, g: 0, b: 0), RGBA(r: 0, g: 0, b: 1))
        guard case .object(let descriptor) = colors.descriptorValue else { return }
        #expect(descriptor.scalar("Intr") == 0)
        let cases: [(String, Double, [Int])] = [
            ("Gcls", 0, [191, 0, 64]), ("Gcls", 4096, [203, 0, 52]), ("Lnr ", 4096, [231, 0, 124]),
            ("Perc", 4096, [209, 68, 97]), ("Smoo", 4096, [202, 71, 105])
        ]
        for (method, smoothness, quarter) in cases {
            let gradient = PSDDescriptor(type: "Grdn", entries: descriptor.entries.filter { $0.0 != "Intr" }
                                         + [("Intr", .double(smoothness))])
            let choice = PSDDescriptor.Value.enumeration("gradientInterpolationMethodType", method)
            let fill = PSDDescriptor(type: "null", entries: [
                ("Grad", .object(gradient)), ("Angl", .unit("#Ang", 0)), ("gradientsInterpolationMethod", choice)
            ])
            let input = try open(blocks: [("GdFl", fill.versionedBytes())])
            #expect(input.canSaveInPlace)
            try withIOTestDirectory { directory in
                let url = directory.appendingPathComponent("gradient.chroma")
                try DocumentIO.writeNative(input.document, to: url)
                let manifest = try NativeAnnotationsTests.manifest(url)
                let declared = (manifest["features"] as? [String])?.contains("gradient-interpolation")
                #expect(declared == (method != "Gcls" || smoothness != 0))
                let document = try DocumentIO.read(from: url)
                guard case .gradientFill(let result)? = document.layers.first?.content else {
                    Issue.record("Missing gradient"); return
                }
                let sample = result.gradient.color(at: 0.25)
                for (actual, expected) in zip([sample.r, sample.g, sample.b], quarter) {
                    #expect(abs(actual * 255 - Float(expected)) < 2)
                }
                var bytes = ByteReader(PSDEffects.writeGradientFill(result))
                let saved = try PSDDescriptor.readVersioned(&bytes)
                #expect(saved.object("Grad")?.scalar("Intr") == smoothness)
                #expect(saved.enumeration("gradientsInterpolationMethod") == method)
            }
            for key in ["GrFl", "FrFX"] {
                let field = key == "GrFl" ? "gs99" : "gradientsInterpolationMethod"
                let (style, save) = try readEffect(key, [("Grad", .object(gradient)), (field, choice)])
                #expect(save)
                let effect = try rewritten(style, key)
                #expect(effect.enumeration(field) == method)
                #expect(effect.object("Grad")?.scalar("Intr") == smoothness)
            }
        }
    }

    @Test func gradientInterpolationRecognizesOnlyCompleteLegacySignatures() throws {
        var resources = Data()
        for (id, count) in [(1005, 16), (1037, 4), (1049, 4)] {
            resources.appendTag("8BIM")
            resources.appendBE(UInt16(id))
            resources.appendBE(UInt16(0))
            try resources.appendSized(Data(count: count))
        }
        var name = Data()
        name.appendUnicode("Layer\0")
        guard case .object(let base) = Gradient.blackWhite.descriptorValue else { return }
        let fields = base.entries.map { $0.0 == "Intr" ? ("Intr", PSDDescriptor.Value.double(4096)) : $0 }
        let ramp = PSDDescriptor(type: "Grdn", entries: fields)
        let reordered = PSDDescriptor(type: "Grdn", entries: fields.reversed())
        let legacy = PSDDescriptor(type: "null", entries: [("Grad", .object(ramp))])
        let edited = PSDDescriptor(type: "null", entries: [("Grad", .object(reordered))])
        let imported = PSDDescriptor(type: "null", entries: [
            ("Grad", .object(ramp)), ("gradientsInterpolationMethod", .enumeration("gradientInterpolationMethodType", "Gcls"))
        ])
        func quarter(_ fill: PSDDescriptor, prefix: Data, named: Bool) throws -> Float {
            let blocks = (named ? [("luni", name)] : []) + [("GdFl", fill.versionedBytes())]
            let input = try open(blocks: blocks, resources: prefix)
            guard case .gradientFill(let fill)? = input.document.layers.first?.content else {
                Issue.record("Missing fill"); return -1
            }
            return fill.gradient.color(at: 0.25).r
        }
        // The released writer put a moved midpoint on the first stop of each track.
        let moved = fields.map { key, value -> PSDEffects.Entry in
            guard case .list(var track) = value, case .object(let first) = track[0] else { return (key, value) }
            let entries = first.entries.map { $0.0 == "Mdpn" ? ("Mdpn", PSDDescriptor.Value.number(25)) : $0 }
            track[0] = .object(PSDDescriptor(type: first.type, entries: entries))
            return (key, .list(track))
        }
        let old = PSDDescriptor(type: "null", entries: [("Grad", .object(PSDDescriptor(type: "Grdn", entries: moved)))])
        #expect(try quarter(old, prefix: resources, named: true) == 0.5)
        #expect(try quarter(old, prefix: Data(), named: true) == 0.203125)
        #expect(try quarter(legacy, prefix: resources, named: true) == 0.25)
        #expect(try quarter(legacy, prefix: Data(), named: true) == 0.203125)
        #expect(try quarter(legacy, prefix: resources, named: false) == 0.203125)
        #expect(try quarter(edited, prefix: resources, named: true) == 0.203125)
        #expect(try quarter(imported, prefix: resources, named: true) == 0.203125)
        let original = try #require(PSDEffects.gradientFill(legacy, onLoss: { Issue.record("Unexpected loss") }))
        var bytes = ByteReader(PSDEffects.writeGradientFill(original))
        #expect(try quarter(PSDDescriptor.readVersioned(&bytes), prefix: resources, named: true) == 0.203125)
    }

    @Test func gradientInterpolationUsesComplexSmoothCaches() throws {
        let channels = (0...2).map { (Int16($0), Data(count: 2) + Data(repeating: UInt8($0 == 2 ? 255 : 0), count: 256)) }
        for variant in 0...3 {
            var gradient = Gradient.blackWhite
            if variant == 1 { gradient.stops.insert(.init(location: 0.5, color: .white), at: 1) }
            if variant == 2 { gradient.stops[0].midpoint = 0.25 }
            if variant == 3 { gradient.stops[1].color.a = 0.4 }
            let bytes = PSDDescriptor(type: "null", entries: [
                ("Grad", gradient.descriptorValue),
                ("gradientsInterpolationMethod", .enumeration("gradientInterpolationMethodType", "Smoo"))
            ]).versionedBytes()
            let live = try open(blocks: [("GdFl", bytes)])
            #expect(live.document.layers.first?.kind == .gradientFill)
            #expect(live.canSaveInPlace)
            for extra in [[], [("vmsk", try rectangle() + Data(count: 2))]] {
                let cached = try open(bottom: 16, channels: channels, blocks: [("GdFl", bytes)] + extra)
                #expect(cached.document.layers.first?.kind == (variant == 0 ? .gradientFill : .pixels))
                if variant != 0 {
                    #expect(!cached.canSaveInPlace)
                    #expect(CPUComposite(cached.document).pixel(at: .zero) == SIMD4<Float>(0, 0, 1, 1))
                }
            }
        }
    }

    @Test(arguments: ["psd", "psb"])
    func smoothFillKeepsItsOutlineThroughSave(_ ext: String) throws {
        var gradient = Gradient.blackWhite
        gradient.stops.insert(.init(location: 0.5, color: .white), at: 1)
        let descriptor = PSDDescriptor(type: "null", entries: [
            ("Grad", gradient.descriptorValue),
            ("gradientsInterpolationMethod", .enumeration("gradientInterpolationMethodType", "Smoo"))
        ])
        // Open an editable fill without a cache, then give it a nonrectangular mask.
        var document = try open(blocks: [("GdFl", descriptor.versionedBytes())]).document
        let points = [CGPoint(x: 2, y: 2), CGPoint(x: 14, y: 2), CGPoint(x: 2, y: 14)]
        let triangle = Subpath(anchors: points.map { PathAnchor($0) }, isClosed: true)
        document.layers[0].vectorMask = VectorMask(path: VectorPath(name: "Clip", subpaths: [triangle]))
        let before = CPUComposite(document)
        var flat = PixelBuffer(size: size)
        for y in 0..<size.height {
            for x in 0..<size.width { flat.setPixel(x, y, before.pixel(at: IntPoint(x: x, y: y))) }
        }
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("smooth.\(ext)")
            try DocumentIO.writePSD(document, flattened: flat, to: url)
            let input = try DocumentIO.readForEditing(from: url, labProfile: { _ in .sRGB }, labConversion: .init())
            #expect(input.canSaveInPlace)
            guard case .gradientFill(let fill)? = input.document.layers.first?.content else {
                Issue.record("Expected an editable Smooth gradient fill")
                return
            }
            #expect(fill.gradient.interpolation == .smooth)
            #expect(fill.gradient.stops == gradient.stops)
            #expect(input.document.layers.first?.vectorMask != nil)
            let after = CPUComposite(input.document)
            #expect(after.pixel(at: IntPoint(x: 4, y: 4)).w == 1)
            #expect(after.pixel(at: IntPoint(x: 12, y: 12)).w == 0)
        }
    }

    @Test func gradientInterpolationPreservesEditedEffectsAndMidpoints() throws {
        let stops = Gradient(stops: [
            .init(location: 0, color: .black, midpoint: 0.25), .init(location: 0.5, color: .white, midpoint: 0.75),
            .init(location: 1, color: .black)
        ])
        guard case .object(let ramp) = stops.descriptorValue else { return }
        let fields = ramp.entries.map { $0.0 == "Intr" ? ("Intr", PSDDescriptor.Value.double(4096)) : $0 }
        let (original, save) = try readEffect("IrGl", [
            ("Grad", .object(PSDDescriptor(type: "Grdn", entries: fields))),
            ("gradientsInterpolationMethod", .enumeration("gradientInterpolationMethodType", "Lnr "))
        ])
        var gradient = try #require(original.innerGlow?.gradient)
        let midpoint = gradient.color(at: 0.125).r
        // The middle white stop has zero tangent, so the remapped midpoint is 9/16 in linear light.
        #expect(abs(midpoint * 255 - 198) < 1)
        #expect(gradient.color(at: 0.875).r == midpoint)
        gradient.stops[2].color = .clear
        var style = original
        style.innerGlow?.gradient = gradient
        #expect(save)
        var layer = Layer(name: "Paint", content: .solidColor(.white))
        layer.style = style
        layer.isVisible = false
        layer.locks = .all
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("effect.chroma")
            try DocumentIO.writeNative(Document(size: size, layers: [Layer.group("Group", children: [layer])]), to: url)
            let result = try DocumentIO.read(from: url)
            #expect(result.layer(layer.id)?.style?.innerGlow?.gradient == gradient)
            let manifest = try NativeAnnotationsTests.manifest(url)
            #expect(manifest["features"] as? [String] == ["gradient-interpolation", "layer-effect-drawing"])
        }
    }

    @Test func gradientInterpolationInLayeredModes() throws {
        let paint: [PSDEffects.Entry] = [
            ("Grad", Gradient.blackWhite.descriptorValue),
            ("gs99", .enumeration("gradientInterpolationMethodType", "Lnr ")),
            ("Angl", .unit("#Ang", -24)), ("Scl ", .unit("#Prc", 115))
        ]
        let modes: [(UInt16, [UInt16])] = [(3, [8, 16, 32]), (1, [8, 16, 32]), (9, [8, 16])]
        for (mode, depths) in modes {
            for depth in depths {
                for large in [false, true] {
                    let (style, _) = try readEffect("GrFl", paint, block: "lfxs", depth: depth, mode: mode, large: large)
                    let result = try rewritten(style, "GrFl")
                    #expect(result.enumeration("gs99") == "Lnr ")
                    #expect(result.scalar("Angl") == -24)
                    #expect(abs((result.scalar("Scl ") ?? 0) - 115) < 0.00001)
                }
            }
        }
        #expect(throws: IOError.self) { try readEffect("GrFl", paint, mode: 4) }
    }

    @Test func gradientInterpolationKeepsCachesForUnmatchedGeometryAndGrayPaint() throws {
        let channels = (0...2).map { (Int16($0), Data(count: 2) + Data(repeating: UInt8($0 == 2 ? 255 : 0), count: 256)) }
        let path = try rectangle() + Data(count: 2)
        guard case .object(let base) = Gradient.blackWhite.descriptorValue else { return }
        let fields = base.entries.map { $0.0 == "Intr" ? ("Intr", PSDDescriptor.Value.double(4096)) : $0 }
        let ramp = PSDDescriptor(type: "Grdn", entries: fields)
        for style in ["Angl", "Rflc", "Rdl ", "Dmnd"] {
            let entries: [PSDEffects.Entry] = [("Grad", .object(ramp)), ("Type", .enumeration("GrdT", style)),
                                               ("Angl", .unit("#Ang", 30))]
            let live = PSDDescriptor(type: "null", entries: entries)
            let shape = try open(bottom: 16, channels: channels, blocks: [("GdFl", live.versionedBytes()), ("vmsk", path)])
            #expect(shape.document.layers.first?.kind == .gradientFill)
            let dithered = PSDDescriptor(type: "null", entries: entries + [("Dthr", .boolean(true))])
            let dither = try open(bottom: 16, channels: channels, blocks: [("GdFl", dithered.versionedBytes()), ("vmsk", path)])
            #expect(dither.document.layers.first?.kind == (style == "Dmnd" ? .pixels : .gradientFill))
            let offset = PSDDescriptor(type: "Pnt ", entries: [("Hrzn", .number(15))])
            let cached = PSDDescriptor(type: "null", entries: entries + [("Ofst", .object(offset))])
            let moved = try open(bottom: 16, channels: channels, blocks: [("GdFl", cached.versionedBytes()), ("vmsk", path)])
            #expect(moved.document.layers.first?.kind == .pixels)
        }
        let variants: [PSDEffects.Entry] = [("Dthr", .boolean(true)), ("Angl", .unit("#Ang", 30))]
        for option in variants {
            let d = PSDDescriptor(type: "null", entries: [("Grad", .object(ramp)), option])
            let input = try open(bottom: 16, channels: channels, blocks: [("GdFl", d.versionedBytes()), ("vmsk", path)])
            #expect(input.document.layers.first?.kind == .pixels)
            #expect(!input.canSaveInPlace)
        }
        let stops = [0.0, 4096].map { position in
            let color = PSDDescriptor(type: "Grsc", entries: [("Gry ", .number(60))])
            return PSDDescriptor.Value.object(PSDDescriptor(type: "Clrt", entries: [
                ("Lctn", .number(position)), ("Clr ", .object(color))
            ]))
        }
        let gray = PSDDescriptor(type: "Grdn", entries: [("Clrs", .list(stops))])
        let fill = PSDDescriptor(type: "null", entries: [("Grad", .object(gray))])
        let input = try open(mode: 1, bottom: 16, channels: [channels[0]], blocks: [("GdFl", fill.versionedBytes())])
        #expect(input.document.layers.first?.kind == .pixels)
        #expect(!input.canSaveInPlace)
    }

    @Test func contourPresetCoordinatesAndTolerance() throws {
        typealias Points = [(Int, Int)]
        let stock: Points = [(0, 0), (32, 7), (64, 38), (96, 101), (128, 166), (159, 209),
                             (191, 235), (223, 248), (255, 255)]
        let legacy: Points = [(0, 0), (32, 8), (64, 40), (96, 100), (128, 168), (160, 208),
                              (192, 236), (224, 248), (255, 255)]
        func read(_ points: Points, corner: Int? = nil) throws -> (LayerStyle, Bool) {
            let curve = points.enumerated().map { index, pair in
                var fields: [PSDEffects.Entry] = [("Hrzn", .number(Double(pair.0))), ("Vrtc", .number(Double(pair.1)))]
                if index == corner { fields.append(("Cnty", .boolean(true))) }
                return PSDDescriptor.Value.object(PSDDescriptor(type: "CrPt", entries: fields))
            }
            let path = PSDDescriptor(type: "ShpC", entries: [("Crv ", .list(curve))])
            return try readEffect("ChFX", [("MpgS", .object(path))])
        }
        for points in [stock, legacy] {
            let (style, save) = try read(points)
            #expect(save)
            #expect(style.satin?.contour == .gaussian)
            let written = try #require(try rewritten(style, "ChFX").object("MpgS"))
            #expect(written.objects("Crv ").compactMap { $0.scalar("Hrzn") } == stock.map { Double($0.0) })
            #expect(written.objects("Crv ").compactMap { $0.scalar("Vrtc") } == stock.map { Double($0.1) })
        }
        var edited = stock
        edited[1].1 += 1
        #expect(try !read(edited).1)
        let near: Points = [(0, 0), (130, 253), (255, 0)]
        let (cone, save) = try read(near)
        #expect(save)
        #expect(cone.satin?.contour == .cone)
        #expect(try !read(near, corner: 1).1)
        #expect(try !read([(0, 0), (131, 255), (255, 0)]).1)
        #expect(try !read([(0, 0), (128, 252), (255, 0)]).1)
        #expect(try !read([(0, 1), (128, 255), (255, 0)]).1)
        #expect(try !read([(0, 0), (128, 255), (254, 0)]).1)
    }

    @Test func gradientInterpolationUsesAClampedSplineThroughAllStops() throws {
        func ramp(_ points: [(Int, Int, RGBA)]) throws -> Gradient {
            let colors = points.map { location, midpoint, color in
                PSDDescriptor.Value.object(PSDDescriptor(type: "Clrt", entries: [
                    ("Lctn", .number(Double(location))), ("Mdpn", .number(Double(midpoint))),
                    ("Clr ", .object(PSDAdjustments.rgbDescriptor(color)))
                ]))
            }
            let alphas = points.map { location, midpoint, color in
                PSDDescriptor.Value.object(PSDDescriptor(type: "TrnS", entries: [
                    ("Lctn", .number(Double(location))), ("Mdpn", .number(Double(midpoint))),
                    ("Opct", .unit("#Prc", Double(color.a) * 100))
                ]))
            }
            let value = PSDDescriptor(type: "Grdn", entries: [
                ("Clrs", .list(colors)), ("Trns", .list(alphas)), ("Intr", .double(4096))
            ])
            let fill = PSDDescriptor(type: "null", entries: [("Grad", .object(value))])
            return try #require(fill.gradient(onLoss: { Issue.record("Unexpected loss") }))
        }
        let gray = try ramp([0, 64, 128, 191, 255].enumerated().map { index, value in
            let level = Float(value) / 255
            return (index * 1024, 50, RGBA(white: level, a: level))
        })
        let expected = [0, 12, 28, 46, 64, 80, 96, 112, 128, 144, 160, 175, 191, 208, 227, 243, 255]
        let table = gray.lut(count: 17)
        for (i, code) in expected.enumerated() {
            let color = gray.color(at: Float(i) / 16)
            #expect(color == table[i])
            #expect(abs(color.r * 255 - Float(code)) <= 0.51)
            #expect(color.r == color.a)
        }

        // Samples from a cached five-stop ramp with a narrow interval and a 13% midpoint.
        func rgb(_ r: Float, _ g: Float, _ b: Float) -> RGBA { RGBA(r: r / 255, g: g / 255, b: b / 255) }
        let chrome = try ramp([(0, 50, rgb(40.8, 136.81, 204)), (2048, 50, .white), (2130, 13, rgb(144, 105.73, 0)),
                               (2621, 50, rgb(217, 159.33, 0)), (4096, 50, .white)])
        for (position, reference) in [(0.1, rgb(75, 157, 216)), (0.51, rgb(172, 142, 64)),
                                      (0.53, rgb(144, 106, 0)), (0.7, rgb(226, 174, 31))] {
            let difference = chrome.color(at: Float(position)).simd - reference.simd
            for k in 0..<3 { #expect(abs(difference[k]) * 255 < 1) }
        }
    }

    @Test func gradientInterpolationMidpointsBelongToEndingStops() throws {
        func track(_ alphas: Bool, _ locations: [Int], _ midpoints: [Int]) -> PSDDescriptor.Value {
            .list(locations.indices.map { i in
                let white = i % 2 == 1
                let paint: PSDEffects.Entry = alphas ? ("Opct", .unit("#Prc", white ? 100 : 0))
                    : ("Clr ", .object(PSDAdjustments.rgbDescriptor(white ? .white : .black)))
                return .object(PSDDescriptor(type: alphas ? "TrnS" : "Clrt", entries: [
                    ("Lctn", .number(Double(locations[i]))), ("Mdpn", .number(Double(midpoints[i]))), paint
                ]))
            })
        }
        for (locations, mids) in [([0, 4096], [50, 25]), ([0, 2048, 2048, 4096], [50, 25, 50, 75])] {
            let ramp = PSDDescriptor(type: "Grdn", entries: [
                ("Clrs", track(false, locations, mids)), ("Trns", track(true, locations, mids))
            ])
            let descriptor = PSDDescriptor(type: "null", entries: [("Grad", .object(ramp))])
            let fill = try #require(PSDEffects.gradientFill(descriptor, onLoss: { Issue.record("Unexpected loss") }))
            let first = fill.gradient.color(at: locations.count == 2 ? 0.25 : 0.125)
            #expect(first == RGBA(white: 0.5, a: 0.5))
            if locations.count == 4 { #expect(fill.gradient.color(at: 0.875) == first) }
            var bytes = ByteReader(PSDEffects.writeGradientFill(fill))
            let output = try PSDDescriptor.readVersioned(&bytes)
            for key in ["Clrs", "Trns"] {
                let stops = try #require(output.object("Grad")).objects(key)
                #expect(stops.compactMap { $0.scalar("Mdpn") } == mids.map(Double.init))
            }
            #expect(output.gradient(onLoss: { Issue.record("Lost stop") }) == fill.gradient)
        }
        let independent = PSDDescriptor(type: "Grdn", entries: [
            ("Clrs", track(false, [0, 4096], [50, 25])), ("Trns", track(true, [0, 4096], [50, 75]))
        ])
        let fill = PSDDescriptor(type: "null", entries: [("Grad", .object(independent))])
        let merged = try #require(fill.gradient(onLoss: { Issue.record("Lost bend") }))
        #expect(merged.color(at: 0.25).r == 0.5)
        #expect(merged.color(at: 0.75).a == 0.5)
        let smooth = PSDDescriptor(type: "null", entries: [
            ("Grad", .object(PSDDescriptor(type: "Grdn", entries: [("Clrs", track(false, [0, 4096], [50, 13]))]))),
            ("gradientsInterpolationMethod", .enumeration("gradientInterpolationMethodType", "Smoo"))
        ])
        let cache = (0...2).map { (Int16($0), Data(count: 258)) }
        let input = try open(bottom: 16, channels: cache, blocks: [("GdFl", smooth.versionedBytes())])
        #expect(input.document.layers.first?.kind == .pixels)
        #expect(!input.canSaveInPlace)
    }
}

extension PSDLayerRecordTests {
    @Test func effectModeNamesAndUnknownPaint() throws {
        for mode in BlendMode.allCases {
            let (style, save) = try readEffect("DrSh", [("Md  ", .enumeration("BlnM", mode.rawValue))])
            #expect(style.dropShadow?.blendMode == mode)
            #expect(save)
        }
        let paint: [PSDEffects.Entry] = [("Md  ", .enumeration("BlnM", "difference"))]
        for key in ["DrSh", "IrSh", "OrGl", "IrGl", "ChFX", "SoFi", "FrFX", "GrFl"] {
            let extra: [PSDEffects.Entry] = key == "GrFl" ? [("Grad", Gradient.blackWhite.descriptorValue)] : []
            let (style, save) = try readEffect(key, paint + extra, large: true)
            #expect(!save) // PSB always requires Save As.
            #expect(try rewritten(style, key).enumeration("Md  ") == "Dfrn")
            let (_, unknown) = try readEffect(key, [("Md  ", .enumeration("BlnM", "missing"))] + extra)
            #expect(!unknown)
        }
        let (bevel, save) = try readEffect("ebbl", [("hglM", .enumeration("BlnM", "softLight")),
                                                   ("sdwM", .enumeration("BlnM", "darken"))])
        #expect(save)
        #expect(bevel.bevelEmboss?.highlightMode == .softLight)
        #expect(bevel.bevelEmboss?.shadowMode == .darken)
        #expect(try !readEffect("ebbl", [("sdwM", .boolean(true))]).1)

        let tile = Pattern(name: "Tile", buffer: PixelBuffer(width: 2, height: 2, fill: .white))
        var patterns = PSDPatterns.Writer()
        let layout = try PSDColorLayout(document: Document(size: size, layers: []), options: .init())
        let fields = try #require(try patterns.overlay(PatternOverlayEffect(pattern: tile), layout: layout))
        let overlay = PSDDescriptor(type: "patternFill", entries: paint + fields)
        let root = PSDDescriptor(type: "null", entries: [("patternFill", .object(overlay))])
        let result = try open(bottom: 16, channels: [(0, Data(count: 258))],
                              blocks: [("lfx2", Data(count: 4) + root.versionedBytes())], patterns: patterns.block())
        #expect(result.document.layers.first?.style?.patternOverlay?.blendMode == .difference)
    }
}
