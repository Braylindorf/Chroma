import ChromaCore
import ChromaRender
@testable import ChromaTestSupport
@testable import ChromaUI
import Foundation
import simd
import Testing

/// Edits on layers that change whether clipped layers and interior effects blend together with their base.
@MainActor
@Suite struct BlendingGroupEditingTests {
    private static let size = IntSize(width: 16, height: 16)
    private static let groups = [(true, false), (false, false), (true, true), (false, true)]

    private static func paint(_ name: String, _ color: RGBA) -> Layer {
        .pixels(name, buffer: PixelBuffer(width: 16, height: 16, fill: color), format: .rgba8)
    }

    private static func session(_ groups: (Bool, Bool), _ mode: BlendMode = .multiply, pattern: Bool = false)
        -> (session: EditorSession, base: LayerID, clip: LayerID) {
        var base = paint("Base", RGBA(r: 0.3, g: 0.55, b: 0.9)), clip = paint("Clip", RGBA(r: 0.2, g: 0.9, b: 0.6))
        (base.blendMode, base.fillOpacity) = (mode, 0.5)
        (base.blendsClippedLayersAsGroup, base.blendsInteriorEffectsAsGroup) = groups
        var overlay = ColorOverlayEffect()
        (overlay.color, overlay.opacity, overlay.blendMode) = (RGBA(r: 1, g: 0.2, b: 0.4), 0.6, .screen)
        base.style = LayerStyle()
        base.style?.colorOverlay = overlay
        if pattern { base.style?.patternOverlay = PatternOverlayEffect(pattern: Pattern(name: "Blue", width: 1, height: 1, rgba8: .init([20, 60, 220, 255]))) }
        (clip.isClippingMask, clip.opacity) = (true, 0.7)
        let document = Document(size: size, layers: [paint("Ground", RGBA(r: 0.8, g: 0.6, b: 0.4)), base, clip])
        let defaults = TestDefaults.make("blending-groups")
        return (EditorSession(document: document, name: "Groups", app: AppModel(swatchDefaults: defaults), viewDefaults: defaults), base.id, clip.id)
    }

    private func color(_ session: EditorSession) -> SIMD4<Float> { Compositor().flatten(session.document).pixel(8, 8) }

    private func settings(_ layer: Layer?) -> [Bool] { layer.map { [$0.blendsClippedLayersAsGroup, $0.blendsInteriorEffectsAsGroup] } ?? [] }

    @Test func mergingAndFlatteningKeepThePicture() throws {
        for groups in Self.groups {
            for command in ["Merge Down", "Merge Visible", "Flatten Image"] {
                let (session, base, clip) = Self.session(groups), before = color(session)
                switch command {
                case "Merge Down": session.mergeDown(base)
                case "Merge Visible": session.mergeVisible()
                default: session.flattenImage()
                }
                #expect(session.document.layers.count == 1 && session.document.layer(clip) == nil, "\(command), \(groups)")
                #expect(settings(session.document.layers.first) == [true, false], "\(command), \(groups)")
                #expect(simd_reduce_max(simd_abs(color(session) - before)) < 1.5 / 255, "\(command), \(groups): \(color(session)), expected \(before)")
                session.undo()
                #expect(settings(session.document.layer(base)) == [groups.0, groups.1] && color(session) == before)
                session.redo()
                #expect(settings(session.document.layers.first) == [true, false])
            }
        }
    }

    private static func session(_ layers: [Layer]) -> EditorSession {
        let defaults = TestDefaults.make("blending-groups")
        return EditorSession(document: Document(size: size, layers: layers), name: "Groups", app: AppModel(swatchDefaults: defaults), viewDefaults: defaults)
    }

    /// The base shows none of its own pixels, so its first clipped layer alone would clip the rest to less than the base covers.
    @Test func mergingTheFirstClippedLayerKeepsTheOthers() throws {
        for fill in [Float(0), 0.4] {
            for opacity in [Float(1), 0.5] {
                var base = Self.paint("Base", .white), first = Self.paint("First", .white), second = Self.paint("Second", RGBA(r: 1, g: 0, b: 0))
                (base.fillOpacity, base.opacity, base.blendsClippedLayersAsGroup) = (fill, opacity, false)
                (first.isClippingMask, first.opacity, second.isClippingMask) = (true, 0.25, true)
                let session = Self.session([.pixels("Ground", format: .rgba8), base, first, second]), before = color(session)
                #expect(abs(before.x - opacity) < 1.5 / 255)
                session.mergeDown(first.id)
                #expect(session.document.layers.map(\.name) == ["Ground", "Base"], "Fill \(fill)")
                #expect(simd_reduce_max(simd_abs(color(session) - before)) < 1.5 / 255, "Fill \(fill): \(color(session)), expected \(before)")
                session.undo()
                #expect(session.document.layers.count == 4 && color(session) == before)
                session.redo()
                #expect(session.document.layers.count == 2)
            }
        }
    }

