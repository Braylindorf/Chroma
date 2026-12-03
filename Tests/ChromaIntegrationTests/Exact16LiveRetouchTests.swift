import ChromaCore
import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Foundation
import Testing

@MainActor @Suite struct Exact16LiveRetouchTests {
    private let first = IntPoint(x: 20, y: 20)
    private let second = IntPoint(x: 21, y: 20)
    private let hidden = IntPoint(x: 22, y: 20)
    private let lowAlpha = IntPoint(x: 20, y: 21)
    private let inputA = SIMD4<UInt16>(47311, 6239, 15517, 57887)
    private let inputB = SIMD4<UInt16>(8917, 40037, 57521, 19519)
    private let overlay = SIMD4<UInt16>(15713, 51217, 10031, 20909)
    private let hiddenWords = SIMD4<UInt16>(12203, 60319, 61957, 0)
    private let lowWords = SIMD4<UInt16>(40193, 517, 32887, 1)
    private let pigment = RGBA(r: 0.74, g: 0.42, b: 0.29, a: 0.61)
    private let visits = 177

    enum Source: CaseIterable { case native, composite, nearTransparent }

    @Test(arguments: [ToolID.smudge, .mixerBrush], Source.allCases)
    func finalStrokeMatchesADoubleSimulationThatNeverQuantizesBetweenDabs(_ id: ToolID, source: Source) throws {
        let session = makeSession(id, source: source)
        let before = try #require(session.document.activeLayer?.raster)
        let layer = try #require(session.document.activeLayerID)
        let tool = session.activeTool
        try #require(tool.id == id)
        tool.mouseDown(event(0), session)
        for i in 1...visits { tool.mouseDragged(event(i), session) }
        tool.mouseUp(event(visits), session)
        try #require(tool.hasPendingState)
        session.newLayer()
        #expect(!tool.hasPendingState)
        #expect(session.history.entries.count == 3)
        let after = try #require(session.document.layer(layer)?.raster)
        let expected = reference(id, source: source)
        if source == .nearTransparent {
            let roundedFeedback = reference(id, source: source, quantizeBetweenDabs: true)
            #expect((0..<3).contains { abs(Int(expected[1][$0]) - Int(roundedFeedback[1][$0])) > 100 })
        }
        for (index, point) in [first, second].enumerated() {
            let pixel = try #require(after.exact16Pixel(at: point))
            for i in 0..<4 {
                #expect(abs(Int(pixel[i]) - Int(expected[index][i])) <= 1, "channel \(i) at \(point)")
            }
        }
        #expect(after.exact16Pixel(at: hidden) == hiddenWords)
        #expect(after.exact16Pixel(at: lowAlpha) == lowWords)
        let untouched = TileCoord(x: 1, y: 0)
        #expect(after.surface.tiles[untouched]?.version == before.surface.tiles[untouched]?.version)
        #expect(after.surface.tiles[untouched]?.storage === before.surface.tiles[untouched]?.storage)
        session.undo()
        session.undo()
        #expect(session.document.activeLayer?.raster?.exact16Pixel(at: first) == before.exact16Pixel(at: first))
        #expect(session.document.activeLayer?.raster?.exact16Pixel(at: second) == before.exact16Pixel(at: second))
        session.redo()
        #expect(session.document.activeLayer?.raster?.exact16Pixel(at: first) == after.exact16Pixel(at: first))
        #expect(session.document.activeLayer?.raster?.exact16Pixel(at: second) == after.exact16Pixel(at: second))
    }

    @Test(arguments: [ToolID.smudge, .mixerBrush])
    func escapeRestoresAVisiblePreviewWithMoreDabsQueued(_ id: ToolID) async throws {
        let session = makeSession(id, source: .native)
        let before = try #require(session.document.activeLayer?.raster)
        let tool = session.activeTool
        tool.mouseDown(event(0), session)
        for i in 1...16 { tool.mouseDragged(event(i), session) }
        let deadline = ContinuousClock.now + .seconds(90)
        while session.document.activeLayer?.raster?.surface.storageRevision == before.surface.storageRevision,
              ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        try #require(session.document.activeLayer?.raster?.surface.storageRevision != before.surface.storageRevision)
        for i in 17...visits { tool.mouseDragged(event(i), session) }
        #expect(tool.keyDown(.escape, modifiers: [], session))
        #expect(!tool.hasPendingState)
        let coord = TileCoord(x: 0, y: 0)
        let after = try #require(session.document.activeLayer?.raster)
        #expect(after.exact16Pixel(at: first) == inputA)
        #expect(after.exact16Pixel(at: second) == inputB)
        #expect(after.surface.tiles[coord]?.version == before.surface.tiles[coord]?.version)
        #expect(after.surface.tiles[coord]?.storage === before.surface.tiles[coord]?.storage)
        #expect(session.history.entries.count == 1)
    }

    private func input(_ source: Source) -> (SIMD4<UInt16>, SIMD4<UInt16>) {
        guard source == .nearTransparent else { return (inputA, inputB) }
        return (SIMD4(inputA.x, inputA.y, inputA.z, 7), SIMD4(inputB.x, inputB.y, inputB.z, 3))
    }

