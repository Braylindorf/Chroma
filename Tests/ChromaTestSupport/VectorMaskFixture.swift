import AppKit
import ChromaCore
import ChromaTools
@testable import ChromaUI
import Testing

/// Documents and controls for the vector mask tests. Everything a person does goes through a menu item, a button or a
/// click, and what they see is read from accessibility, the session's message and the rendered canvas.
@MainActor
struct VectorMaskFixture {
    static let size = IntSize(width: 64, height: 48)
    /// The path most tests mask with covers x 8…40, y 8…40 and has a hole at x 20…30, y 20…30.
    static let inside = IntPoint(x: 12, y: 12), hole = IntPoint(x: 25, y: 25), outside = IntPoint(x: 52, y: 12)
    static let locked = "Unlock pixels and transparency to edit its vector mask."

    struct Mode: CustomTestStringConvertible, Sendable {
        var mode: ColorMode
        var depth: BitDepth
        var testDescription: String { "\(mode) \(depth)" }
        static let all = ColorMode.allCases.flatMap { mode in mode.supportedDepths.map { Mode(mode: mode, depth: $0) } }
        var ink: CMYKFormat? { mode == .cmyk ? (depth == .sixteen ? .cmyk16 : .cmyk8) : nil }
    }

    static func contour(_ rect: CGRect, reversed: Bool = false, closed: Bool = true) -> Subpath {
        let points = [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
                      CGPoint(x: rect.maxX, y: rect.maxY), CGPoint(x: rect.minX, y: rect.maxY)]
        return Subpath(anchors: (reversed ? points.reversed() : points).map { PathAnchor($0) }, isClosed: closed)
    }

    static func ring(_ name: String = "Ring") -> VectorPath {
        VectorPath(name: name, subpaths: [contour(CGRect(x: 8, y: 8, width: 32, height: 32)),
                                          contour(CGRect(x: 20, y: 20, width: 10, height: 10), reversed: true)])
    }

    static func pixels(_ name: String, _ mode: Mode = Mode(mode: .rgb, depth: .eight)) -> Layer {
        if let ink = mode.ink {
            var raster = CMYKRaster(format: ink)
            raster.fill(IntRect(size: size), with: .black(ink))
            return Layer(name: name, content: .inks(raster))
        }
        return .pixels(name, buffer: PixelBuffer(width: size.width, height: size.height, fill: .black), at: .zero)
    }

    /// A document in `mode` with these layers (in RGB, converted as a person converts them) and the ring as its path.
    static func document(_ mode: Mode = Mode(mode: .rgb, depth: .eight), _ layers: [Layer], path: VectorPath? = ring()) throws
        -> ChromaCore.Document {
        var d: ChromaCore.Document
        if let ink = mode.ink {
            d = ChromaCore.Document(size: size, inkFormat: ink, profile: try .generic())
            d.layers = layers
        } else {
            d = ChromaCore.Document(size: size, layers: layers)
            if mode.mode != .rgb || mode.depth != .eight { d.convertColorMode(to: mode.mode, depth: mode.depth) }
        }
        if let path { d.editPath(path) }
        d.setActiveLayer(d.layers.last?.id)
        return d
    }

    static func session(_ document: ChromaCore.Document) -> EditorSession {
        let defaults = TestDefaults.make("vector-mask")
        let app = AppModel(swatchDefaults: defaults)
        app.openWindow = nil
        app.preferences = GeneralPreferences(defaults: defaults)
        app.profileLibrary = ProfileLibrary(settings: ColorSettings(defaults: defaults), files: [])
        return EditorSession(document: document, name: "Vector mask", app: app)
    }

    static func session(_ layers: [Layer], path: VectorPath? = ring()) throws -> EditorSession {
        session(try document(layers, path: path))
    }
    static func document(_ layers: [Layer], path: VectorPath? = ring()) throws -> ChromaCore.Document {
        try document(Mode(mode: .rgb, depth: .eight), layers, path: path)
    }

    static func vectorMask(_ path: VectorPath = ring()) throws -> VectorMask { try #require(VectorMask(path: path)) }

    /// The composite at document pixels, as the canvas shows it.
    static func canvas(_ s: EditorSession) throws -> PixelBuffer {
        let preview = try s.compositor.displayPreview(s.document, maxDimension: max(size.width, size.height)).pixels
        try #require(preview.size == size)
        return preview
    }
    static func alpha(_ s: EditorSession, _ p: IntPoint) throws -> Float { try canvas(s).pixel(p.x, p.y).w }

    // MARK: The layer row's context menu

    static func menu(_ s: EditorSession, _ id: LayerID) throws -> NSMenu {
        LayerMenus.layer(try #require(s.layerRows.row(id)), session: s, rename: {})
    }
    static func item(_ title: String, _ s: EditorSession, _ id: LayerID, _ location: SourceLocation = #_sourceLocation) throws -> NSMenuItem {
        let items = try menu(s, id).items
        return try #require(items.first { $0.title == title }, "\(title) in \(items.map(\.title))", sourceLocation: location)
    }
    /// Runs the item whether or not the menu would let the person choose it.
    static func run(_ item: NSMenuItem) { _ = (item.target as? NSObject)?.perform(item.action, with: item) }
    static func choose(_ title: String, _ s: EditorSession, _ id: LayerID, _ location: SourceLocation = #_sourceLocation) throws {
        let found = try item(title, s, id, location)
        #expect(found.isEnabled && found.toolTip == nil, "\(title): \(found.toolTip ?? "disabled")", sourceLocation: location)
        run(found)
    }
    /// The item is disabled with `reason`, and running it anyway shows the same reason and records nothing.
    static func expectRefused(_ title: String, _ s: EditorSession, _ id: LayerID, _ reason: String,
                              _ location: SourceLocation = #_sourceLocation) throws {
        let found = try item(title, s, id, location), steps = s.history.entries.count, before = DocPrint(s.document)
        let mask = s.document.layer(id)?.vectorMask
        #expect(!found.isEnabled && found.toolTip == reason, "\(title): \(found.toolTip ?? "no reason")", sourceLocation: location)
        s.statusMessage = nil
        run(found)
        #expect(s.statusMessage == reason, "\(title)", sourceLocation: location)
        #expect(s.history.entries.count == steps && DocPrint(s.document) == before && s.document.layer(id)?.vectorMask == mask,
                "\(title)", sourceLocation: location)
    }
}