    /// Two Normal clipped layers merge on their own, and leave the base as it is.
    @Test func mergingClippedLayersKeepsTheirBase() throws {
        for mode in [BlendMode.normal, .multiply] {
            var base = Self.paint("Base", RGBA(r: 0.3, g: 0.55, b: 0.9)), first = Self.paint("First", .white), second = Self.paint("Second", RGBA(r: 1, g: 0, b: 0))
            (base.blendMode, base.fillOpacity, base.blendsClippedLayersAsGroup) = (mode, 0.3, false)
            (first.isClippingMask, first.opacity, second.isClippingMask, second.opacity) = (true, 0.25, true, 0.5)
            let session = Self.session([Self.paint("Ground", RGBA(r: 0.8, g: 0.6, b: 0.4)), base, first, second]), before = color(session)
            session.mergeDown(second.id)
            #expect(session.document.layers.map(\.name) == ["Ground", "Base", "First"])
            #expect(settings(session.document.layer(base.id)) == [false, false] && session.document.layer(base.id)?.fillOpacity == 0.3)
            #expect(simd_reduce_max(simd_abs(color(session) - before)) < 1.5 / 255, "\(mode)")
        }
    }

    /// Merged pixels can't blend with a layer outside the merge, so the command refuses with any of them, whatever is in between.
    @Test func mergingRefusesClippedLayersThatNeedTheBackdrop() throws {
        var invert = Layer(name: "Invert", content: .adjustment(.invert)), multiply = Self.paint("Multiply", RGBA(r: 0.2, g: 0.9, b: 0.6))
        let normal = Self.paint("Normal", RGBA(r: 0.2, g: 0.9, b: 0.6))
        multiply.blendMode = .multiply
        var screened = normal, inside = Layer.group("Inside", children: [multiply]), plain = Layer.group("Plain", children: [normal])
        screened.name = "Screened"
        screened.style = LayerStyle()
        screened.style?.colorOverlay = ColorOverlayEffect()
        screened.style?.colorOverlay?.blendMode = .screen
        (inside.blendMode, plain.blendMode, invert.opacity) = (.passThrough, .passThrough, 0.8)
        for (mode, fill, clip) in [
            (BlendMode.multiply, Float(1), normal), (.linearDodge, 0, normal), (.normal, 0.4, normal), (.normal, 0.4, multiply), (.normal, 0.4, invert),
            (.normal, 0.4, inside), (.normal, 0.4, plain), (.normal, 0, screened)
        ] {
            for place in ["root", "bottom", "Pass Through", "Normal"] {
                var base = Self.paint("Base", RGBA(r: 0.3, g: 0.55, b: 0.9)), clip = clip
                (base.blendMode, base.fillOpacity, base.blendsClippedLayersAsGroup, clip.isClippingMask) = (mode, fill, false, true)
                let ground = Self.paint("Ground", RGBA(r: 0.8, g: 0.6, b: 0.4))
                var group = Layer.group("Group", children: [base, clip])
                group.blendMode = place == "Normal" ? .normal : .passThrough
                let session = Self.session(place == "bottom" ? [base, clip] : place == "root" ? [ground, base, clip] : [ground, group])
                let before = color(session), document = session.document, note = "\(clip.name) on \(mode) at \(fill), \(place)"
                let refuses = place != "bottom"
                #expect((session.availability.mergeDown(for: clip.id) != nil) == refuses, "\(note)")
                session.mergeDown(clip.id)
                #expect((session.document.layer(clip.id) != nil) == refuses, "\(note)")
                #expect(simd_reduce_max(simd_abs(color(session) - before)) < 2 / 255, "\(note): \(color(session)), expected \(before)")
                if refuses {
                    #expect(session.document.allLayers.map(\.id) == document.allLayers.map(\.id) && session.statusMessage?.contains("“Base”") == true && !session.isDirty, "\(note)")
                }
            }
        }
    }

