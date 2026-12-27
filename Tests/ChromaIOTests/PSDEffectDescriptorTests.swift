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
}
