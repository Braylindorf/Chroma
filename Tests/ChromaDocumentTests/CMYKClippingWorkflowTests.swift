import AppKit
import ChromaCore
@testable import ChromaTestSupport
import SwiftUI
@testable import ChromaUI
import Testing

@MainActor @Suite(.serialized) struct CMYKClippingWorkflowTests {
    @Test(arguments: CMYKFormat.allCases)
    func mergesAndFlattenRetainClippedAppearance(format: CMYKFormat) throws {
        let maximum = format.maximum
        let size = IntSize(width: 2, height: 1)
        var doc = Document(size: size, inkFormat: format, profile: try .generic())
        let defaults = TestDefaults.make("ink-clip-merge")
        let app = AppModel(swatchDefaults: defaults)
        app.preferences = GeneralPreferences(defaults: defaults)
        let left = IntRect(x: 0, y: 0, width: 1, height: 1)
        let right = IntPoint(x: 1, y: 0)
        func ink(_ name: String, _ sample: CMYKSample, _ rect: IntRect, clip: Bool = false) -> Layer {
            var raster = CMYKRaster(format: format)
            raster.fill(rect, with: sample)
            var l = Layer(name: name, content: .inks(raster))
            l.isClippingMask = clip
            return l
        }
        let b = ink("Base", .init(ink: .zero, alpha: maximum / 3), left)
        let c = ink("Clip", .black(format), doc.bounds, clip: true)
        let t = ink("Second clip", .init(ink: [maximum, 0, 0, 0], alpha: maximum / 3), doc.bounds, clip: true)
        var hidden = ink("Hidden base", .paper(format), doc.bounds)
        hidden.isVisible = false
        let aboveHidden = ink("Hidden base clip", .black(format), doc.bounds, clip: true)
        doc.layers = [b, c, t, hidden, aboveHidden]
        doc.setActiveLayer(t.id)
        let expected = doc.mergedInks(at: .zero).quantized(to: format)
        #expect(expected.alpha == maximum / 3)
        #expect(doc.mergedInks(at: right).alpha == 0)

        let copied = try #require(try doc.copyingInks(merged: true, removing: false, maskTarget: false))
        #expect(copied.0.sample(at: .zero) == expected)
        #expect(copied.0.sample(at: right) == .clear)
        let session = EditorSession(document: doc, name: "Clipped inks", app: app, viewDefaults: defaults)
        session.mergeDown()
        #expect(session.document.layers.count == 4)
        #expect(session.document.layer(c.id)?.isClippingMask == true)
        #expect(session.document.mergedInks(at: .zero).quantized(to: format) == expected)
        #expect(session.document.mergedInks(at: right).alpha == 0)
        session.mergeDown()
        #expect(session.document.layers.count == 3)
        #expect(session.document.mergedInks(at: .zero).quantized(to: format) == expected)
        #expect(session.document.mergedInks(at: right).alpha == 0)
        session.undo()
        session.undo()
        session.mergeVisible()
        #expect(session.document.layers.map(\.id) == [b.id, hidden.id, aboveHidden.id])
        #expect(session.document.layer(aboveHidden.id)?.isClippingMask == true)
        #expect(session.document.mergedInks(at: .zero).quantized(to: format) == expected)
        #expect(session.document.mergedInks(at: right).alpha == 0)
        session.undo()
        session.flattenImage()
        #expect(session.document.layers.count == 1)
        #expect(session.document.mergedInks(at: right).quantized(to: format) == .paper(format))
        let flat = session.document.mergedInks(at: .zero)
        #expect(flat.alpha == 1)
        let original = doc.mergedInks(at: .zero)
        for channel in 0..<4 {
            #expect(abs(Double(flat.ink[channel] - original.ink[channel])) <= 0.501 / Double(maximum))
        }
    }

