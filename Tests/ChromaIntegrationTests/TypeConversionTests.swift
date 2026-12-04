import AppKit
import ChromaCore
import ChromaIO
@testable import ChromaTools
@testable import ChromaUI
import Testing

/// Type ▸ Create Work Path and Type ▸ Convert to Shape through a real session.
@MainActor @Suite(.serialized) struct TypeConversionTests {
    private let size = IntSize(width: 220, height: 120)
    private nonisolated static let configurations: [(ColorMode, BitDepth)] = ColorMode.allCases
        .filter { $0 != .cmyk }.flatMap { mode in mode.supportedDepths.map { (mode, $0) } }

    private func text(_ string: String = "Rag 8", color: RGBA = RGBA(r: 0.8, g: 0.25, b: 0.1)) -> TextContent {
        var t = TextContent(string: string, fontName: "Georgia-Bold", fontSize: 54, color: color)
        t.origin = CGPoint(x: 20.4, y: 18.7)
        t.transform = CGAffineTransform(rotationAngle: 0.12)
        return t
    }

    private func document(_ text: TextContent, mode: ColorMode = .rgb, depth: BitDepth = .eight) -> (ChromaCore.Document, Layer) {
        var doc = ChromaCore.Document(size: size, background: .white)
        doc.convertColorMode(to: mode, depth: depth)
        let content = text.mappingColors(doc.constrainColor)
        let layer = Layer(name: "Headline", content: .text(content, rendered: TextRenderer.render(
            content, colorSpace: doc.colorSpace, format: doc.pixelFormat)))
        doc.layers.append(doc.constrainedLayer(layer))
        doc.setActiveLayer(layer.id)
        return (doc, layer)
    }

    private func session(_ document: ChromaCore.Document) -> EditorSession {
        let defaults = TestDefaults.make("type-conversion")
        let app = AppModel(swatchDefaults: defaults)
        app.openWindow = nil
        app.preferences = GeneralPreferences(defaults: defaults)
        app.profileLibrary = ProfileLibrary(settings: ColorSettings(defaults: defaults), files: [])
        return EditorSession(document: document, name: "Type", app: app)
    }

    private func textContent(_ layer: Layer?) -> TextContent? {
        if case .text(let t, _)? = layer?.content { t } else { nil }
    }

    /// The largest and the summed difference, the sum as a share of `a`'s.
    private func difference(_ a: PixelBuffer, _ b: PixelBuffer) -> (largest: Float, share: Float) {
        var largest: Float = 0, sum: Float = 0, total: Float = 0
        for (x, y) in zip(a.data, b.data) {
            largest = max(largest, abs(Float(x) - Float(y)))
            sum += abs(Float(x) - Float(y))
            total += abs(Float(x))
        }
        return (largest, sum / max(total, 1))
    }

    private func reason(_ conversion: TypeConversion, _ s: EditorSession) -> String? {
        conversion == .workPath ? s.menuFacts.typeWorkPathReason : s.menuFacts.typeShapeReason
    }

    /// Refused in the menu, by the session's command and by the engine, each with the same words and no history step.
    private func expectRefusal(_ conversion: TypeConversion, _ s: EditorSession, _ expected: String,
                               sourceLocation: SourceLocation = #_sourceLocation) {
        let steps = s.history.entries.count, path = s.document.workPath
        #expect(reason(conversion, s) == expected, sourceLocation: sourceLocation)
        s.statusMessage = nil
        s.convertType(to: conversion)
        #expect(s.statusMessage == expected, sourceLocation: sourceLocation)
        s.statusMessage = nil
        conversion.run(in: s)
        #expect(s.statusMessage == expected, sourceLocation: sourceLocation)
        #expect(s.history.entries.count == steps && s.document.workPath == path, sourceLocation: sourceLocation)
    }

    // MARK: Create Work Path