    /// The setting does nothing on a layer that is clipped itself, so two layers clipped to the same base merge as if it were off.
    /// A base inside one of them still counts, also when it is clipped in a list that has nothing below it.
    @Test func mergingClippedLayersIgnoresTheSettingOnThem() {
        for isGroup in [true, false] {
            var lower = Self.paint("Lower", RGBA(r: 1, g: 0, b: 0)), upper = Self.paint("Upper", RGBA(r: 0, g: 0, b: 1))
            (lower.isClippingMask, lower.fillOpacity, lower.blendsClippedLayersAsGroup) = (true, 0.5, isGroup)
            (upper.isClippingMask, upper.opacity) = (true, 0.5)
            let session = Self.session([Self.paint("Black", .black), lower, upper]), before = color(session)
            #expect(session.availability.mergeDown(for: upper.id) == nil, "\(isGroup)")
            session.mergeDown(upper.id)
            #expect(session.document.layers.map(\.name) == ["Black", "Lower"] && session.document.layers.last?.isClippingMask == true, "\(isGroup)")
            #expect(simd_reduce_max(simd_abs(color(session) - before)) < 1.5 / 255, "\(isGroup): \(color(session)), expected \(before)")

            for isClipped in [false, true] {
                var inner = lower
                (inner.id, inner.isClippingMask) = (LayerID(), isClipped)
                var clip = upper, group = Layer.group("Group", children: [])
                clip.id = LayerID()
                group.withChildren { $0 = [inner, clip] }
                (group.blendMode, group.isClippingMask) = (.normal, true)
                let nested = Self.session([Self.paint("Black", .black), lower, group])
                #expect((nested.availability.mergeDown(for: group.id) == nil) == isGroup, "group, \(isGroup), clipped \(isClipped)")
            }
        }
    }

    /// Only empty and hidden layers may lie below the merge and below the groups around it. An artboard's fill counts, and so does
    /// a layer above that shows the Background, which is part of the merge.
    @Test func mergingSeesEveryRunAndEveryBackdrop() throws {
        var base = Self.paint("Base", .white), invert = Layer(name: "Invert", content: .adjustment(.invert)), faded = Self.paint("Faded", .white)
        (base.fillOpacity, base.blendsClippedLayersAsGroup, invert.isClippingMask, faded.opacity) = (0, false, true, 0)
        let black = Self.paint("Black", .black), empty = Layer.pixels("Empty", format: .rgba8), run = [base, invert]
        func board(_ color: RGBA) -> Layer { .artboard("Board", Artboard(rect: IntRect(size: Self.size), background: .color(color)), children: run) }
        let covered = Layer.group("Group", children: run), nested = Layer.group("Outer", children: [covered])
        var isolated = nested
        isolated.blendMode = .normal
        func cutting(_ knockout: LayerKnockout) -> (outer: Layer, inner: LayerID) {
            var inner = covered, outer = Layer.group("Outer", children: [])
            (inner.id, inner.knockout) = (LayerID(), knockout)
            outer.withChildren { $0 = [empty, inner] }
            outer.isClippingMask = true
            return (outer, inner.id)
        }
        let shallow = cutting(.shallow), deep = cutting(.deep)
        var background = base, cut = Self.paint("Cut", .black)
        (background.id, background.fillOpacity, background.locks, cut.fillOpacity, cut.knockout) = (LayerID(), 0.4, .position, 0.4, .deep)
        for (name, layers, id, refuses) in [
            ("a second run", [black, empty] + run, base.id, true), ("black artboard", [board(.black)], invert.id, true),
            ("clear artboard", [board(.clear)], invert.id, false), ("nested groups", [black, nested], invert.id, true),
            ("an isolated group", [black, isolated], invert.id, true), ("a faded layer", [faded] + run, invert.id, false),
            ("an empty layer", [empty] + run, invert.id, false), ("a group of empty layers", [.group("Empty", children: [empty, faded])] + run, invert.id, false),
            ("a group in the merge", [black, empty, covered], covered.id, true), ("nothing below the merge", [black] + run, base.id, false),
            ("a shallow cut in a clipped group", [black, shallow.outer], shallow.inner, true), ("a deep cut in a clipped group", [black, deep.outer], deep.inner, true),
            ("a cut to the merged Background", [background, invert, cut], invert.id, true), ("the Background", [background, invert, faded], invert.id, false)
        ] {
            let session = Self.session(layers), before = color(session)
            #expect((session.availability.mergeDown(for: id) != nil) == refuses, "\(name)")
            session.mergeDown(id)
            #expect(simd_reduce_max(simd_abs(color(session) - before)) < 1.5 / 255, "\(name): \(color(session)), expected \(before)")
            #expect(session.isDirty != refuses, "\(name)")
        }
    }

