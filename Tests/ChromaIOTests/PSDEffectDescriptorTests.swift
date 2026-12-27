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
}