    @Test(arguments: configurations) func createWorkPathReplacesTheWorkPathAndLeavesTheLayer(mode: ColorMode, depth: BitDepth) throws {
        var (doc, layer) = document(text(), mode: mode, depth: depth)
        let old = VectorPath(name: "Work Path", subpaths: [Subpath(anchors: [PathAnchor(.zero), PathAnchor(CGPoint(x: 9, y: 9))])])
        let saved = VectorPath(name: "Path 1", subpaths: old.subpaths)
        doc.workPath = old
        doc.paths = [saved]
        doc.activePathID = saved.id
        let s = session(doc)
        let pixels = s.document.layer(layer.id)?.raster?.surface.tiles.mapValues(\.version)
        #expect(reason(.workPath, s) == nil)

        s.convertType(to: .workPath)
        let path = try #require(s.document.workPath)
        #expect(path.name == "Work Path" && s.document.activePathID == path.id && s.document.paths == [saved])
        #expect(path.subpaths == (try TextOutline(try #require(textContent(layer)))).outline.subpaths)
        #expect(textContent(s.document.layer(layer.id)) == textContent(s.committedDocument.layer(layer.id)))
        #expect(s.document.layer(layer.id)?.raster?.surface.tiles.mapValues(\.version) == pixels)
        #expect(s.document.activeLayerID == layer.id)
        #expect(s.history.current.name == "Create Work Path" && s.history.currentIndex == 1)

        s.convertType(to: .workPath)
        #expect(s.history.currentIndex == 1 && s.document.workPath == path, "the same letters again change nothing")
        s.undo()
        #expect(s.document.workPath == old && s.document.activePathID == saved.id)
        s.redo()
        #expect(s.document.workPath == path && s.document.activePathID == path.id)
        // With another path active it has something to do.
        s.perform("Select Path") { $0.activePathID = saved.id }
        s.convertType(to: .workPath)
        #expect(s.document.activePathID == s.document.workPath?.id && s.history.current.name == "Create Work Path")
    }

    @Test func aLockedOrHiddenLayerStillGivesAPath() throws {
        for change in [{ $0.locks = .all }, { $0.isVisible = false }] as [(inout Layer) -> Void] {
            var (doc, layer) = document(text())
            doc.updateLayer(layer.id, change)
            let s = session(doc)
            s.convertType(to: .workPath)
            #expect(s.document.workPath?.isEmpty == false && s.history.currentIndex == 1)
        }
    }

    // MARK: Convert to Shape

    /// Everything about the layer but its content.
    private func expectKept(_ after: Layer, _ before: Layer) {
        #expect(after.id == before.id && after.name == before.name && after.isVisible == before.isVisible)
        #expect(after.opacity == before.opacity && after.fillOpacity == before.fillOpacity && after.blendMode == before.blendMode)
        #expect(after.locks == before.locks && after.isClippingMask == before.isClippingMask && after.style == before.style)
        #expect(after.mask?.revision == before.mask?.revision && after.mask?.isLinked == before.mask?.isLinked)
        #expect(after.mask?.origin == before.mask?.origin && after.mask?.isEnabled == before.mask?.isEnabled)
        #expect(after.vectorMask == before.vectorMask && after.vectorMask?.isLinked == before.vectorMask?.isLinked)
    }

