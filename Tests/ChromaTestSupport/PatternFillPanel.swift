import ChromaCore
import ChromaRender
@testable import ChromaUI
import simd
import SwiftUI
import Testing

/// Pattern Fill layers in the panels a person uses for Gradient Fill layers.
extension GradientFillPanel {
    /// Colors, grays, see-through and empty pixels, in a tile no power of two wide.
    static let cells = ChromaCore.Pattern(name: "Cells", width: 5, height: 3, rgba8: Data([
        255, 0, 0, 255, 0, 64, 255, 255, 40, 200, 90, 255, 0, 0, 0, 255, 255, 255, 255, 255,
        9, 200, 130, 128, 250, 240, 10, 255, 128, 128, 128, 255, 30, 10, 200, 255, 7, 8, 9, 0,
        90, 90, 90, 255, 200, 30, 220, 255, 10, 20, 30, 255, 180, 170, 160, 255, 255, 120, 0, 200]))
    static let stairs = ChromaCore.Pattern(name: "Stairs", width: 3, height: 2, rgba8: Data([
        0, 0, 0, 255, 255, 255, 255, 255, 20, 60, 30, 255, 240, 255, 250, 255, 0, 10, 0, 255, 255, 240, 200, 255]))
    static let bars = ChromaCore.Pattern(name: "Bars", width: 2, height: 1, rgba8: Data([255, 0, 0, 255, 0, 0, 255, 255]))
    /// Values between two 8-bit codes.
    static let words = ChromaCore.Pattern(name: "Words", size: IntSize(width: 2, height: 2), words: [
        SIMD4(1000, 30000, 65000, 65535), SIMD4(12345, 12345, 12345, 65535), SIMD4(60001, 4001, 77, 40000), SIMD4(65535, 0, 32768, 65535)])
    static let floats = ChromaCore.Pattern(name: "Floats", size: IntSize(width: 2, height: 1), floatPixels: [
        SIMD4(1.75, 0.123_456, 0.5, 1), SIMD4(0.1, 0.2, 0.05, 0.4)])

    /// A document that already holds the fill, shown by Properties.
    convenience init(_ fill: PatternFill, _ mode: ColorMode = .rgb, _ depth: BitDepth = .eight, editorOnly: Bool = false, hasKeyboard: Bool = false,
                     change: (inout Layer) -> Void = { _ in }) throws {
        var d = Document(size: IntSize(width: 60, height: 40), background: .white), layer = Layer(name: "Pattern", content: .patternFill(fill))
        change(&layer)
        d.layers.append(layer)
        d.setActiveLayer(layer.id)
        if mode != .rgb || depth != .eight { d.convertColorMode(to: mode, depth: depth) }
        self.init(d, editorOnly: editorOnly, hasKeyboard: hasKeyboard)
        // Without an editor there is nothing to wait for.
        let editor = NSHostingMenu(rootView: PropertiesEditors.content(for: layer).environment(session).environment(app).environment(prefs))
        editor.update()
        let shown = !editor.items.isEmpty && properties.wait { self.properties.field("Scale") != nil }
        if !shown { close() }
        try #require(shown, "Properties shows no settings for a Pattern Fill layer")
    }

    var patterns: PatternPresetStore { app.patternStore! }
    var patternFill: PatternFill? { if case .patternFill(let f)? = session.document.activeLayer?.content { f } else { nil } }
    var shownPattern: String? { menu("Pattern")?.value }

    /// Properties' pattern menu, built from the same views without showing it.
    func patternMenu() -> NSMenu? {
        guard let layer = session.document.activeLayer else { return nil }
        let root = NSHostingMenu(rootView: PropertiesEditors.content(for: layer).environment(session).environment(app).environment(prefs))
        root.update()
        return root.items.compactMap(\.submenu).first { m in m.update(); return m.indexOfItem(withTitle: "Cells") >= 0 }
    }
    func choosePattern(_ name: String) -> Bool {
        guard menu("Pattern")?.isEnabled == true, let menu = patternMenu(), let item = menu.item(withTitle: name), item.isEnabled else { return false }
        menu.performActionForItem(at: menu.index(of: item))
        for _ in 0..<3 { properties.settle() }
        return true
    }

    /// An item of the footer's fill menu.
    func footerItem(_ title: String) -> NSMenuItem? {
        let root = NSHostingMenu(rootView: LayersPanel().environment(session).environment(app))
        root.update()
        return root.items.compactMap(\.submenu).first { m in m.update(); return m.indexOfItem(withTitle: "Solid Color") >= 0 }?.item(withTitle: title)
    }

    /// The widest difference in any channel.
    static func gap(_ a: SIMD4<Float>, _ b: SIMD4<Float>) -> Float { simd_reduce_max(simd_abs(a - b)) }

    /// The canvas is the engine's own sampling of the layer's settings over the white below it.
    func expectCanvasShowsTheFill(_ note: Comment = "", sourceLocation: SourceLocation = #_sourceLocation) throws {
        let fill = try #require(patternFill, sourceLocation: sourceLocation), d = session.document
        let sampler = fill.sampler(), canvas = try canvas()
        // A byte of rounding, and what the two processors make of a fraction.
        let tolerance: Float = d.bitDepth == .eight || d.bitDepth == .one ? 0.5 / 255 + 0.0005 : 0.0005
        var worst: Float = 0
        for y in 0..<d.size.height {
            for x in 0..<d.size.width {
                let source = sampler.pixel(at: IntPoint(x: x, y: y))
                var expected = source + SIMD4(repeating: 1 - source.w)
                if d.colorMode == .bitmap {
                    // Two cells meeting at half gray can fall either way.
                    if abs(expected.x - 0.5) < 0.001 { continue }
                    expected = d.constrainColor(RGBA(premultiplied: expected)).premultiplied
                }
                worst = max(worst, Self.gap(expected, canvas[y * d.size.width + x]))
            }
        }
        #expect(worst <= tolerance, "\(note) \(d.colorMode) \(d.bitDepth): \(worst)", sourceLocation: sourceLocation)
    }
}
