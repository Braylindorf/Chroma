import ChromaCore
import ChromaIO
import ChromaRender
import ChromaTools
import Foundation
import Testing

/// Trim reads the CPU composite. It has to keep what the Metal compositor shows around a group that holds a knockout.
@Suite struct TrimKnockoutTests {
    enum Group: String, CaseIterable, Sendable {
        case plain, effects, effectsOff, normal, pattern, effectsInside, transparentAbove, zeroFillAbove, emptyAbove, hiddenAbove, above

        var hasEffects: Bool { [.effects, .effectsOff, .effectsInside].contains(self) }
        var hasLayerAbove: Bool { rawValue.hasSuffix("Above") || self == .above }
    }

    private static let size = IntSize(width: 3, height: 2)

    private static func paint(_ name: String, _ color: RGBA, _ format: PixelFormat, width: Int = 3) -> Layer {
        .pixels(name, buffer: PixelBuffer(width: width, height: 2, fill: color), format: format)
    }

    /// A white canvas under a group whose left column cuts to the Background, and there is none.
    private static func document(_ kind: Group, _ format: PixelFormat) -> Document {
        var cut = paint("Cut", .black, format, width: 1)
        (cut.fillOpacity, cut.knockout) = (0, .deep)
        var group = Layer.group("Group", children: [cut])
        if kind.hasLayerAbove { group = .group("Group", children: [cut, Layer(name: "Invert", content: .adjustment(.invert))]) }
        group.isClippingMask = !kind.hasLayerAbove
        if kind == .normal { group.blendMode = .normal }
        if kind.hasEffects || kind == .pattern {
            var style = LayerStyle()
            if kind == .pattern {
                style.patternOverlay = PatternOverlayEffect(pattern: Pattern(name: "Blue", width: 1, height: 1, rgba8: Data([20, 60, 220, 255])))
            } else { style.colorOverlay = ColorOverlayEffect() }
            style.isEnabled = kind != .effectsOff
            group.style = style
        }
        if kind == .effectsInside {
            group.isClippingMask = false
            group = .group("Outer", children: [group])
            group.isClippingMask = true
        }
        var layers = [paint("Base", .white, format), group]
        if kind.hasLayerAbove {
            var above = kind == .emptyAbove ? Layer.pixels("Above", format: format) : paint("Above", .white, format)
            above.isClippingMask = true
            if kind == .transparentAbove { above.opacity = 0 }
            if kind == .zeroFillAbove { above.fillOpacity = 0 }
            above.isVisible = kind != .hiddenAbove
            layers.append(above)
        }
        return Document(size: size, pixelFormat: format, layers: layers)
    }

    private func expectSameCoverage(_ document: Document, _ name: String) throws -> [Float] {
        let shown = try Compositor().samplePrecise(document, in: document.bounds).colors.map(\.w), composite = CPUComposite(document)
        let reference = (0..<document.size.area).map { composite.pixel(at: IntPoint(x: $0 % document.size.width, y: $0 / document.size.width)).w }
        #expect(zip(shown, reference).allSatisfy { abs($0 - $1) < 1 / 250 }, "\(name): \(reference) for \(shown)")
        return shown
    }

    @Test(arguments: Group.allCases, [PixelFormat.rgba8, .rgba16u, .rgba32f])
    func trimKeepsWhatTheCompositorShows(kind: Group, format: PixelFormat) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let document = Self.document(kind, format), native = folder.appending(path: "Group.chroma"), psd = folder.appending(path: "Group.psd")
        try DocumentIO.writeNative(document, to: native)
        try DocumentIO.writePSD(document, flattened: PixelBuffer(size: Self.size), to: psd)
        for (name, document) in [("made", document), ("native", try DocumentIO.read(from: native)), ("PSD", try DocumentIO.read(from: psd))] {
            let shown = try expectSameCoverage(document, name)
            // A hidden clipped layer doesn't isolate the group, so the cut reaches through the canvas.
            #expect(shown == (kind == .hiddenAbove ? [0, 1, 1, 0, 1, 1] : [1, 1, 1, 1, 1, 1]), "\(name): \(shown)")
            #expect(ImageOps.trim(document).size == IntSize(width: kind == .hiddenAbove ? 2 : 3, height: 2), "\(name)")
        }
    }

    /// Without a knockout, a group with effects still keeps its adjustments and blend modes to itself.
    @Test(arguments: [PixelFormat.rgba8, .rgba16u, .rgba32f], [Float(1), 0.5])
    func aGroupWithEffectsLeavesTheLayersBelowAlone(format: PixelFormat, fill: Float) throws {
        var overlay = ColorOverlayEffect(), style = LayerStyle()
        overlay.opacity = 0
        style.colorOverlay = overlay
        var invert = Layer(name: "Invert", content: .adjustment(.invert))
        var mask = LayerMask(size: Self.size, fill: 0)
        for y in 0..<Self.size.height { mask.buffer[0, y] = 255 }
        invert.mask = mask
        var multiply = Self.paint("Multiply", RGBA(r: 0.5, g: 0.5, b: 0.5, a: 0.5), format, width: 1)
        multiply.blendMode = .multiply
        for (name, child) in [("adjustment", invert), ("blend mode", multiply)] {
            var group = Layer.group("Group", children: [child])
            (group.style, group.fillOpacity) = (style, fill)
            let base = Self.paint("Base", .white, format)
            for layers in [[base, group], [group]] {
                let document = Document(size: Self.size, pixelFormat: format, layers: layers)
                _ = try expectSameCoverage(document, name)
                let shown = try Compositor().samplePrecise(document, in: document.bounds).colors, composite = CPUComposite(document)
                for x in 0..<3 {
                    let color = composite.pixel(at: IntPoint(x: x, y: 0))
                    #expect((0..<4).allSatisfy { abs(color[$0] - shown[x][$0]) < 1 / 250 }, "\(name) at \(x): \(color) for \(shown[x])")
                }
            }
            let covered = Document(size: Self.size, pixelFormat: format, layers: [base, group])
            // The adjustment has nothing of its own to change, so the canvas is one color and Trim by color finds no edge.
            #expect(ImageOps.trim(covered).size == Self.size, "\(name)")
            if child.kind == .adjustment { #expect(ImageOps.trim(covered, transparent: false).size == Self.size) }
        }
    }
}
