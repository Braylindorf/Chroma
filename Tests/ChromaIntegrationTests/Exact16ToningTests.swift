import ChromaCore
import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Foundation
import Testing

@MainActor @Suite struct Exact16ToningTests {
    private let probe = IntPoint(x: 20, y: 20)
    private let hidden = IntPoint(x: 21, y: 20)
    private let lowAlpha = IntPoint(x: 20, y: 21)
    private let input = SIMD4<UInt16>(18631, 27317, 57521, 531)
    private let hiddenWords = SIMD4<UInt16>(60451, 5729, 43, 0)
    private let lowWords = SIMD4<UInt16>(40213, 65531, 33709, 1)
    private let maskValue: UInt8 = 189

    @Test(arguments: [ToolID.dodge, .burn, .sponge])
    func revisitsAccumulateAgainstRawBaselineAndUndo(_ id: ToolID) throws {
        let s = makeSession(id)
        let before = try raster(s)
        try #require(s.activeToolID == id)
        let tool = s.activeTool
        tool.mouseDown(event(0), s)
        for i in 1...192 { tool.mouseDragged(event(i), s) }
        // Mouse-up remains queued behind the revisits. Undo resolves and then undoes it.
        tool.mouseUp(event(192), s)
        try #require(tool.hasPendingState)
        s.undo()
        #expect(try raster(s).exact16Pixel(at: probe) == input)
        s.redo()
        let actual = try #require(try raster(s).exact16Pixel(at: probe))
        let expected = reference(id, visits: 192)
        for i in 0..<4 { #expect(abs(Int(actual[i]) - Int(expected[i])) <= 1) }
        #expect(s.history.entries.count == 2)
        #expect(try raster(s).exact16Pixel(at: hidden) == hiddenWords)
        #expect(try raster(s).exact16Pixel(at: lowAlpha) == lowWords)
        let tile = TileCoord(x: 1, y: 0)
        #expect(try raster(s).surface.tiles[tile]?.version == before.surface.tiles[tile]?.version)
        #expect(try raster(s).surface.tiles[tile]?.storage === before.surface.tiles[tile]?.storage)
    }

    @Test(arguments: [ToolID.dodge, .burn, .sponge, .colorReplacement, .cloneStamp, .blur, .sharpen])
    func cancelledPublishedPreviewRestoresTile(_ id: ToolID) async throws {
        let s = makeSession(id)
        let before = try raster(s)
        let tool = s.activeTool
        if id == .cloneStamp { setCloneSource(in: s) }
        tool.mouseDown(event(0), s)
        for i in 1...64 { tool.mouseDragged(event(i), s) }
        let deadline = ContinuousClock.now + .seconds(90)
        while try raster(s).exact16Pixel(at: probe) == input, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        try #require(try raster(s).exact16Pixel(at: probe) != input)
        #expect(tool.keyDown(.escape, modifiers: [], s))
        #expect(try raster(s).exact16Pixel(at: probe) == input)
        let coord = TileCoord(x: 0, y: 0)
        #expect(try raster(s).surface.tiles[coord]?.storage === before.surface.tiles[coord]?.storage)
        #expect(try raster(s).surface.tiles[coord]?.version == before.surface.tiles[coord]?.version)
        #expect(s.history.entries.count == 1)
    }

    @Test func colorReplacementMatchesNativeCodesAcrossRevisits() throws {
        let s = makeSession(.colorReplacement)
        let tool = s.activeTool
        let before = try raster(s)
        tool.mouseDown(event(0), s)
        for i in 1...192 { tool.mouseDragged(event(i), s) }
        tool.mouseUp(event(192), s)
        try #require(tool.hasPendingState)
        s.endPendingToolEdits()
        let actual = try #require(try raster(s).exact16Pixel(at: probe))
        let rgb = SIMD3(Double(input.x), Double(input.y), Double(input.z)) / 65535
        let foreground = s.app.foregroundColor
        let pigment = SIMD3(Double(foreground.r), Double(foreground.g), Double(foreground.b))
        func luminosity(_ color: SIMD3<Double>) -> Double { color.x * 0.30 + color.y * 0.59 + color.z * 0.11 }
        let luma = luminosity(rgb)
        var replace = pigment - luminosity(pigment) + luma
        let minimum = min(replace.x, replace.y, replace.z)
        if minimum < 0 { replace = luma + (replace - luma) * luma / (luma - minimum) }
        let maximum = max(replace.x, replace.y, replace.z)
        if maximum > 1 { replace = luma + (replace - luma) * (1 - luma) / (maximum - luma) }
        let k = referenceCoverage(visits: 192)
        let expected = (rgb * (1 - k) + replace * k) * 65535
        for i in 0..<3 { #expect(abs(Int(actual[i]) - Int(expected[i].rounded())) <= 1) }
        #expect(actual.w == input.w)
        #expect(try raster(s).exact16Pixel(at: hidden) == hiddenWords)
        #expect(try raster(s).exact16Pixel(at: lowAlpha) == lowWords)
        let coord = TileCoord(x: 1, y: 0)
        #expect(try raster(s).surface.tiles[coord]?.storage === before.surface.tiles[coord]?.storage)
        #expect(try raster(s).surface.tiles[coord]?.version == before.surface.tiles[coord]?.version)
        s.undo()
        #expect(try raster(s).exact16Pixel(at: probe) == input)
        s.redo()
        #expect(try raster(s).exact16Pixel(at: probe) == actual)
    }

    @Test func colorReplacementDiscardsUnreleasedInputBeforeCommand() throws {
        let s = makeSession(.colorReplacement)
        let tool = s.activeTool
        let layer = try #require(s.document.activeLayerID)
        tool.mouseDown(event(0), s)
        for i in 1...192 { tool.mouseDragged(event(i), s) }
        s.newLayer()
        #expect(!tool.hasPendingState)
        #expect(s.history.entries.count == 2)
        #expect(s.document.layer(layer)?.raster?.exact16Pixel(at: probe) == input)
    }

    @Test(arguments: [false, true])
    func cloneUsesImmutableNativeSourceInBothSamplingModes(_ merged: Bool) throws {
        let s = makeSession(.cloneStamp, merged: merged)
        let tool = s.activeTool
        let original = try raster(s)
        setCloneSource(in: s)
        tool.mouseDown(event(0), s)
        for i in 1...192 { tool.mouseDragged(event(i), s) }
        tool.mouseUp(event(192), s)
        try #require(tool.hasPendingState)
        s.undo()
        #expect(try raster(s).exact16Pixel(at: probe) == input)
        s.redo()
        let after = try raster(s)
        let result = try #require(after.exact16Pixel(at: probe))
        let untouched = TileCoord(x: 1, y: 0)
        #expect(after.surface.tiles[untouched]?.storage === original.surface.tiles[untouched]?.storage)
        #expect(after.surface.tiles[untouched]?.version == original.surface.tiles[untouched]?.version)
        #expect(after.exact16Pixel(at: hidden) == hiddenWords)
        #expect(after.exact16Pixel(at: lowAlpha) == lowWords)
        #expect(s.history.entries.count == 2)
        let donor = associated(cloneWords)
        let overlay = associated(overlayWords)
        let sampled = merged ? overlay + donor * (1 - overlay.w) : donor
        let weighted = sampled * referenceCoverage(visits: 192)
        let expected = weighted + associated(input) * (1 - weighted.w)
        for i in 0..<4 {
            let straight = i == 3 ? expected.w : expected[i] / expected.w
            #expect(abs(Int(result[i]) - Int((straight * 65535).rounded())) <= 1)
        }
    }

    @Test(arguments: [ToolID.blur, .sharpen], [false, true])
    func blurAndSharpenReadTheFullPrecisionNeighborhood(_ id: ToolID, merged: Bool) throws {
        let s = makeSession(id, merged: merged)
        let before = try raster(s)
        let layer = try #require(s.document.activeLayerID)
        let tool = s.activeTool
        tool.mouseDown(event(0), s)
        for i in 1...192 { tool.mouseDragged(event(i), s) }
        // A command under the pointer completes the same stroke and captures its result.
        s.newLayer()
        #expect(!tool.hasPendingState)
        let after = try #require(s.document.layer(layer)?.raster)
        #expect(s.history.entries.count == 3)
        let original = associated(input)
        var sum = SIMD4<Double>.zero
        for y in -1...1 {
            for x in -1...1 {
                let point = probe + IntPoint(x: x, y: y)
                var value = associated(point == hidden ? hiddenWords : point == lowAlpha ? lowWords : input)
                if merged, point == blurDonorOverlay {
                    let overlay = associated(overlayWords)
                    value = overlay + value * (1 - overlay.w)
                }
                let weight = (x == 0 ? 2.0 : 1) * (y == 0 ? 2.0 : 1)
                sum += value * weight
            }
        }
        let low = sum / 16
        let strength = 0.43
        let filtered: SIMD4<Double>
        if id == .blur {
            filtered = original * (1 - strength) + low * strength
        } else {
            let hi = original / original.w
            let diff = hi - low / low.w
            let result = hi + diff * (2 * strength)
            filtered = SIMD4(clamp(result.x, 0, 1) * original.w, clamp(result.y, 0, 1) * original.w,
                             clamp(result.z, 0, 1) * original.w, original.w)
        }
        let k = referenceCoverage(visits: 192)
        let reference = original * (1 - k) + filtered * k
        let result = try #require(after.exact16Pixel(at: probe))
        for i in 0..<4 {
            let straight = i == 3 ? reference.w : reference[i] / reference.w
            #expect(abs(Int(result[i]) - Int((straight * 65535).rounded())) <= 1)
        }
        #expect(after.exact16Pixel(at: hidden) == hiddenWords)
        #expect(after.exact16Pixel(at: lowAlpha) == lowWords)
        let tile = TileCoord(x: 1, y: 0)
        #expect(after.surface.tiles[tile]?.storage === before.surface.tiles[tile]?.storage)
        #expect(after.surface.tiles[tile]?.version == before.surface.tiles[tile]?.version)
        s.undo()
        s.undo()
        #expect(try raster(s).exact16Pixel(at: probe) == input)
        s.redo()
        #expect(try raster(s).exact16Pixel(at: probe) == result)
    }

    @Test(arguments: [ToolID.dodge, .burn, .sponge])
    func commandSettlesInProgressStroke(_ id: ToolID) throws {
        let s = makeSession(id)
        let layer = try #require(s.document.activeLayerID)
        let tool = s.activeTool
        tool.mouseDown(event(0), s)
        for i in 1...192 { tool.mouseDragged(event(i), s) }
        s.newLayer()
        #expect(!tool.hasPendingState)
        let edited = try #require(s.document.layer(layer)?.raster?.exact16Pixel(at: probe))
        let expected = reference(id, visits: 192)
        for i in 0..<4 { #expect(abs(Int(edited[i]) - Int(expected[i])) <= 1) }
        #expect(s.history.entries.count == 3)
    }

    private let cloneSource = IntPoint(x: 267, y: 22)
    private let blurDonorOverlay = IntPoint(x: 19, y: 20)
    private let cloneWords = SIMD4<UInt16>(13937, 53397, 21701, 39751)
    private let overlayWords = SIMD4<UInt16>(21317, 16001, 61007, 27893)

    private func makeSession(_ tool: ToolID, merged: Bool = false) -> EditorSession {
        let size = IntSize(width: 278, height: 48)
        var raster = RasterContent(format: .rgba16u)
        raster.editExact16(in: IntRect(size: size)) { p, _ in
            if p == hidden { return hiddenWords }
            if p == lowAlpha { return lowWords }
            if p == cloneSource { return cloneWords }
            return input
        }
        let layer = Layer(name: "Texture", content: .pixels(raster))
        var document = Document(size: size, pixelFormat: .rgba16f, layers: [layer])
        if merged {
            var overlay = RasterContent(format: .rgba16u)
            let one = IntRect(origin: tool == .cloneStamp ? cloneSource : blurDonorOverlay,
                              size: IntSize(width: 1, height: 1))
            overlay.editExact16(in: one) { _, _ in overlayWords }
            document.layers.append(Layer(name: "Donor overlay", content: .pixels(overlay)))
        }
        document.setActiveLayer(layer.id)
        var selection = GrayBuffer(size: size)
        selection[probe.x, probe.y] = maskValue
        document.selection = Selection(mask: selection)
        let s = EditorSession(document: document, name: "Exact toning", app: AppModel())
        s.setActiveTool(tool)
        var tip = BrushSettings(diameter: 5, hardness: 1, spacing: 1)
        tip.pressureControlsSize = false
        tip.pressureControlsOpacity = true
        tip.flow = 0.017
        tip.opacity = 0.67
        s.options.paint.toning = tip
        s.options.paint.cloneStamp = tip
        s.options.paint.cloneSampleAllLayers = merged
        s.options.paint.retouch = tip
        s.options.paint.retouchStrength = 0.43
        s.options.paint.retouchSampleAllLayers = merged
        s.options.paint.colorReplacement.brush = tip
        s.options.paint.colorReplacement.tolerance = 0
        s.options.paint.colorReplacement.limits = .discontiguous
        s.app.foregroundColor = RGBA(r: 0.81, g: 0.21, b: 0.48)
        s.options.paint.toneRange = .midtones
        s.options.paint.toningExposure = 0.81
        s.options.paint.spongeMode = .saturate
        return s
    }

    private func setCloneSource(in session: EditorSession) {
        let point = cloneSource.cgPoint + CGPoint(x: 0.5, y: 0.5)
        session.activeTool.mouseDown(ToolEvent(location: point, modifiers: .option), session)
    }

    private func associated(_ words: SIMD4<UInt16>) -> SIMD4<Double> {
        let sample = SIMD4<Double>(words) / 65535
        return sample * SIMD4(sample.w, sample.w, sample.w, 1)
    }

    private func raster(_ s: EditorSession) throws -> RasterContent {
        try #require(s.document.activeLayer?.raster)
    }

    private func pressure(_ i: Int) -> Double { 0.1 + Double(i) / 244 }

    private func event(_ i: Int) -> ToolEvent {
        ToolEvent(location: CGPoint(x: 20.5, y: 20.5), pressure: Float(pressure(i)),
                  timestamp: Double(i) / 120, isTablet: true)
    }

    private func reference(_ id: ToolID, visits: Int) -> SIMD4<UInt16> {
        let rgb = SIMD3(Double(input.x), Double(input.y), Double(input.z)) / 65535
        let luma = rgb.x * 0.299 + rgb.y * 0.587 + rgb.z * 0.114
        let power = 1 + 2 * 0.81 * 4 * luma * (1 - luma)
        let k = referenceCoverage(visits: visits)
        func code(_ i: Int) -> UInt16 {
            let source = rgb[i]
            let effect = id == .sponge ? luma + (source - luma) * 1.81 : pow(source, id == .dodge ? 1 / power : power)
            return UInt16(((source * (1 - k) + clamp(effect, 0, 1) * k) * 65535).rounded())
        }
        return SIMD4(code(0), code(1), code(2), input.w)
    }

    private func referenceCoverage(visits: Int) -> Double {
        var coverage = 0.0
        for i in 0...visits { coverage += max(0.67 * pressure(i) - coverage, 0) * 0.017 }
        return coverage * Double(maskValue) / 255
    }
}
