import ChromaCore
import ChromaTools
import ChromaUI
import CryptoKit
import Foundation
import Testing

@MainActor @Suite struct BrushSmoothingCompatibilityTests {
    struct Reference: Sendable {
        let mode: ColorMode
        let format: PixelFormat
        let tool: ToolID
        let smooth, pressureAndTilt: String
    }

    // SHA-256 of the raster offset, sorted tile coordinates and exact native tile bytes
    // produced by main at 1750226 for the stroke below. No conversion to RGBA or display space.
    private nonisolated static let references = [
        Reference(mode: .rgb, format: .rgba8, tool: .brush,
                  smooth: "0f5750cb66b3df94e01aed637913e51553657288223b64b3181a48a96261f058",
                  pressureAndTilt: "2f6bed91e0bd041e0d54cf65604f685ab1f7a1e12290e1e38de915a817008f8b"),
        Reference(mode: .rgb, format: .rgba8, tool: .pencil,
                  smooth: "799293651d1a9788db87a8cf24be444bc0936db1402c090c88d571ca884212b6",
                  pressureAndTilt: "6cf2f8afcb8dcad3923fb8d0489d43c11322a69428edd0b37fe03bafe58606b8"),
        Reference(mode: .rgb, format: .rgba16f, tool: .brush,
                  smooth: "71ca94b05a9b30bb2b91dc8a4a6631e05df9644842f6fb5a90e2d21c0389861b",
                  pressureAndTilt: "21bb74fd8d03aa4b116a884cf33cc474b5714baa326d284ed76f58835977b4ae"),
        Reference(mode: .rgb, format: .rgba16f, tool: .pencil,
                  smooth: "18d2ab2fcf159fed5826c63405f87d67daf37c1d4fa17789780cf4eec63db978",
                  pressureAndTilt: "0a560b194b75dac4e1148d17f525b342d63d04668114b6819706b21026017fc3"),
        Reference(mode: .rgb, format: .rgba32f, tool: .brush,
                  smooth: "705397bc2ad8ebaad845e26857668c215050d675a51356a1943eaacb5b040b2f",
                  pressureAndTilt: "d30c68e1c7f3c98931c8b6f6ee21a792a2813217e77ad4d100c84ed4d6aecdce"),
        Reference(mode: .rgb, format: .rgba32f, tool: .pencil,
                  smooth: "359aa8e7457473a380aba81011e60bc0b51469f94647e06e0b413538ac9b8fd0",
                  pressureAndTilt: "a9d575245ac23208ce1faa3b23fee64a8dd490a08c8d2224ac08eecb11ed56d4"),
        Reference(mode: .grayscale, format: .rgba8, tool: .brush,
                  smooth: "0fff0951964e8b57a306f1ae6cf672ee01748c066418918e3fa0d7899a72a896",
                  pressureAndTilt: "07caad663f8afaade341affa8a7bf467044167d71f66d9f7b9c9f0a61562b7e9"),
        Reference(mode: .grayscale, format: .rgba8, tool: .pencil,
                  smooth: "4a6b09f5f3b1f337e313ea68da157f4f60d0ce5ff9a0c2c8a1e6e10e0a2b8d82",
                  pressureAndTilt: "0c180ad045da91f436c064ac59adfa22f6ce60248083f2adfaeefb52c1f3ce8b"),
        Reference(mode: .grayscale, format: .rgba16f, tool: .brush,
                  smooth: "c760ef117075911f612be4c25bc0874c70a8d5d33045caf2d330bdee65e8b7da",
                  pressureAndTilt: "34efa4e50d57adc6cce739a2529b1c8e1ed6dfc3583295feb129f645bcc69ef6"),
        Reference(mode: .grayscale, format: .rgba16f, tool: .pencil,
                  smooth: "8005e23ff2ee7b49c2c8cfaf110629b62c30637539f09e3bfdb2e10886140771",
                  pressureAndTilt: "594edad260e6187e55fa6e152729d8a2e0d4fbc3a5b0ba0a3fff59e7dd69d3b7"),
        Reference(mode: .grayscale, format: .rgba32f, tool: .brush,
                  smooth: "84e8957f7d836e4fd0ce88b521f3001a93aa38b890de3d8235997d649648b0d7",
                  pressureAndTilt: "9bc634b8bb8a9889de4534e8029ed9b853b8c2d211584d7448a81bf9fd2ba564"),
        Reference(mode: .grayscale, format: .rgba32f, tool: .pencil,
                  smooth: "9499029b5f98942070b091ff19bda6f965b425865395913c50cf14e3e0ab665d",
                  pressureAndTilt: "9752d4028795d27608956bec2396c69ff0650b728271167cedf8f165726e9d77"),
        Reference(mode: .bitmap, format: .rgba8, tool: .brush,
                  smooth: "4b0d4025fa0d464d382bd2cd30c93a3705c25c325f47c158f526ca2d8e94d4c5",
                  pressureAndTilt: "ab639530b1a0584e0fb5d6a19ddc35fc15757277f4ca3527b080cfd30f476eb6"),
        Reference(mode: .bitmap, format: .rgba8, tool: .pencil,
                  smooth: "04563a9d0e27c3f80d774c45bee56e697c4d165334fc69dfaf1cfecfa95d4844",
                  pressureAndTilt: "b0289a96e761debad71185c5ed66f4521de849839e69f1e550f80d32ea856ba9")
    ]

