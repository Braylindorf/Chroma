import ChromaCore
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Foundation
import Testing

/// How long a turn or a flip of whole layers keeps the main thread, by the commands that run it.
@MainActor @Suite(.serialized) struct LayerTurnBenchmark {
    private nonisolated static let sizes = ProcessInfo.processInfo.environment["CHROMA_BENCH_TURN"]?
        .split(separator: ",").compactMap { Int($0) } ?? []

    /// 24 megapixels with no two tiles alike, so none is shared as a uniform one.
    private func layer(_ index: Int, _ size: IntSize, _ format: PixelFormat, masked: Bool) -> Layer {
        var raster = RasterContent(format: format)
        for coord in TiledSurface.tileCoords(covering: IntRect(size: size)) {
            let area = TiledSurface.tileRect(coord).intersection(IntRect(size: size))
            var pixels = PixelBuffer(size: area.size)
            for y in 0..<area.height {
                for x in 0..<area.width {
                    let v = Float((x &* 31 &+ y &* 17 &+ coord.x &* 7 &+ coord.y &* 13 &+ index) & 255) / 255
                    pixels.setPixel(x, y, SIMD4(v, 1 - v, v * 0.5, 1))
                }
            }
            raster.surface.write(pixels, at: area.origin)
        }
        var layer = Layer(name: "Photo \(index)", content: .pixels(raster))
        if masked {
            var mask = GrayBuffer(size: size)
            mask.data.withUnsafeMutableBufferPointer { data in for i in data.indices { data[i] = UInt8(truncatingIfNeeded: i &* 7) } }
            var linked = LayerMask(size: size)
            linked.buffer = mask
            layer.mask = linked
        }
        return layer
    }

    /// The same picture as native plates, some of them partly transparent.
    private func inks(_ size: IntSize, _ format: CMYKFormat) -> Layer {
        var raster = CMYKRaster(format: format)
        let scale = Int(format.maximum) / 255
        raster.edit(IntRect(size: size)) { point, _ in
            func code(_ n: Int) -> UInt16 { UInt16((n & 255) * scale) }
            let n = point.x &* 31 &+ point.y &* 17 &+ (point.x >> 8) &* 7
            return CMYKSample(ink: SIMD4(code(n), code(n &* 3), code(n &* 5), code(n &* 7)), alpha: point.x & 7 == 0 ? code(n) : format.maximum)
        }
        return Layer(name: "Inks", content: .inks(raster))
    }

    private func session(_ layers: [Layer], _ size: IntSize, _ format: PixelFormat, selection: Selection? = nil) -> EditorSession {
        let defaults = TestDefaults.make("layer-turn"), app = AppModel(swatchDefaults: defaults)
        app.openWindow = nil
        var document = Document(size: size, pixelFormat: format, layers: layers)
        document.setActiveLayer(layers[0].id)
        document.selectedLayerIDs = Set(layers.map(\.id))
        document.selection = selection
        let session = EditorSession(document: document, name: "Turn", app: app, viewDefaults: defaults)
        session.viewport = Viewport(zoom: 0.2)
        return session
    }

    private func session(_ layer: Layer, _ size: IntSize, _ format: CMYKFormat, selection: Selection) throws -> EditorSession {
        let defaults = TestDefaults.make("layer-turn"), app = AppModel(swatchDefaults: defaults)
        app.openWindow = nil
        var document = Document(size: size, inkFormat: format, profile: try .generic())
        document.layers = [layer]
        document.setActiveLayer(layer.id)
        document.selection = selection
        let session = EditorSession(document: document, name: "Turn", app: app, viewDefaults: defaults)
        session.viewport = Viewport(zoom: 0.2)
        return session
    }

    private func measure(_ key: String, commands wanted: Set<String>? = nil, _ make: () throws -> EditorSession) rethrows {
        let commands: [(String, @MainActor (EditorSession) -> Void)] = [
            ("turn90", { $0.turnActiveLayer(.clockwise90) }),
            ("turn180", { $0.turnActiveLayer(.half) }),
            ("flipH", { $0.flipActiveLayer(horizontal: true) }),
            ("flipV", { $0.flipActiveLayer(horizontal: false) }),
            // −100% in the width or height of an open box, then Return.
            ("boxFlipH", { flip($0, .width) }),
            ("boxFlipV", { flip($0, .height) }),
        ]
        for (name, command) in commands where wanted?.contains(name) ?? true {
            let s = try make()
            var times: [Double] = []
            for _ in 0..<7 {
                let step = s.history.currentIndex
                times.append(Bench.time { command(s) })
                #expect(s.history.currentIndex == step + 1, "\(key) \(name): \(s.statusMessage ?? "no step")")
                s.undo()
            }
            Bench.reportFrames("\(key)_\(name)", Array(times.dropFirst()))
        }
    }

    private func flip(_ s: EditorSession, _ field: TransformField) {
        s.options.selection.linksTransformSize = false
        s.beginLayerTransform()
        guard let box = SelectionTools.transformReadout(s)?.box else { return }
        SelectionTools.enterTransformNumber(-100, for: field, box: box, in: s)
        _ = s.activeTool.keyDown(.return, modifiers: [], s)
    }

    @Test(.enabled(if: !sizes.isEmpty), arguments: sizes)
    func turnsAndFlips(count: Int) throws {
        let size = IntSize(width: 6000, height: 4000)
        // Several layers of the wider formats would measure the memory of the Mac.
        for format in count == 1 ? [PixelFormat.rgba8, .rgba16f, .rgba16u, .rgba32f] : [.rgba8, .rgba16u] {
            for masked in count == 1 ? [false, true] : [false] {
                let layers = (0..<count).map { layer($0, size, format, masked: masked) }
                measure("turn_\(count)x24mp_\(format)\(masked ? "_masked" : "")") { session(layers, size, format) }
            }
            guard count == 1 else { continue }
            let picture = [layer(0, size, format, masked: false)]
            let selection = Selection(rect: IntRect(x: 100, y: 100, width: 5800, height: 3800), canvas: size)
            measure("turn_selected_\(format)", commands: ["turn90", "turn180"]) {
                session(picture, size, format, selection: selection)
            }
        }
        guard count == 1 else { return }
        let selection = Selection(rect: IntRect(x: 100, y: 100, width: 5800, height: 3800), canvas: size)
        for format in CMYKFormat.allCases {
            let picture = inks(size, format)
            try measure("turn_selected_\(format)", commands: ["turn90", "turn180"]) {
                try session(picture, size, format, selection: selection)
            }
        }
    }
}
