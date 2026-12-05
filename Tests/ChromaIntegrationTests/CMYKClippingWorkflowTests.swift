import AppKit
import ChromaCore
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
        #expect(session.document.layers.count == 2)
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
        case twoClips, baseWithClipsAbove, layerOntoClip
    }

    @Test(arguments: [PixelFormat.rgba8, .rgba16u, .rgba32f], ClipMergeCase.allCases)
    func mergeDownClippingBoundaries(rgbFormat: PixelFormat, example: ClipMergeCase) throws {
        let rgb = try clippingSession(inkFormat: nil, rgbFormat: rgbFormat)
        let ink = try clippingSession(inkFormat: .cmyk16)
        // Nil is transparent. The base is opaque on the left, and the lower layer on the right.
        let recipes: [[Bool?]] = [[nil, false], [false, nil], [true, true],
                                 example == .layerOntoClip ? [nil, false] : [true, true]]
        for s in [rgb, ink] {
            s.perform("Fill test layers") { doc in
                for (index, recipe) in recipes.enumerated() {
                    if let format = doc.inkFormat {
                        doc.layers[index].withInks { raster in
                            for (x, black) in recipe.enumerated() {
                                if let black {
                                    raster.fill(IntRect(x: x, y: 0, width: 1, height: 1),
                                                with: black ? .black(format) : .paper(format))
                                }
                            }
                        }
                    } else {
                        var pixels = PixelBuffer(size: doc.size)
                        for (x, black) in recipe.enumerated() {
                            if let black { pixels.setPixel(x, 0, black ? SIMD4(0, 0, 0, 1) : SIMD4(repeating: 1)) }
                        }
                        doc.layers[index].content = .pixels(doc.makeRaster(pixels))
                    }
                }
                doc.layers[3].isClippingMask = example != .layerOntoClip
            }
            s.mergeDown(s.document.layers[example == .baseWithClipsAbove ? 1 : 3].id)
        }

        switch example {
        case .twoClips:
            expectStack(rgb, ["Lower", "Base", "Clip"], [false, false, false])
            expectStack(ink, ["Lower", "Base", "Clip"], [false, false, true])
            #expect(rgb.compositor.flatten(rgb.document).pixel(0, 0).x > 0.99)
            #expect(ink.document.mergedInks(at: .zero).straight.w == 1)
        case .baseWithClipsAbove:
            expectStack(rgb, ["Lower", "Clip", "Second clip"], [false, true, true])
            expectStack(ink, ["Lower"], [false])
            #expect(rgb.compositor.flatten(rgb.document).pixel(1, 0).x < 0.01)
            #expect(ink.document.mergedInks(at: IntPoint(x: 1, y: 0)).straight.w == 0)
        case .layerOntoClip:
            expectStack(rgb, ["Lower", "Base", "Clip"], [false, false, false])
            expectStack(ink, ["Lower", "Base"], [false, false])
            #expect(rgb.compositor.flatten(rgb.document).pixel(0, 0).x > 0.99)
            #expect(ink.document.mergedInks(at: .zero).straight.w == 1)
        }
    }

    private func clippingSession(inkFormat: CMYKFormat?, rgbFormat: PixelFormat = .rgba8) throws -> EditorSession {
        let size = IntSize(width: 2, height: 1)
        let defaults = TestDefaults.make("clip-stack-editing")
        let app = AppModel(swatchDefaults: defaults)
        app.preferences = GeneralPreferences(defaults: defaults)
        var doc = Document(size: size, pixelFormat: rgbFormat)
        if let inkFormat {
            doc = Document(size: size, inkFormat: inkFormat, profile: try .generic())
        }
        doc.layers = ["Lower", "Base", "Clip", "Second clip"].enumerated().map { index, name in
            var layer = inkFormat.map { Layer(name: name, content: .inks(CMYKRaster(format: $0))) }
                ?? Layer.pixels(name, format: rgbFormat)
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
