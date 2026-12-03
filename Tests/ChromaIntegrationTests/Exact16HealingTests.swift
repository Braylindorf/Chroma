import ChromaCore
import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Foundation
import Testing

@MainActor @Suite struct Exact16HealingTests {
    private let probe = IntPoint(x: 28, y: 27)
    private let donorPoint = IntPoint(x: 267, y: 26)
    private let hidden = IntPoint(x: 43, y: 27)
    private let lowAlpha = IntPoint(x: 44, y: 27)
    private let defect = SIMD4<UInt16>(48319, 12263, 13407, 46769)
    private let backdrop = SIMD4<UInt16>(15293, 22987, 33013, 62551)
    private let donor = SIMD4<UInt16>(22573, 32017, 41029, 59011)
    private let overlay = SIMD4<UInt16>(61277, 50003, 14273, 19013)
    private let hiddenWords = SIMD4<UInt16>(30011, 50321, 61451, 0)
    private let lowWords = SIMD4<UInt16>(14021, 32761, 62171, 1)

    enum Method: CaseIterable { case spot, healing, replace }

    @Test(arguments: Method.allCases, [false, true])
    func healingRevisitsKeepTheUnquantizedMixture(_ method: Method, merged: Bool) throws {
        let session = makeSession(method, merged: merged)
        let original = try #require(session.document.activeLayer?.raster)
        let layer = try #require(session.document.activeLayerID)
        let tool = session.activeTool
        setDonor(method, in: session)
        tool.mouseDown(event(0), session)
        for i in 1...150 { tool.mouseDragged(event(i), session) }
        tool.mouseUp(event(150), session)
        try #require(tool.hasPendingState)
        session.newLayer()
        #expect(!tool.hasPendingState)
        #expect(session.history.entries.count == 3)
        let edited = try #require(session.document.layer(layer)?.raster)
        let actual = try #require(edited.exact16Pixel(at: probe))
        let expected = reference(method, merged: merged)
        for i in 0..<4 { #expect(abs(Int(actual[i]) - Int(expected[i])) <= 1) }
        #expect(edited.exact16Pixel(at: hidden) == hiddenWords)
        #expect(edited.exact16Pixel(at: lowAlpha) == lowWords)
        let other = TileCoord(x: 1, y: 0)
        #expect(edited.surface.tiles[other]?.version == original.surface.tiles[other]?.version)
        #expect(edited.surface.tiles[other]?.storage === original.surface.tiles[other]?.storage)
        session.undo()
        session.undo()
        #expect(session.document.activeLayer?.raster?.exact16Pixel(at: probe) == defect)
        session.redo()
        #expect(session.document.activeLayer?.raster?.exact16Pixel(at: probe) == actual)
    }

    @Test(arguments: [Method.spot, .healing])
    func escapeRestoresThePublishedPreview(_ method: Method) async throws {
        let session = makeSession(method, merged: false)
        let before = try #require(session.document.activeLayer?.raster)
        let tool = session.activeTool
        setDonor(method, in: session)
        tool.mouseDown(event(0), session)
        for i in 1...45 { tool.mouseDragged(event(i), session) }
        let deadline = ContinuousClock.now + .seconds(90)
        while session.document.activeLayer?.raster?.exact16Pixel(at: probe) == defect, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        try #require(session.document.activeLayer?.raster?.exact16Pixel(at: probe) != defect)
        #expect(tool.keyDown(.escape, modifiers: [], session))
        let after = try #require(session.document.activeLayer?.raster)
        let coord = TileCoord(x: 0, y: 0)
        #expect(after.exact16Pixel(at: probe) == defect)
        #expect(after.surface.tiles[coord]?.version == before.surface.tiles[coord]?.version)
        #expect(after.surface.tiles[coord]?.storage === before.surface.tiles[coord]?.storage)
        #expect(session.history.entries.count == 1)
    }

    private func makeSession(_ method: Method, merged: Bool) -> EditorSession {
        let size = IntSize(width: 280, height: 56)
        let donorArea = IntRect(x: donorPoint.x - 4, y: donorPoint.y - 4, width: 9, height: 9)
        var raster = RasterContent(format: .rgba16u)
        raster.editExact16(in: IntRect(size: size)) { p, _ in
            if p == probe { return defect }
            if p == hidden { return hiddenWords }
            if p == lowAlpha { return lowWords }
            return donorArea.contains(p) ? donor : backdrop
        }
        let layer = Layer(name: "Native words", content: .pixels(raster))
        var document = Document(size: size, pixelFormat: .rgba16f, layers: [layer])
        if merged, method != .spot {
            var compositeSource = RasterContent(format: .rgba16u)
            compositeSource.editExact16(in: donorArea) { _, _ in overlay }
            document.layers.append(Layer(name: "Donor overlay", content: .pixels(compositeSource)))
        }
        document.setActiveLayer(layer.id)
        var selection = GrayBuffer(size: size)
        selection[probe.x, probe.y] = 177
        document.selection = Selection(mask: selection)
        let session = EditorSession(document: document, name: "Exact healing", app: AppModel())
        session.setActiveTool(method == .spot ? .spotHealing : .healingBrush)
        var tip = BrushSettings(diameter: 5, hardness: 1, spacing: 1)
        tip.pressureControlsSize = false
        tip.pressureControlsOpacity = true
        tip.flow = 0.019
        tip.opacity = 0.73
        session.options.paint.healing = tip
        session.options.paint.healingBrush = tip
        session.options.paint.healingSampleAllLayers = merged
        session.options.paint.healingBrushSampleAllLayers = merged
        session.options.paint.healingBrushMode = method == .replace ? .replace : .normal
        return session
    }

    private func setDonor(_ method: Method, in session: EditorSession) {
        guard method != .spot else { return }
        let point = donorPoint.cgPoint + CGPoint(x: 0.5, y: 0.5)
        session.activeTool.mouseDown(ToolEvent(location: point, modifiers: .option), session)
    }

    private func event(_ i: Int) -> ToolEvent {
        let location = probe.cgPoint + CGPoint(x: 0.5, y: 0.5)
        return ToolEvent(location: location, pressure: Float(pressure(i)), timestamp: Double(i) / 120, isTablet: true)
    }

    private func pressure(_ i: Int) -> Double { 0.20 + Double(i) / 223 }

    private func reference(_ method: Method, merged: Bool) -> SIMD4<UInt16> {
        func associated(_ words: SIMD4<UInt16>) -> SIMD4<Double> {
            let c = SIMD4<Double>(words) / 65535
            return c * SIMD4(c.w, c.w, c.w, 1)
        }
        var coverage = 0.0
        for i in 0...150 { coverage += max(0.73 * pressure(i) - coverage, 0) * 0.019 }
        let under = associated(defect)
        let donorSample = associated(donor)
        let mergedSample = associated(overlay) + donorSample * (1 - associated(overlay).w)
        // Both harmonic solves have a uniform boundary, whose correction exactly cancels the donor bias.
        let healed = method == .replace ? (merged ? mergedSample : donorSample) : associated(backdrop)
        let k = coverage * 177 / 255
        let result = under * (1 - k) + healed * k
        let straight = SIMD4(result.x / result.w, result.y / result.w, result.z / result.w, result.w)
        return SIMD4<UInt16>(clamping: SIMD4<Int>((straight * 65535).rounded(.toNearestOrAwayFromZero)))
    }
}