    /// As deep as a document can be, on the small stack of a worker.
    @Test func deeplyNestedMergesAreChecked() async {
        var base = Self.paint("Base", .white), invert = Layer(name: "Invert", content: .adjustment(.invert))
        (base.fillOpacity, base.blendsClippedLayersAsGroup, invert.isClippingMask) = (0, false, true)
        let layers = [base, invert], black = Self.paint("Black", .black), size = Self.size
        await Task.detached {
            func nested(_ list: [Layer]) -> Layer { (0..<254).reduce(.group("Group", children: list)) { group, _ in .group("Group", children: [group]) } }
            let below = Document(size: size, layers: [black, nested(layers)]), empty = Document(size: size, layers: [nested([]), nested(layers)])
            #expect(below.basesLosingTheirBackdrop(ifMerging: 0...1, besides: invert.id) == [base.id])
            #expect(empty.basesLosingTheirBackdrop(ifMerging: 0...1, besides: invert.id).isEmpty)
            // The base is far down in the merge.
            let whole = Document(size: size, layers: [black, black, nested(layers)])
            #expect(whole.basesLosingTheirBackdrop(ifMerging: 1...2, besides: whole.layers[2].id) == [base.id])
            #expect(Document.separatedBases(in: whole.layers) == [base.id])
        }.value
    }

    @Test func duplicatesKeepTheSettings() throws {
        for groups in Self.groups {
            let (session, base, _) = Self.session(groups)
            session.duplicateLayer(base)
            let copy = try #require(session.document.activeLayer)
            #expect(copy.id != base && settings(copy) == [groups.0, groups.1])
        }
    }

    /// The merged pixels hold the effects. Clipped layers still blend with them as before.
    @Test func rasterizingEffectsResetsOnlyTheirSetting() throws {
        for groups in Self.groups {
            let (session, base, _) = Self.session(groups, pattern: true)
            session.rasterizeLayer(base)
            #expect(session.document.layer(base)?.style == nil && settings(session.document.layer(base)) == [groups.0, false])
            #expect(session.statusMessage != nil, "\(groups)")
            session.undo()
            #expect(settings(session.document.layer(base)) == [groups.0, groups.1] && session.document.layer(base)?.style != nil)
        }
    }

    /// CMYK documents can't hold the settings, which matters only on a layer that they change.
    @Test(arguments: CMYKFormat.allCases)
    func onlyASettingThatShowsKeepsADocumentOutOfCMYK(_ format: CMYKFormat) throws {
        let profile = try CMYKProfile.generic()
        for groups in Self.groups {
            for fill in [Float(1), 0.5] {
                let (session, base, _) = Self.session(groups, .normal)
                var document = session.document
                for id in document.layers.map(\.id) {
                    // The settings decide, not the pixels, which take long to convert.
                    document.updateLayer(id) { $0.content = .pixels(RasterContent(format: .rgba8)) }
                }
                document.updateLayer(base) { ($0.style, $0.fillOpacity) = (nil, fill) }
                func converted() throws -> Document { try document.convertedInks(profile: profile, format: format) }
                if !groups.0 && fill < 1 { #expect(throws: CMYKDocumentError.self, "\(groups), \(fill)") { try converted() } }
                else { #expect(settings(try converted().layer(base)) == [true, false], "\(groups), \(fill)") }
                // Without a clipped layer there is nothing to separate. A hidden one can be shown again.
                document.updateLayer(document.layers[2].id) { $0.isVisible = false }
                if !groups.0 && fill < 1 { #expect(throws: CMYKDocumentError.self, "hidden, \(groups), \(fill)") { try converted() } }
                // Every clipped layer in a run counts for the same base, also in a group.
                let run = Array(document.layers[1...]), several = run + (0..<3).map { _ in Layer(name: "Clip", content: run[1].content) }
                    .map { var layer = $0; layer.isClippingMask = true; return layer }
                let expected: Set<LayerID> = !groups.0 && fill < 1 ? [base] : []
                #expect(Document.separatedBases(in: several) == expected && Document.separatedBases(in: [.group("Group", children: several)]) == expected)
                let clip = document.layers.remove(at: 2)
                #expect(settings(try converted().layer(base)) == [true, false], "alone, \(groups), \(fill)")
                document.updateLayer(base) { ($0.blendsClippedLayersAsGroup, $0.blendsInteriorEffectsAsGroup) = (true, false) }
                document.layers.append(clip)
                document.updateLayer(clip.id) {
                    ($0.isVisible, $0.fillOpacity) = (true, fill)
                    ($0.blendsClippedLayersAsGroup, $0.blendsInteriorEffectsAsGroup) = groups
                }
                #expect(settings(try converted().layer(clip.id)) == [true, false], "clipped, \(groups), \(fill)")
            }
        }
    }
}