    @Test func convertToShapeKeepsTheLayerAndItsLook() throws {
        var (doc, layer) = document(text())
        doc.updateLayer(layer.id) { l in
            l.opacity = 0.8
            l.fillOpacity = 0.7
            l.blendMode = .multiply
            l.locks = [.position, .transparency]
            l.isClippingMask = true
            l.mask = LayerMask(size: size, fill: 200)
            l.mask?.isLinked = false
            let corners = [CGPoint(x: 0, y: 0), CGPoint(x: 150, y: 10), CGPoint(x: 170, y: 120), CGPoint(x: 5, y: 110)]
            l.vectorMask = VectorMask(path: VectorPath(name: "Clip", subpaths: [Subpath(anchors: corners.map { PathAnchor($0) }, isClosed: true)]),
                                      isLinked: false)
            var style = LayerStyle()
            style.dropShadow = DropShadowEffect()
            l.style = style
        }
        let type = try #require(doc.layer(layer.id))
        let base = Layer.pixels("Base", buffer: PixelBuffer(width: 200, height: 110, fill: RGBA(r: 0.6, g: 0.8, b: 0.9)))
        doc.layers = [doc.layers[0], Layer(name: "Group", content: .group(GroupContent(children: [base, type, .pixels("Top")])))]
        doc.setActiveLayer(layer.id)
        let s = session(doc)
        let before = s.compositeImage()

        s.convertType(to: .shape)
        let after = try #require(s.document.layer(layer.id))
        guard case .shape(let shape, let raster) = after.content else { Issue.record("Expected a shape"); return }
        #expect(shape.kind.isCubicPath && shape.fill == text().color && shape.stroke == nil)
        #expect(raster.surface.format == .rgba8)
        expectKept(after, type)
        #expect(s.document.allLayers.map(\.id) == doc.allLayers.map(\.id))
        #expect(s.document.activeLayerID == layer.id && s.document.selectedLayerIDs == [layer.id])
        #expect(s.document.workPath == nil && s.document.activePathID == nil)
        #expect(s.history.current.name == "Convert to Shape" && s.history.currentIndex == 1)
        let changed = difference(before, s.compositeImage())
        #expect(changed.largest < 0.3 && changed.share < 0.004, "\(changed)")

        // The type commands have nothing left to do, and the shape takes a shape's edits.
        expectRefusal(.shape, s, "Select one text layer.")
        expectRefusal(.workPath, s, "Select one text layer.")
        s.undo()
        let restored = try #require(s.document.layer(layer.id))
        #expect(textContent(restored) == textContent(type))
        expectKept(restored, type)
        #expect(difference(before, s.compositeImage()).largest == 0)
        s.redo()
        guard case .shape(let again, _)? = s.document.layer(layer.id)?.content else { Issue.record("Expected a shape"); return }
        #expect(again == shape)
    }

    @Test(arguments: configurations) func convertToShapeKeepsTheColor(mode: ColorMode, depth: BitDepth) throws {
        for alpha in [Float(1), 0.5] {
            let (doc, layer) = document(text(color: RGBA(r: 0.83, g: 0.27, b: 0.11, a: alpha)), mode: mode, depth: depth)
            let s = session(doc)
            #expect(reason(.shape, s) == nil)
            let type = try #require(textContent(s.document.layer(layer.id))), drawn = try #require(s.document.layer(layer.id)?.raster)
            s.convertType(to: .shape)
            guard case .shape(let shape, let raster)? = s.document.layer(layer.id)?.content else { Issue.record("Expected a shape"); return }
            #expect(shape.fill == type.color && raster.surface.format == drawn.surface.format)
            let bounds = try #require(drawn.contentBounds())
            // Wherever a letter covers the whole pixel, both hold the same stored color.
            var compared = 0
            let full = drawn.read(documentRect: bounds).data.enumerated().filter { $0.offset % 4 == 3 }.map { Float($0.element) }.max() ?? 0
            for y in bounds.minY..<bounds.maxY {
                for x in bounds.minX..<bounds.maxX {
                    let p = IntPoint(x: x, y: y), a = drawn.pixel(atDocument: p), b = raster.pixel(atDocument: p)
                    guard a.w >= full, b.w >= full else { continue }
                    compared += 1
                    #expect(a == b, "\(p)")
                    if a != b { return }
                }
            }
            #expect(compared > 1000, "\(compared)")
        }
    }