    private func makeSession(_ id: ToolID, source: Source) -> EditorSession {
        let size = IntSize(width: 274, height: 52)
        let (a, b) = input(source)
        var raster = RasterContent(format: .rgba16u)
        raster.editExact16(in: IntRect(size: size)) { point, _ in
            switch point {
            case second: b
            case hidden: hiddenWords
            case lowAlpha: lowWords
            default: a
            }
        }
        let layer = Layer(name: "Native words", content: .pixels(raster))
        var doc = Document(size: size, pixelFormat: .rgba16f, layers: [layer])
        if source == .composite {
            var over = RasterContent(format: .rgba16u)
            let rect = IntRect(origin: first, size: IntSize(width: 2, height: 1))
            over.editExact16(in: rect) { _, _ in overlay }
            doc.layers.append(Layer(name: "Overlay", content: .pixels(over)))
        }
        doc.setActiveLayer(layer.id)
        var selection = GrayBuffer(size: size)
        selection[first.x, first.y] = 219
        selection[second.x, second.y] = 193
        doc.selection = Selection(mask: selection)
        let session = EditorSession(document: doc, name: "Float32 pickup", app: AppModel())
        session.setActiveTool(id)
        session.app.foregroundColor = pigment
        var tip = BrushSettings(diameter: 1, hardness: 1, spacing: 1)
        tip.pressureControlsSize = false
        tip.opacity = 0.68
        tip.flow = 0.09
        tip.smoothing = 0
        session.options.paint.retouch = tip
        session.options.paint.retouchStrength = 0.76
        session.options.paint.retouchSampleAllLayers = source == .composite
        session.options.paint.mixerBrush.brush = tip
        session.options.paint.mixerBrush.wet = 0.69
        session.options.paint.mixerBrush.load = source == .nearTransparent ? 0 : 0.62
        session.options.paint.mixerBrush.mix = 0.57
        session.options.paint.mixerBrush.sampleAllLayers = source == .composite
        return session
    }

    private func event(_ i: Int) -> ToolEvent {
        let point = i.isMultiple(of: 2) ? first : second
        return ToolEvent(location: point.cgPoint + CGPoint(x: 0.5, y: 0.5), timestamp: Double(i) / 120)
    }

    private func reference(_ id: ToolID, source: Source, quantizeBetweenDabs: Bool = false) -> [SIMD4<UInt16>] {
        func associated(_ c: SIMD4<Double>) -> SIMD4<Double> { c * SIMD4(c.w, c.w, c.w, 1) }
        func encode(_ pixel: SIMD4<Double>) -> SIMD4<UInt16> {
            let p = SIMD4(pixel.x / pixel.w, pixel.y / pixel.w, pixel.z / pixel.w, pixel.w)
            return SIMD4<UInt16>(clamping: SIMD4<Int>((p * 65535).rounded(.toNearestOrAwayFromZero)))
        }
        let (a, b) = input(source)
        let base = [a, b].map { associated(SIMD4<Double>($0) / 65535) }
        let over = associated(SIMD4<Double>(overlay) / 65535)
        let referenceComposite = base.map { over + $0 * (1 - over.w) }
        let selection = [219.0 / 255, 193.0 / 255]
        // Twelve of sixteen subpixel centers lie in the hard, one-pixel circle.
        let opacity = 0.68, flow = 0.09 * 12 / 16
        var live = base
        var weights = [0.0, 0.0]
        var effects = [SIMD4<Double>.zero, .zero]
        var carriedPaint = SIMD4<Double>.zero
        var remaining = source == .nearTransparent ? 0 : 0.62
        let load = associated(SIMD4<Double>(pigment.simd))
        for visit in 0...visits {
            if id == .smudge && visit == 0 { continue }
            let destination = visit % 2
            let pickup = id == .smudge ? 1 - destination : destination
            var sample = live[pickup]
            if quantizeBetweenDabs { sample = associated(SIMD4<Double>(encode(sample)) / 65535) }
            if source == .composite {
                let original = base[pickup]
                sample += (referenceComposite[pickup] - original) * ((1 - sample.w) / (1 - original.w))
                if id == .smudge {
                    sample = SIMD4(clamp(sample.x, 0, sample.w), clamp(sample.y, 0, sample.w),
                                   clamp(sample.z, 0, sample.w), clamp(sample.w, 0, 1))
                }
            }
            let effect: SIMD4<Double>
            if id == .smudge {
                effect = base[destination] * 0.24 + sample * 0.76
            } else {
                carriedPaint = carriedPaint * 0.55 + sample * 0.45
                let wetPaint = carriedPaint * 0.69
                let canvasWeight = remaining > 0 ? wetPaint.w * 0.57 : 1
                let ink = wetPaint * canvasWeight + load * remaining * (1 - canvasWeight)
                effect = ink + base[destination] * (1 - ink.w)
                remaining = max(0, remaining - 0.035 * 0.09)
            }
            let weight = weights[destination] + (opacity - weights[destination]) * flow
            let fraction = min(1, opacity * flow / weight)
            effects[destination] = effects[destination] * (1 - fraction) + effect * fraction
            let coverage = weight * selection[destination]
            live[destination] = base[destination] * (1 - coverage) + effects[destination] * coverage
            weights[destination] = weight
        }
        return live.map(encode)
    }
}