    @Test(arguments: CMYKFormat.allCases)
    func editingClippingBasesMatchesRGB(format: CMYKFormat) throws {
        let rgb = try clippingSession(inkFormat: nil)
        let ink = try clippingSession(inkFormat: format)
        for s in [rgb, ink] {
            let layers = s.document.layers
            let base = layers[1].id
            s.selectLayer(base)
            s.moveLayer(base, by: 1)
            expectStack(s, ["Lower", "Clip", "Base", "Second clip"], [false, true, false, true])

            s.arrangeActiveLayer(.front)
            expectStack(s, ["Lower", "Clip", "Second clip", "Base"], [false, true, true, false])

            s.moveLayer(base, toParent: nil, index: 1)
            expectStack(s, ["Lower", "Base", "Clip", "Second clip"], [false, false, true, true])

            s.duplicateLayer(base)
            expectStack(s, ["Lower", "Base", "Base copy", "Clip", "Second clip"], [false, false, false, true, true])
            s.deleteLayers([try #require(s.document.activeLayerID), base])
            expectStack(s, ["Lower", "Clip", "Second clip"], [false, true, true])
            s.deleteLayers([layers[0].id])
            expectStack(s, ["Clip", "Second clip"], [true, true])
        }
    }

    enum ClipMergeCase: CaseIterable {
        case twoClips, multiplyAbove, multiplyBelow, adjustmentAbove, baseWithClipsAbove, layerOntoClip
    }

    private nonisolated static let mergeModes = [ColorMode.rgb, .grayscale, .lab, .cmyk].flatMap { mode in
        mode.supportedDepths.map { (mode, $0) }
    }

    @Test(arguments: mergeModes, ClipMergeCase.allCases)
    func mergeDownClippingBoundaries(modeAndDepth: (ColorMode, BitDepth), example: ClipMergeCase) throws {
        let (mode, depth) = modeAndDepth
        let size = IntSize(width: 4, height: 1)
        let format = mode.pixelFormat(for: depth)
        var doc: ChromaCore.Document
        if mode == .cmyk {
            doc = Document(size: size, inkFormat: depth == .eight ? .cmyk8 : .cmyk16, profile: try .generic())
        } else {
            doc = Document(size: size, pixelFormat: format)
            doc.colorMode = mode
            if mode == .grayscale && depth != .thirtyTwo { doc.colorProfile = .genericGray() }
        }
        let inkFormat = doc.inkFormat

        func paint(_ name: String, _ columns: Range<Int>, white: Bool, clipped: Bool = false) -> Layer {
            let rect = IntRect(x: columns.lowerBound, y: 0, width: columns.count, height: 1)
            var layer: Layer
            if let inkFormat {
                var raster = CMYKRaster(format: inkFormat)
                raster.fill(rect, with: white ? .paper(inkFormat) : .black(inkFormat))
                layer = Layer(name: name, content: .inks(raster))
            } else {
                layer = .pixels(name, format: format)
                layer.withPixels { $0.surface.fill(premultiplied: (white ? RGBA.white : .black).premultiplied, in: rect) }
            }
            layer.isClippingMask = clipped
            return layer
        }

        // The base is opaque at x=0, half revealed at x=1, and masked out at x=2.
        // The lower layer covers x=2 and x=3, where neither clip should show.
        let lower = paint("Lower", 2..<4, white: false)
        var base = paint("Base", 0..<3, white: false)
        var mask = LayerMask(size: size, fill: 0)
        mask.buffer[0, 0] = 255
        mask.buffer[1, 0] = 128
        mask.touch()
        base.mask = mask
        var first = paint("First clip", 0..<1, white: true, clipped: true)
        var second = paint("Second clip", 1..<4, white: true, clipped: true)
        second.opacity = 0.5
        var hidden = paint("Hidden clip", 0..<4, white: false, clipped: true)
        hidden.isVisible = false
        hidden.locks = [.pixels]
        let top = paint("Top", 3..<4, white: true)

        let active: LayerID
        let target: LayerID
        let expected: [Layer]
        switch example {
        case .twoClips:
            doc.layers = [lower, base, first, second]
            active = second.id
            target = first.id
            expected = [lower, base, first]
        case .multiplyAbove, .multiplyBelow, .adjustmentAbove:
            switch example {
            case .multiplyAbove: second.blendMode = .multiply
            case .multiplyBelow: first.blendMode = .multiply
            default: second.content = .adjustment(.invert)
            }
            var above = paint("Clip above the pair", 0..<1, white: true, clipped: true)
            above.opacity = 0.25
            doc.layers = [lower, base, first, second, hidden, above]
            if inkFormat != nil {
                // The native stack supports Normal ink layers and has no adjustment layers.
                #expect(throws: CMYKDocumentError.self) { try doc.validateInkStack() }
                return
            }
            active = second.id
            target = base.id
            expected = [lower, base, hidden]
        case .baseWithClipsAbove:
            doc.layers = [lower, base, first, hidden, second]
            active = base.id
            target = lower.id
            expected = [lower, hidden]
        case .layerOntoClip:
            doc.layers = [lower, base, first, second, top]
            active = top.id
            target = base.id
            expected = [lower, base]
        }
        doc.setActiveLayer(active)
        let defaults = TestDefaults.make("clip-merge-boundaries")
        let session = EditorSession(document: doc, name: "Merge Down", app: AppModel(swatchDefaults: defaults),
                                    viewDefaults: defaults)
        let history = session.history.currentIndex
        let original = try composite(session)
        #expect(session.availability.mergeDown == nil)
        session.mergeDown()
        #expect(session.history.currentIndex == history + 1)
        #expect(session.document.activeLayerID == target)
        expectStack(session, expected.map(\.name), expected.map(\.isClippingMask))
        #expect(session.document.layers.map(\.id) == expected.map(\.id))
        #expect(session.document.layers.map(\.isVisible) == expected.map(\.isVisible))
        #expect(session.document.layer(target)?.blendMode == .normal)
        #expect(session.document.layer(target)?.mask == nil)
        if example == .baseWithClipsAbove {
            #expect(session.document.layer(hidden.id)?.locks == [.pixels])
            session.mergeDown(hidden.id)
            #expect(session.history.currentIndex == history + 1)
        }
        let tolerance: Float = switch depth {
        case .eight: 1.0 / 255
        case .sixteen: 1.0 / 65_535
        default: 0.000001
        }
        let merged = try composite(session)
        try #require(original.count == size.width && merged.count == original.count)
        for (x, (before, after)) in zip(original, merged).enumerated() {
            #expect((0..<4).allSatisfy { abs(before[$0] - after[$0]) <= tolerance },
                    "Composite at x=\(x) changed from \(before) to \(after)")
        }
        session.undo()
        #expect(session.document.activeLayerID == active)
        expectStack(session, doc.layers.map(\.name), doc.layers.map(\.isClippingMask))
        #expect(session.document.layers.map(\.id) == doc.layers.map(\.id))
        #expect(session.document.layers.map(\.isVisible) == doc.layers.map(\.isVisible))
        #expect(session.document.layers.map(\.blendMode) == doc.layers.map(\.blendMode))
        #expect(session.document.layers.map(\.kind) == doc.layers.map(\.kind))
        #expect(session.document.layer(base.id)?.mask?.identity == mask.identity)
        #expect(try composite(session) == original)
        session.redo()
        #expect(session.document.layers.map(\.id) == expected.map(\.id))
        #expect(try composite(session) == merged)
        if example == .twoClips {
            session.setMaskEnabled(base.id, false)
            let revealed = try composite(session)
            #expect(abs(revealed[2].x - original[2].x) > 0.4)
        }
    }

    @Test func mergeDownRefusesHiddenClippingBaseAndBakesStyledClips() throws {
        let size = IntSize(width: 4, height: 4)
        let defaults = TestDefaults.make("clip-merge-hidden-base")
        func solid(_ name: String, _ color: RGBA, clipped: Bool = false) -> Layer {
            var layer = Layer.pixels(name, format: .rgba8)
            layer.withPixels { $0.surface.fill(premultiplied: color.premultiplied, in: IntRect(size: size)) }
            layer.isClippingMask = clipped
            return layer
        }

        // Hidden base + two visible clips where the upper clip is Multiply must refuse instead of wiping clips.
        var hiddenBase = solid("Base", .white)
        hiddenBase.isVisible = false
        let clip1 = solid("Clip 1", RGBA(r: 0.8, g: 0.2, b: 0.2), clipped: true)
        var clip2 = solid("Clip 2", RGBA(r: 0.2, g: 0.8, b: 0.2), clipped: true)
        clip2.blendMode = .multiply
        var doc = Document(size: size, layers: [hiddenBase, clip1, clip2])
        doc.setActiveLayer(clip2.id)
        let session = EditorSession(document: doc, name: "Hidden base", app: AppModel(swatchDefaults: defaults),
                                    viewDefaults: defaults)
        #expect(session.availability.mergeDown != nil)
        session.mergeDown()
        #expect(session.document.layers.count == 3)
        #expect(session.document.layer(clip1.id)?.isClippingMask == true)
        #expect(session.document.layer(clip1.id)?.raster?.pixel(atDocument: .zero).w == 1)

        // Hidden base + visible clip + unclipped layer above must also refuse instead of wiping the clip.
        let top = solid("Top", RGBA(r: 0.2, g: 0.2, b: 0.9), clipped: false)
        var doc2 = Document(size: size, layers: [hiddenBase, clip1, top])
        doc2.setActiveLayer(top.id)
        let session2 = EditorSession(document: doc2, name: "Hidden base below top",
                                     app: AppModel(swatchDefaults: defaults), viewDefaults: defaults)
        #expect(session2.availability.mergeDown != nil)
        session2.mergeDown()
        #expect(session2.document.layers.count == 3)
        #expect(session2.document.layer(clip1.id)?.raster?.pixel(atDocument: .zero).w == 1)

        // Two Normal clips where one carries a Multiply Drop Shadow must bake with the base so the shadow keeps its blend.
        let visibleBase = solid("Base", .white)
        var styledClip = Layer.pixels("Styled clip", format: .rgba8)
        styledClip.withPixels { $0.surface.fill(premultiplied: RGBA(r: 0.8, g: 0.2, b: 0.2).premultiplied,
                                                in: IntRect(x: 0, y: 0, width: 2, height: 2)) }
        styledClip.isClippingMask = true
        var style = LayerStyle()
        var shadow = DropShadowEffect()
        shadow.isEnabled = true
        shadow.blendMode = .multiply
        shadow.color = RGBA(r: 0, g: 0, b: 1)
        shadow.opacity = 1
        shadow.distance = 1
        shadow.angle = -45
        shadow.size = 0
        style.dropShadow = shadow
        styledClip.style = style
        let normalClip = solid("Normal clip", RGBA(r: 0.2, g: 0.8, b: 0.2, a: 0.5), clipped: true)
        var doc3 = Document(size: size, layers: [visibleBase, styledClip, normalClip])
        doc3.setActiveLayer(normalClip.id)
        let session3 = EditorSession(document: doc3, name: "Styled clip", app: AppModel(swatchDefaults: defaults),
                                     viewDefaults: defaults)
        let before = try session3.compositor.samplePrecise(session3.document, in: doc3.bounds).colors
        session3.mergeDown()
        let after = try session3.compositor.samplePrecise(session3.document, in: doc3.bounds).colors
        #expect(session3.document.layers.count == 1)
        for (b, a) in zip(before, after) {
            #expect((0..<4).allSatisfy { abs(b[$0] - a[$0]) <= 1.0 / 255 })
        }
    }

    private func composite(_ session: EditorSession) throws -> [SIMD4<Float>] {
        let doc = session.document
        if doc.inkFormat != nil {
            return (0..<doc.size.width).map { x in
                // This fixture paints only the K plate, so compare its associated ink and alpha.
                let sample = doc.mergedInks(at: IntPoint(x: x, y: 0))
                return SIMD4(sample.ink.w, 0, 0, sample.alpha)
            }
        }
        return try session.compositor.samplePrecise(doc, in: doc.bounds).colors
    }

    private func clippingSession(inkFormat: CMYKFormat?) throws -> EditorSession {
        let size = IntSize(width: 2, height: 1)
        let defaults = TestDefaults.make("clip-stack-editing")
        let app = AppModel(swatchDefaults: defaults)
        app.preferences = GeneralPreferences(defaults: defaults)
        var doc = Document(size: size)
        if let inkFormat {
            doc = Document(size: size, inkFormat: inkFormat, profile: try .generic())
        }
        doc.layers = ["Lower", "Base", "Clip", "Second clip"].enumerated().map { index, name in
            var layer = inkFormat.map { Layer(name: name, content: .inks(CMYKRaster(format: $0))) }
                ?? Layer.pixels(name)
            layer.isClippingMask = index >= 2
            return layer
        }
        doc.setActiveLayer(doc.layers.last?.id)
        return EditorSession(document: doc, name: "Layer clipping", app: app, viewDefaults: defaults)
    }

    private func expectStack(_ s: EditorSession, _ names: [String], _ flags: [Bool],
                             sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(s.document.layers.map(\.name) == names, sourceLocation: sourceLocation)
        #expect(s.document.layers.map(\.isClippingMask) == flags, sourceLocation: sourceLocation)
    }
}

extension CMYKClippingWorkflowTests {
    @Test(arguments: [ColorScheme.light, .dark])
    func optionClickClipsBetweenHostedLayerRows(scheme: ColorScheme) throws {
        _ = NSApplication.shared
        let format = CMYKFormat.cmyk8
        var doc = Document(size: IntSize(width: 4, height: 4), inkFormat: format, profile: try .generic())
        let base = Layer(name: "Ink base", content: .inks(CMYKRaster(format: format)))
        let top = Layer(name: "Ink top", content: .inks(CMYKRaster(format: format)))
        doc.layers = [base, top]
        doc.setActiveLayer(base.id)
        let defaults = TestDefaults.make("ink-clip-panel")
        let app = AppModel(swatchDefaults: defaults)
        app.preferences = GeneralPreferences(defaults: defaults)
        let s = EditorSession(document: doc, name: "Clipped inks", app: app, viewDefaults: defaults)

        let list = LayersListController(session: s)
        let view = list.makeView()
        let window = NSWindow(contentRect: NSRect(x: -4000, y: 0, width: 322, height: 420), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        window.contentView = view
        view.frame = NSRect(x: 0, y: 0, width: 322, height: 420)
        view.layoutSubtreeIfNeeded()
        defer {
            list.detach()
            window.close()
        }

        let table = view.table
        #expect(table.accessibilityLabel() == "Layers")
        let upper = table.rect(ofRow: 0)
        let edge = table.convert(NSPoint(x: upper.midX, y: upper.maxY - 1), to: nil)
        let history = s.history.currentIndex
        for (offset, expected) in [true, false].enumerated() {
            for event in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let click = try #require(NSEvent.mouseEvent(with: event, location: edge, modifierFlags: .option,
                                                            timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                            eventNumber: 0, clickCount: 1, pressure: 1))
                if event == .leftMouseDown { table.mouseDown(with: click) }
                else { table.mouseUp(with: click) }
            }
            #expect(s.document.layer(top.id)?.isClippingMask == expected)
            #expect(s.document.activeLayerID == base.id)
            #expect(s.history.currentIndex == history + offset + 1)
        }
    }
}
