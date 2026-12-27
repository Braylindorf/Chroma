import AppKit
import ChromaCore
@testable import ChromaTestSupport
@testable import ChromaUI
import SwiftUI
import Testing

/// A Gradient Fill layer's row: a small drawing of the fill, made again only when what it shows changes.
@MainActor @Suite(.serialized) struct GradientFillRowTests {
    private static let red = GradientFillPanel.red, blue = GradientFillPanel.blue

    private func session(_ mode: ColorMode = .rgb, _ depth: BitDepth = .eight, size: IntSize = IntSize(width: 60, height: 40)) -> (EditorSession, LayerID) {
        var d = GradientFillPanel.document(mode, depth, size: size)
        var layer = Layer(name: "Gradient", content: .gradientFill(GradientFill(gradient: .twoColor(mode == .bitmap ? .white : Self.red, Self.blue)).mappingColors(d.constrainInterfaceColor)))
        layer.mask = LayerMask(size: size)
        d.layers.append(layer)
        d.setActiveLayer(layer.id)
        let app = AppModel(swatchDefaults: TestDefaults.make("gradient-fill-row"))
        app.openWindow = nil
        return (EditorSession(document: d, name: "Row", app: app, viewDefaults: TestDefaults.make("gradient-fill-row-view")), layer.id)
    }

    /// The row's picture, as the panel draws it off the main thread.
    private func picture(_ s: EditorSession, _ id: LayerID) async throws -> CGImage {
        let row = try #require(s.layerRows.row(id)), key = try #require(row.thumbnails.layer, "the row has no picture of the fill")
        return try #require(await ThumbnailRenderer.render(layer: row.layer, key: key, colorSpace: row.colorSpace))
    }
    private func color(_ image: CGImage, _ x: Double, _ y: Double) throws -> NSColor {
        let rep = NSBitmapImageRep(cgImage: image)
        return try #require(rep.colorAt(x: min(Int(x * Double(image.width)), image.width - 1), y: min(Int(y * Double(image.height)), image.height - 1))?.usingColorSpace(.sRGB))
    }

    @Test(arguments: GradientFillPanel.modes) func thePictureIsTheFill(_ m: (ColorMode, BitDepth)) async throws {
        let (s, id) = session(m.0, m.1)
        guard case .gradientFill(let fill)? = s.document.layer(id)?.content else { return }
        let image = try await picture(s, id)
        #expect(max(image.width, image.height) == LayerThumbnail.pixelSide && image.width > image.height, "the canvas's shape")
        // What the canvas shows of the same spot.
        let canvas = try s.compositor.displayPreview(s.document, maxDimension: 60).pixels
        let shown = try #require(canvas.makeCGImage(colorSpace: s.document.presentationColorSpace))
        for y in [0.02, 0.3, 0.98] {
            let a = try color(image, 0.5, y), b = try color(shown, 0.5, y)
            for (x, y) in [(a.redComponent, b.redComponent), (a.greenComponent, b.greenComponent), (a.blueComponent, b.blueComponent)] {
                #expect(abs(x - y) < 0.05, "\(m) \(a) \(b)")
            }
        }
        #expect(fill.gradient.stops.count == 2)
    }

    @Test func transparentStopsAndOtherCanvasesShowToo() async throws {
        let (s, id) = session(size: IntSize(width: 20, height: 50))
        s.perform("Fill") { d in
            d.updateLayer(id) { $0.content = .gradientFill(GradientFill(gradient: .twoColor(Self.red, Self.red.withAlpha(0)), style: .radial)) }
        }
        let image = try await picture(s, id)
        #expect(image.width < image.height)
        #expect(try color(image, 0.5, 0.5).alphaComponent > 0.9 && color(image, 0.5, 0.01).alphaComponent < 0.1)
    }