    @Test func styledLettersOfOneColorBecomeOneShape() throws {
        let content = text("Small BIG").applyingCharacterStyle(.init(fontName: "HelveticaNeue", fontSize: 30, isUnderlined: true, baselineShift: 5),
                                                              to: NSRange(location: 0, length: 5))
        let (doc, layer) = document(content)
        let s = session(doc)
        s.convertType(to: .shape)
        guard case .shape(let shape, _)? = s.document.layer(layer.id)?.content, case .cubicPath(let outline) = shape.kind else {
            Issue.record("Expected a shape"); return
        }
        #expect(outline == (try TextOutline(content)).outline)
        #expect(s.history.currentIndex == 1)
    }

    /// Without antialiasing a filled outline covers every pixel it touches, so the shape smooths its edges instead.
    @Test func hardEdgedTypeKeepsItsWeight() throws {
        var content = text("Weight of small type")
        content.fontSize = 12
        content.antialiased = false
        let (doc, layer) = document(content)
        func area(_ raster: RasterContent?) -> Float {
            guard let raster, let bounds = raster.contentBounds() else { return 0 }
            return raster.read(documentRect: bounds).data.enumerated().reduce(0) { $0 + ($1.offset % 4 == 3 ? Float($1.element) : 0) }
        }
        let s = session(doc)
        let before = area(s.document.layer(layer.id)?.raster)
        s.convertType(to: .shape)
        guard case .shape(var shape, let raster)? = s.document.layer(layer.id)?.content else { Issue.record("Expected a shape"); return }
        let after = area(raster)
        #expect(abs(after - before) < before * 0.2, "\(before) → \(after)")
        shape.antialiased = false
        let hard = area(ShapeRenderer.render(shape, colorSpace: doc.colorSpace, format: .rgba8))
        #expect(hard > before * 1.5, "\(before) → \(hard)")
    }

    // MARK: Refusals

    @Test func refusesWhatHasNoOutlineWithTheReason() throws {
        func check(_ content: TextContent, _ expected: String, _ conversions: [TypeConversion] = TypeConversion.allCases) {
            let s = session(document(content).0)
            for conversion in conversions { expectRefusal(conversion, s, expected) }
        }
        check(text("  \n"), "The text layer has no visible letters.")
        check(text("Hi 👍"), "“👍” has no outline to convert.")
        var missing = text()
        missing.fontName = "NoSuchFont-Bold"
        check(missing, "“NoSuchFont-Bold” isn't installed, so its letters have no outlines.")
        check(text(String(repeating: "&@%\n", count: 2500)), "The text has too many letters to convert. Split it into smaller text layers.")
        check(text("Two").applyingCharacterStyle(.init(color: .black), to: NSRange(location: 0, length: 1)),
              "The letters have different colors, and a shape has one fill.", [.shape])
    }

    @Test func differentColorsStillGiveAPath() {
        let (doc, _) = document(text("Two").applyingCharacterStyle(.init(color: .black), to: NSRange(location: 0, length: 1)))
        let s = session(doc)
        #expect(reason(.workPath, s) == nil && reason(.shape, s) != nil)
        s.convertType(to: .workPath)
        #expect(s.document.workPath?.subpaths.count == 4, "T, w and o with its hole")
    }

    @Test func refusesOtherLayersLocksAndModes() throws {
        var (doc, layer) = document(text())
        var s = session(doc)
        s.selectLayer(doc.layers[0].id)
        for conversion in TypeConversion.allCases { expectRefusal(conversion, s, "Select one text layer.") }
        s.modifyWithoutHistory { $0.setActiveLayer(layer.id); $0.selectedLayerIDs = [layer.id, doc.layers[0].id] }
        for conversion in TypeConversion.allCases { expectRefusal(conversion, s, "Select one text layer.") }

        doc.updateLayer(layer.id) { $0.locks = [.pixels] }
        s = session(doc)
        expectRefusal(.shape, s, "“Headline” is locked.")
        #expect(reason(.workPath, s) == nil)

        doc.updateLayer(layer.id) { $0.locks = []; $0.isVisible = false }
        s = session(doc)
        s.convertType(to: .shape)
        #expect(s.document.layer(layer.id)?.kind == .shape && s.document.layer(layer.id)?.isVisible == false)

        for format in [CMYKFormat.cmyk8, .cmyk16] {
            let ink = session(ChromaCore.Document(size: size, inkFormat: format, profile: try .generic(), background: .paper(format)))
            expectRefusal(.shape, ink, "Shape layers are unavailable in native CMYK.")
            expectRefusal(.workPath, ink, "Select one text layer.")
        }
    }