    @Test(arguments: references)
    func smoothedStrokeMatchesMain(_ reference: Reference) throws {
        let points: [(Int, Int, Float)] = [
            (149, 186, 0.32), (149, 186, 0.7), (152, 190, 0.7), (157, 192, 0.7),
            (231, 127, 1), (231, 127, 1), (235, 128, 1), (269, 137, 0.4),
            (304, 252, 0.24), (310, 260, 0.5), (310, 260, 0)
        ]
        for pressureAndTilt in [false, true] {
            for constantTime in [false, true] {
                let session = try makeSession(reference, pressureAndTilt: pressureAndTilt)
                let tool = session.activeTool
                for (index, point) in points.enumerated() {
                    let event = ToolEvent(
                        location: CGPoint(x: Double(point.0) + 0.5, y: Double(point.1) + 0.5), pressure: point.2,
                        tilt: pressureAndTilt ? CGPoint(x: Double(index) / 16, y: -Double(index) / 24) : .zero,
                        timestamp: constantTime ? 0 : Double(index) * 0.005, isTablet: true
                    )
                    switch index {
                    case 0: tool.mouseDown(event, session)
                    case points.count - 1: tool.mouseUp(event, session)
                    default: tool.mouseDragged(event, session)
                    }
                }
                session.endPendingToolEdits()
                let raster = try #require(session.document.activeLayer?.raster)
                let expected = pressureAndTilt ? reference.pressureAndTilt : reference.smooth
                #expect(digest(raster) == expected, "pressure and tilt \(pressureAndTilt), constant time \(constantTime)")
            }
        }
    }

    private func makeSession(_ reference: Reference, pressureAndTilt: Bool) throws -> EditorSession {
        var document = Document(size: IntSize(width: 1024, height: 1024), pixelFormat: reference.format, background: nil)
        document.colorMode = reference.mode
        if reference.mode == .bitmap { document.bitDepth = .one }
        let layer = try #require(document.activeLayerID)
        let base: RGBA = reference.mode == .bitmap ? .black : RGBA(white: 0.55, a: 0.47)
        document.updateLayer(layer) {
            $0.withPixels { raster in
                raster.offset = IntPoint(x: -5, y: 7)
                raster.surface.write(PixelBuffer(width: 235, height: 235, fill: base), at: IntPoint(x: 49, y: 63))
            }
        }
        let session = EditorSession(document: document, name: "Brush smoothing", app: AppModel())
        session.setActiveTool(reference.tool)
        var settings = BrushSettings()
        settings.diameter = reference.tool == .brush ? 42 : 3
        settings.smoothing = 0.87
        settings.pressureControlsSize = pressureAndTilt
        settings.pressureControlsOpacity = pressureAndTilt
        settings.opacity = 0.71
        settings.flow = 0.73
        settings.hardness = 0.38
        settings.spacing = 0.19
        session.options.paint.brush = settings
        session.options.paint.pencil = settings
        session.foregroundColor = RGBA(r: 0.18, g: 0.41, b: 0.75, a: 0.8)
        return session
    }

    private func digest(_ raster: RasterContent) -> String {
        var hash = SHA256()
        hash.update(data: Data("offset \(raster.offset.x) \(raster.offset.y) ".utf8))
        for (coord, tile) in raster.surface.tiles.sorted(by: { ($0.key.y, $0.key.x) < ($1.key.y, $1.key.x) }) {
            hash.update(data: Data("tile \(coord.x) \(coord.y) ".utf8))
            tile.withUnsafeBytes { hash.update(bufferPointer: $0) }
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