    /// Painting, the mask, visibility and names keep the picture. The settings, the canvas and the profile change it.
    @Test func thePictureChangesOnlyWithWhatItShows() async throws {
        let (s, id) = session()
        let key = { s.layerRows.row(id)?.thumbnails.layer }
        let first = try #require(key(), "the row has no picture of the fill")
        let below = s.document.layers[0].id
        let paint = RasterContent(buffer: PixelBuffer(width: 60, height: 40, fill: .black), format: s.document.pixelFormat)
        s.perform("Paint") { d in d.updateLayer(below) { $0.content = .pixels(paint) } }
        #expect(key() == first, "painting on another layer")
        s.perform("Mask") { d in d.updateLayer(id) { $0.mask = LayerMask(size: IntSize(width: 10, height: 10), fill: 0) } }
        #expect(key() == first, "editing its mask")
        s.setVisibility(id, false)
        s.perform("Rename") { d in d.updateLayer(id) { $0.name = "Sky"; $0.opacity = 0.5 } }
        #expect(key() == first, "its visibility, name and opacity")

        var seen: Set<ThumbnailKey> = [first]
        func changes(_ name: String, _ edit: @escaping (inout ChromaCore.Document) -> Void) {
            s.perform(name, edit)
            guard let k = key() else { Issue.record("\(name): no picture"); return }
            #expect(seen.insert(k).inserted, "\(name) is drawn")
        }
        func fill(_ name: String, _ edit: @escaping (inout GradientFill) -> Void) {
            changes(name) { d in
                d.updateLayer(id) { l in
                    guard case .gradientFill(var f) = l.content else { return }
                    edit(&f)
                    l.content = .gradientFill(f)
                }
            }
        }
        fill("the style") { $0.style = .diamond }
        fill("the angle") { $0.angle = 12 }
        fill("the scale") { $0.scale = 0.5 }
        fill("Reverse") { $0.reverse = true }
        fill("the position") { $0.offset.x = 0.2 }
        fill("a stop") { $0.gradient.stops[0].color = .white }
        changes("the canvas size") { $0.size = IntSize(width: 60, height: 60) }
        changes("the profile") { $0.colorProfile = .displayP3 }
        s.undo()
        #expect(key().map(seen.contains) == true, "an undone picture is one it had")
    }

    @Test(arguments: [ColorScheme.light, .dark]) func theRowShowsIt(_ scheme: ColorScheme) async throws {
        let (s, id) = session()
        let panel = HostedPanel(LayersPanel().environment(s).environment(s.app).environment(\.colorScheme, scheme), size: CGSize(width: 322, height: 420), hasKeyboard: true)
        defer { panel.close() }
        panel.window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        let box = try #require(await thumbnail(id, in: panel))
        func at(_ y: CGFloat) throws -> NSColor {
            let host = panel.host, rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            let pixels = CGFloat(rep.pixelsWide) / host.bounds.width
            // The canvas is 60 × 40, so its picture is two thirds of the box high.
            let p = NSPoint(x: box.midX, y: host.bounds.height - box.midY - box.height / 3 + box.height * 2 / 3 * y)
            return try #require(rep.colorAt(x: Int(p.x * pixels), y: Int(p.y * pixels))?.usingColorSpace(.sRGB))
        }
        #expect(try await eventually(step: { panel.settle(); panel.window.displayIfNeeded() }) {
            let bottom = try at(0.9), top = try at(0.1)
            return bottom.redComponent > bottom.blueComponent + 0.3 && top.blueComponent > top.redComponent + 0.3
        },
                "red at the bottom, blue at the top: \(String(describing: try? at(0.9))) \(String(describing: try? at(0.1)))")
    }

    /// Double-clicking the picture opens what a Solid Color layer's opens.
    @Test func aDoubleClickDoesWhatItDoesForASolidColor() async throws {
        let (s, id) = session()
        s.addSolidColorLayer(.black)
        let solid = try #require(s.document.activeLayerID)
        let tiles = Layer(name: "Pattern", content: .patternFill(PatternFill(pattern: GradientFillPanel.cells)))
        s.perform("Pattern") { $0.layers.append(tiles) }
        let panel = HostedPanel(LayersPanel().environment(s).environment(s.app), size: CGSize(width: 322, height: 420), hasKeyboard: true)
        defer { panel.close() }
        for layer in [solid, id, tiles.id] {
            let box = try #require(await thumbnail(layer, in: panel))
            for n in 1...2 {
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    let event = try #require(NSEvent.mouseEvent(with: type, location: NSPoint(x: box.midX, y: box.midY), modifierFlags: [],
                                                                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.window.windowNumber,
                                                                context: nil, eventNumber: 0, clickCount: n, pressure: 1))
                    panel.window.sendEvent(event)
                }
            }
            panel.settle()
            #expect(s.activeDialog == .layerStyle(layer) && s.document.activeLayerID == layer)
            s.activeDialog = nil
        }
    }

    /// The row's thumbnail in its window, once the table shows the row.
    private func thumbnail(_ id: LayerID, in panel: HostedPanel) async -> NSRect? {
        func find(_ view: NSView) -> LayerRowCell? {
            if let cell = view as? LayerRowCell, cell.id == id { return cell }
            for v in view.subviews { if let cell = find(v) { return cell } }
            return nil
        }
        var box: NSRect?
        _ = await eventually(step: { panel.settle(); panel.window.displayIfNeeded() }) {
            guard let cell = find(panel.host), cell.window != nil else { return false }
            let y = cell.bounds.midY, columns = (0..<Int(cell.bounds.width)).filter { cell.part(at: CGPoint(x: Double($0) + 0.5, y: y)) == .thumbnail }
            guard let first = columns.first, let last = columns.last, last - first < 40 else { return false }
            let side = CGFloat(last - first + 1)
            box = cell.convert(NSRect(x: CGFloat(first), y: y - side / 2, width: side, height: side), to: nil)
            return true
        }
        return box
    }
}