    /// The menu follows the letters and colors as they are committed.
    @Test func theMenuFollowsEdits() {
        let (doc, layer) = document(text())
        let s = session(doc)
        func set(_ content: TextContent) {
            s.perform("Edit") { d in
                d.updateLayer(layer.id) { $0.content = .text(content, rendered: TextRenderer.render(content, colorSpace: doc.colorSpace, format: .rgba8)) }
            }
        }
        #expect(reason(.shape, s) == nil)
        set(text("👍"))
        #expect(reason(.shape, s) == "“👍” has no outline to convert.")
        s.undo()
        #expect(reason(.shape, s) == nil)
        set(text().applyingCharacterStyle(.init(color: .black), to: NSRange(location: 0, length: 1)))
        #expect(reason(.shape, s) == "The letters have different colors, and a shape has one fill.", "the same letters in two colors")
        s.undo()
        #expect(reason(.shape, s) == nil)
        s.perform("Lock") { $0.updateLayer(layer.id) { $0.locks = [.pixels] } }
        #expect(reason(.shape, s) == "“Headline” is locked." && reason(.workPath, s) == nil)
    }

    // MARK: While typing

    private func typing(_ string: String) throws -> (EditorSession, TypeEditingInterleavingTests.TypeHarness, LayerID) {
        _ = NSApplication.shared
        let s = session(ChromaCore.Document(size: size, background: .white))
        s.options.vector.autoFontSize = false
        s.options.vector.fontSize = 40
        s.selectTool(.text)
        let harness = TypeEditingInterleavingTests.TypeHarness(s)
        harness.click(CGPoint(x: 20, y: 70))
        harness.type(string)
        return (s, harness, try #require(s.textEditingLayerID))
    }

    @Test(arguments: TypeConversion.allCases) func anOpenEditIsCommittedFirst(_ conversion: TypeConversion) throws {
        let (s, harness, id) = try typing("Hello")
        #expect(reason(conversion, s) == nil, "offered from the first letter on")
        let base = s.history.currentIndex
        s.convertType(to: conversion)
        harness.sync()
        #expect(s.textEditingLayerID == nil && harness.editor == nil)
        #expect(s.history.currentIndex == base + 2, "the typing and the command are a step each")
        s.undo()
        #expect(textContent(s.document.layer(id))?.string == "Hello" && s.document.workPath == nil)
        s.redo()
        #expect(conversion == .shape ? s.document.layer(id)?.kind == .shape : s.document.workPath?.isEmpty == false)
    }

    @Test(arguments: TypeConversion.allCases) func anEditThatCantConvertIsKept(_ conversion: TypeConversion) throws {
        let (s, harness, id) = try typing("Hi👍")
        s.convertType(to: conversion)
        harness.sync()
        #expect(s.statusMessage == "“👍” has no outline to convert.")
        #expect(textContent(s.committedDocument.layer(id))?.string == "Hi👍" && s.document.workPath == nil)
        // An edit left empty takes its layer with it.
        let (empty, other, gone) = try typing("")
        empty.convertType(to: conversion)
        other.sync()
        #expect(empty.document.layer(gone) == nil && empty.statusMessage == "Select one text layer.")
        #expect(empty.history.currentIndex == 0)
    }

    // MARK: Files

    @Test(arguments: [(ColorMode.rgb, BitDepth.eight), (.rgb, .sixteen), (.rgb, .thirtyTwo), (.grayscale, .eight), (.lab, .sixteen)])
    func aConvertedLayerSurvivesSaving(mode: ColorMode, depth: BitDepth) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("type-conversion-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var (doc, layer) = document(text(), mode: mode, depth: depth)
        doc.updateLayer(layer.id) { $0.opacity = 0.5; $0.mask = LayerMask(size: size, fill: 255); if depth == .sixteen { $0.mask?.promoteTo16Bit() } }
        let s = session(doc)
        s.convertType(to: .workPath)
        s.convertType(to: .shape)
        let saved = try #require(s.document.layer(layer.id)), raster = try #require(saved.raster)
        guard case .shape(let shape, _) = saved.content else { Issue.record("Expected a shape"); return }
        func pixels(_ raster: RasterContent?) -> [Float] {
            let bounds = IntRect(x: 0, y: 0, width: size.width, height: size.height)
            return raster?.read(documentRect: bounds).data.map { Float($0) } ?? []
        }

        let native = folder.appendingPathComponent("type.chroma")
        try DocumentIO.writeNative(s.document, to: native)
        let opened = try DocumentIO.read(from: native)
        guard case .shape(let read, let drawn)? = opened.layer(layer.id)?.content else { Issue.record("Expected a shape"); return }
        #expect(read == shape && pixels(drawn) == pixels(raster))
        #expect(opened.workPath == s.document.workPath && opened.layer(layer.id)?.opacity == 0.5)

        guard depth != .thirtyTwo else { return }
        let psd = folder.appendingPathComponent("type.psd")
        try DocumentIO.writePSD(s.document, flattened: s.compositeImage(), to: psd)
        let other = try DocumentIO.read(from: psd)
        let back = try #require(other.allLayers.first { $0.name == "Headline" })
        #expect(back.mask != nil && abs(back.opacity - 0.5) < 0.01)
        let a = pixels(back.raster), b = pixels(raster)
        #expect(a.count == b.count && zip(a, b).allSatisfy { abs($0 - $1) <= 1.01 / 255 })
        // PSD stores path points in fixed point, as fractions of the canvas.
        let points = zip(try #require(other.workPath).subpaths.flatMap(\.anchors), try #require(s.document.workPath).subpaths.flatMap(\.anchors))
        #expect(points.allSatisfy { $0.point.distance(to: $1.point) < 1e-4 && $0.outHandle.distance(to: $1.outHandle) < 1e-4 })
    }

    // MARK: Size

    @Test func severalThousandLettersConvertPromptly() throws {
        // Close to the 65,536 anchors a shape holds, at about 18 a letter.
        let words = "the quick brown fox jumps over the lazy dog and runs on until the page is full "
        var content = TextContent(string: String(repeating: words, count: 50), fontName: "Helvetica", fontSize: 16, color: .black)
        content.origin = CGPoint(x: 10, y: 10)
        content.boxSize = CGSize(width: 1180, height: 1180)
        var doc = ChromaCore.Document(size: IntSize(width: 1200, height: 1200), background: .white)
        let layer = Layer(name: "Page", content: .text(content, rendered: TextRenderer.render(content, colorSpace: doc.colorSpace, format: .rgba8)))
        doc.layers.append(layer)
        doc.setActiveLayer(layer.id)
        let clock = ContinuousClock()
        var letters: TypeConversion.Letters?
        let reading = clock.measure { letters = TypeConversion.Letters(content) }
        let s = session(doc)
        #expect(reason(.shape, s) == nil && letters != nil)
        let path = clock.measure { s.convertType(to: .workPath) }
        let shape = clock.measure { s.convertType(to: .shape) }
        let anchors = s.document.workPath?.subpaths.reduce(0) { $0 + $1.anchors.count } ?? 0
        print("\(content.string.filter { $0 != " " }.count) letters, \(anchors) anchors: menu \(reading), path \(path), shape \(shape)")
        #expect(s.document.layer(layer.id)?.kind == .shape && anchors > 50_000)
        #expect(path < .seconds(10) && shape < .seconds(10), "\(path) \(shape)")
    }
}
