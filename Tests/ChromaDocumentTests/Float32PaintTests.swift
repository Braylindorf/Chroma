import ChromaCore
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Foundation
import Testing

@MainActor @Suite struct Float32PaintTests {
    private let size = IntSize(width: 64, height: 48)
    private let donor = SIMD4<Float>(4096.25, -2.015625, 0.3456789, 1)
    private let start = IntPoint(x: 20, y: 20)
    private let target = IntPoint(x: 21, y: 20)

    @Test(arguments: [ToolID.cloneStamp, .healingBrush], [false, true])
    func stampsTransferExactDonor(_ id: ToolID, merged: Bool) throws {
        let source = IntPoint(x: 38, y: 20)
        let s = session(id, samples: [(source, donor)])
        s.options.paint.cloneSampleAllLayers = merged
        s.options.paint.healingBrushSampleAllLayers = merged
        s.options.paint.healingBrushMode = .replace
        let tip = BrushSettings(diameter: 3, hardness: 1)
        s.options.paint.cloneStamp = tip
        s.options.paint.healingBrush = tip
        s.activeTool.mouseDown(event(source, modifiers: .option), s)
        stroke(s, from: target)
        try checkHistory(s, before: .zero, expected: donor)
    }

    @Test(arguments: [false, true])
    func smudgeTransfersSignedLivePickup(_ merged: Bool) throws {
        let s = session(.smudge, samples: [(start, donor)])
        s.options.paint.retouch = BrushSettings(diameter: 3, hardness: 1, spacing: 1 / 3)
        s.options.paint.retouch.smoothing = 0
        s.options.paint.retouchStrength = 1
        s.options.paint.retouchSampleAllLayers = merged
        stroke(s, from: start, to: target)
        try checkHistory(s, before: .zero, expected: donor)
    }

    @Test(arguments: [ToolID.blur, .sharpen])
    func kernelUsesSignedFloatSamples(_ id: ToolID) throws {
        let base = id == .blur ? SIMD4<Float>.zero : SIMD4(0.25, 0.25, 0.25, 1)
        let s = session(id, base: base, samples: [(target, donor)])
        s.options.paint.retouch = BrushSettings(diameter: 3, hardness: 1)
        s.options.paint.retouchStrength = 1
        stroke(s, from: target)
        let low = donor * 0.25 + base * 0.75
        let expected = id == .blur ? low : donor + (donor - low) * 2
        try checkHistory(s, before: donor, expected: expected)
    }

    @Test func spotHealingKeepsSignedBoundaryColor() throws {
        let color = donor * 0.5
        let defect = SIMD4<Float>(0.1, 0.2, 0.3, 0.5)
        let s = session(.spotHealing, base: color, samples: [(target, defect)])
        s.options.paint.healing = BrushSettings(diameter: 3, hardness: 1)
        var selection = GrayBuffer(size: size)
        selection[target.x, target.y] = 255
        s.setSelection(Selection(mask: selection), name: "Select")
        stroke(s, from: target)
        try checkHistory(s, before: defect, expected: color, previousSteps: 2)
        #expect(pixel(s, start) == color)
    }

    @Test(arguments: [ToolID.dodge, .burn, .sponge])
    func tonalToolsKeepExtendedColor(_ id: ToolID) throws {
        let s = session(id, base: donor * 0.5, locked: true)
        s.options.paint.toning = BrushSettings(diameter: 3, hardness: 1)
        s.options.paint.toningExposure = 0.5
        s.options.paint.toneRange = .highlights
        s.options.paint.spongeMode = .saturate
        stroke(s, from: target)
        let result = pixel(s, target), before = donor * 0.5
        #expect(result.x > 1)
        #expect(result.y < 0)
        #expect(result.w == before.w)
        switch id {
        case .dodge: #expect(result.x > before.x)
        case .burn: #expect(result.x < before.x)
        case .sponge:
            let luma = SIMD3<Float>(0.299, 0.587, 0.114)
            #expect(abs((result.x - before.x) * luma.x + (result.y - before.y) * luma.y
                        + (result.z - before.z) * luma.z) < 0.0001)
        default: break
        }
        try checkHistory(s, before: before, expected: result)
    }

    @Test(arguments: [false, true])
    func bucketSeparatesColorsThatRoundToTheSameHalf(_ merged: Bool) throws {
        let near = SIMD4<Float>(4096, donor.y, donor.z, donor.w)
        let s = session(.paintBucket, base: near, samples: [(target, donor)])
        s.foregroundColor = .white
        s.options.paint.fillSampleAllLayers = merged
        s.options.paint.fillTolerance = 0
        s.options.paint.fillAntiAlias = false
        stroke(s, from: target)
        try checkHistory(s, before: donor, expected: RGBA.white.premultiplied)
        #expect(pixel(s, start) == near)
    }

    @Test(arguments: [false, true])
    func eyedropperRetainsSignedTranslucentColor(_ merged: Bool) {
        let s = session(.eyedropper, base: donor * 0.5)
        s.options.paint.eyedropperSampleAllLayers = merged
        stroke(s, from: target)
        #expect(s.foregroundColor.simd == SIMD4(donor.x, donor.y, donor.z, 0.5))
        #expect(s.history.entries.count == 1)
    }

    @Test func colorReplacementKeepsSignedLuminance() throws {
        let before = SIMD4<Float>(-1.375, -0.875, -0.5, 0.5)
        let s = session(.colorReplacement, base: before)
        s.foregroundColor = RGBA(r: 1, g: 0.125, b: 0.5)
        s.options.paint.colorReplacement.brush = BrushSettings(diameter: 3, hardness: 1)
        stroke(s, from: target)
        let after = pixel(s, target)
        #expect(after != before)
        #expect(after.x < 0 && after.y < 0 && after.z < 0)
        let luma = SIMD3<Float>(0.3, 0.59, 0.11)
        #expect(abs((after.x - before.x) * luma.x + (after.y - before.y) * luma.y
                    + (after.z - before.z) * luma.z) < 0.000001)
        try checkHistory(s, before: before, expected: after)
    }

    @Test(arguments: [false, true])
    func mixerLoadsSignedTranslucentColor(_ merged: Bool) throws {
        let color = donor * 0.5
        let s = session(.mixerBrush, samples: [(start, color)])
        s.options.paint.mixerBrush.brush = BrushSettings(diameter: 1, hardness: 1)
        s.options.paint.mixerBrush.sampleAllLayers = merged
        stroke(s, from: start, modifiers: .option)
        let load = try #require(PaintTools.mixerBrushLoad(in: s))
        #expect(load.color(foreground: s.foregroundColor).premultiplied == color)
        #expect(s.history.entries.count == 1)
        s.options.paint.mixerBrush.brush = BrushSettings(diameter: 3, hardness: 1)
        s.options.paint.mixerBrush.wet = 0
        s.options.paint.mixerBrush.load = 1
        stroke(s, from: target)
        try checkHistory(s, before: .zero, expected: color)
    }

    @Test func backgroundEraserScalesTheNativePixel() throws {
        let color = donor * 0.5
        let s = session(.backgroundEraser, base: color)
        s.options.paint.backgroundEraser.brush = BrushSettings(diameter: 3, hardness: 1)
        s.options.paint.backgroundEraser.sampling = .once
        var selection = GrayBuffer(size: size)
        selection[target.x, target.y] = 128
        s.setSelection(Selection(mask: selection), name: "Select")
        stroke(s, from: target)
        try checkHistory(s, before: color, expected: color * (1 - Float(128) / 255), previousSteps: 2)
        #expect(pixel(s, start) == color)
    }

    @Test func redEyeKeepsExtendedColorAndAlpha() throws {
        let before = SIMD4<Float>(10, -2, -3, 0.5)
        let s = session(.redEye, base: before, locked: true)
        s.options.paint.redEyeDarkenAmount = 0
        stroke(s, from: target)
        try checkHistory(s, before: before, expected: SIMD4(-1.3, -1.3, -1.3, 0.5), tolerance: 0.000001)
    }

    @Test(arguments: [false, true])
    func gradientCompositesOverNativeFloatBase(_ large: Bool) throws {
        let before = donor * 0.5
        let canvas = large ? IntSize(width: 512, height: 320) : size
        let s = session(.gradient, base: before, locked: true, canvas: canvas)
        s.foregroundColor = RGBA(r: 0.1654321, g: 0.3123456, b: 0.7654321)
        s.backgroundColor = s.foregroundColor
        s.options.paint.gradientDither = false
        s.options.paint.gradientOpacity = 0.25
        stroke(s, from: start, to: IntPoint(x: 43, y: 20))
        let color = s.foregroundColor.simd
        let expected = SIMD4(color.x * 0.125 + before.x * 0.75, color.y * 0.125 + before.y * 0.75,
                             color.z * 0.125 + before.z * 0.75, before.w)
        try checkHistory(s, before: before, expected: expected, tolerance: 0.000001)
    }

    @Test(arguments: [false, true])
    func gradientEvaluatesAnOffGridStop(_ large: Bool) throws {
        let canvas = large ? IntSize(width: 512, height: 320) : size
        let s = session(.gradient, canvas: canvas)
        let low: Float = 0.0475, high: Float = 0.0477
        s.options.paint.gradientPreset = .custom
        s.options.paint.customGradient = Gradient(stops: [
            .init(location: 0, color: .black),
            .init(location: low, color: .black),
            .init(location: high, color: .white),
            .init(location: 1, color: .white),
        ])
        s.options.paint.gradientDither = false
        stroke(s, from: start, to: IntPoint(x: 41, y: 20))
        let v = Float((1.0 / 21 - Double(low)) / (Double(high) - Double(low)))
        try checkHistory(s, before: .zero, expected: SIMD4(v, v, v, 1), tolerance: 0.00005)
    }

    @Test func patternCaptureAndStampKeepNativeFloatSamples() throws {
        let sample = donor * 0.5
        let source = session(.patternStamp, samples: [(start, sample)])
        let defaults = TestDefaults.make("tests.float32Pattern")
        _ = try #require(source.definePattern(named: "Float32", into: PatternPresetStore(defaults: defaults)))
        let s = session(.patternStamp)
        s.app.patternStore = PatternPresetStore(defaults: defaults)
        s.options.paint.patternStamp = BrushSettings(diameter: 3, hardness: 1)
        s.options.paint.patternStampAligned = false
        stroke(s, from: target)
        try checkHistory(s, before: .zero, expected: sample)
    }

    @Test func redEyeUsesUnquantizedPupilWeight() throws {
        let before = SIMD4<Float>(2, 1.4, -0.125, 0.5)
        let s = session(.redEye, base: before)
        s.options.paint.redEyeDarkenAmount = 0
        stroke(s, from: target)
        let excess = Double(before.x) - Double(before.y)
        let weight = 6 * (excess / Double(before.x) - 0.24)
        let gray = (Double(before.y) + Double(before.z)) * 0.5 + excess * 0.1
        let expected = SIMD4<Double>(before) * (1 - weight) + SIMD4(gray, gray, gray, Double(before.w)) * weight
        try checkHistory(s, before: before, expected: SIMD4<Float>(expected), tolerance: 0.000001)
    }

    @Test(arguments: [ToolID.cloneStamp, .healingBrush])
    func stampsRespectSelectionAndTransparencyLock(_ id: ToolID) throws {
        let source = IntPoint(x: 38, y: 20)
        let before = SIMD4<Float>(0, 0, 0, 0.5)
        let s = session(id, base: before, samples: [(source, donor * 0.5)], locked: true)
        let tip = BrushSettings(diameter: 3, hardness: 1)
        s.options.paint.cloneStamp = tip
        s.options.paint.healingBrush = tip
        s.options.paint.healingBrushMode = .replace
        var selection = GrayBuffer(size: size)
        selection[target.x, target.y] = 128
        s.setSelection(Selection(mask: selection), name: "Select")
        s.activeTool.mouseDown(event(source, modifiers: .option), s)
        stroke(s, from: target)
        let weight = (id == .cloneStamp ? Float(0.25) : 0.5) * (Float(128) / 255)
        let expected = SIMD4(donor.x * weight, donor.y * weight, donor.z * weight, before.w)
        try checkHistory(s, before: before, expected: expected, previousSteps: 2)
        #expect(pixel(s, start) == before)
    }

    @Test(arguments: [ToolID.cloneStamp, .healingBrush, .paintBucket, .backgroundEraser, .gradient])
    func maskTargetsUseByteCoverageAndPreserveTheRaster(_ id: ToolID) throws {
        let s = session(id, base: donor * 0.5)
        let source = IntPoint(x: 38, y: 20)
        let layer = try #require(s.document.activeLayerID)
        s.perform("Add Mask") { d in
            d.updateLayer(layer) {
                var mask = LayerMask(size: size)
                mask.buffer[source.x, source.y] = 192
                mask.buffer[target.x, target.y] = 64
                $0.mask = mask
            }
        }
        s.paintTarget = .mask
        var selection = GrayBuffer(size: size)
        selection[target.x, target.y] = 128
        s.setSelection(Selection(mask: selection), name: "Select")
        let tip = BrushSettings(diameter: 3, hardness: 1)
        s.options.paint.cloneStamp = tip
        s.options.paint.healingBrush = tip
        s.options.paint.healingBrushMode = .replace
        s.options.paint.backgroundEraser.brush = tip
        s.foregroundColor = .white
        s.backgroundColor = .white
        s.options.paint.gradientDither = false
        if id == .cloneStamp || id == .healingBrush {
            s.activeTool.mouseDown(event(source, modifiers: .option), s)
        }
        stroke(s, from: target, to: id == .gradient ? IntPoint(x: 42, y: 20) : nil)
        let ink: Double
        switch id {
        case .cloneStamp, .healingBrush: ink = 192
        case .backgroundEraser: ink = 0
        default: ink = 255
        }
        let expected = UInt8((64 + (ink - 64) * 128 / 255).rounded())
        #expect(s.document.activeLayer?.mask?.buffer[target.x, target.y] == expected)
        #expect(s.document.activeLayer?.mask?.buffer[start.x, start.y] == 255)
        #expect(pixel(s, target) == donor * 0.5)
        try #require(s.history.entries.count == 4)
        s.undo()
        #expect(s.document.activeLayer?.mask?.buffer[target.x, target.y] == 64)
        s.redo()
        #expect(s.document.activeLayer?.mask?.buffer[target.x, target.y] == expected)
    }

    @Test(arguments: [PixelFormat.rgba8, .rgba16u, .rgba16f])
    func boundedToningUsesTheLegacyTransfer(_ format: PixelFormat) throws {
        var layer = Layer.pixels("Target", format: format)
        layer.withPixels {
            $0.surface.fill(premultiplied: SIMD4(0.23, 0.34, 0.71, 1), in: IntRect(size: size))
        }
        let s = EditorSession(document: Document(size: size, pixelFormat: format, layers: [layer]),
                              name: "Bounded toning", app: AppModel())
        s.setActiveTool(.burn)
        s.options.paint.toning = BrushSettings(diameter: 3, hardness: 1)
        s.options.paint.toningExposure = 0.5
        s.options.paint.toneRange = .midtones
        let before = pixel(s, target)
        let luma = 0.299 * Double(before.x) + 0.587 * Double(before.y) + 0.114 * Double(before.z)
        let power = 1 + 4 * luma * (1 - luma)
        stroke(s, from: target)
        let stored = pixel(s, target)
        for channel in 0..<3 {
            let expected = pow(Double(before[channel]), power)
            switch format {
            case .rgba8: #expect(Int((stored[channel] * 255).rounded()) == Int((expected * 255).rounded()))
            case .rgba16u:
                let word = s.document.activeLayer?.raster?.exact16Pixel(at: target)?[channel]
                #expect(Int(word ?? 0) == Int((expected * 65535).rounded()))
            default: #expect(stored[channel] == Float(Float16(expected)))
            }
        }
        try checkHistory(s, before: before, expected: stored)
    }

    @Test func exposureIsFiniteAtFloat32Limits() throws {
        let limit = Float.greatestFiniteMagnitude
        let before = SIMD4<Float>(limit, limit * 0.5, -limit, 1)
        let s = session(.dodge, base: before)
        s.options.paint.toning = BrushSettings(diameter: 3, hardness: 1)
        s.options.paint.toningExposure = 1
        s.options.paint.toneRange = .highlights
        stroke(s, from: target)
        try checkHistory(s, before: before, expected: SIMD4(limit, limit, -limit, 1))
        s.setActiveTool(.burn)
        stroke(s, from: target)
        #expect(pixel(s, target) == SIMD4(limit * 0.5, limit * 0.5, -limit * 0.5, 1))
    }

    @Test func grayscaleFloatPaintingKeepsBoundedTone() {
        let value: Float = 0.3123456
        var layer = Layer.pixels("Gray", format: .rgba32f)
        layer.withPixels {
            $0.surface.fill(premultiplied: SIMD4(value, value, value, 1), in: IntRect(size: size))
        }
        var document = Document(size: size, pixelFormat: .rgba32f, layers: [layer])
        document.convertColorMode(to: .grayscale, depth: .thirtyTwo)
        let s = EditorSession(document: document, name: "Float32 gray reference", app: AppModel())
        s.setActiveTool(.burn)
        s.options.paint.toning = BrushSettings(diameter: 3, hardness: 1)
        let v = Double(pixel(s, target).x)
        let expected = Float(pow(v, 1 + 4 * v * (1 - v)))
        stroke(s, from: target)
        // The legacy Float32 luma, exponent and delta each round before writeback.
        #expect(abs(pixel(s, target).x - expected) <= 2 * expected.ulp)
    }

    enum Repair: CaseIterable { case remove, fill, normalPatch, contentAwarePatch }

    @Test(arguments: Repair.allCases)
    func repairKeepsSignedTranslucentDonor(_ method: Repair) throws {
        let color = donor * 0.5
        let defect = SIMD4<Float>(0.1, 0.2, 0.3, 0.5)
        let id: ToolID = method == .remove ? .remove : .patch
        let s = session(id, base: color, samples: [(target, defect)])
        s.options.contentAware.color = 0
        if method != .remove {
            let area = IntRect(x: 17, y: 16, width: 9, height: 9)
            s.setSelection(Selection(rect: area, canvas: size), name: "Select")
        }
        switch method {
        case .remove:
            s.options.contentAware.removeDiameter = 12
            s.options.contentAware.removeAfterEachStroke = true
            stroke(s, from: target)
        case .fill:
            s.fillSelectionContentAware()
            s.endPendingToolEdits()
        case .normalPatch, .contentAwarePatch:
            s.options.contentAware.patchMode = method == .normalPatch ? .normal : .contentAware
            s.options.contentAware.patchTransparent = false
            stroke(s, from: target, to: IntPoint(x: 43, y: 20))
        }
        try checkHistory(s, before: defect, expected: color, previousSteps: method == .remove ? 1 : 2,
                         tolerance: 0.00001)
    }

    private func session(_ id: ToolID, base: SIMD4<Float> = .zero,
                         samples: [(IntPoint, SIMD4<Float>)] = [], locked: Bool = false,
                         canvas: IntSize? = nil) -> EditorSession {
        let size = canvas ?? size
        var pixels = [SIMD4<Float>](repeating: base, count: size.width * size.height)
        for (point, value) in samples { pixels[point.y * size.width + point.x] = value }
        var raster = RasterContent(format: .rgba32f)
        pixels.withUnsafeBufferPointer { raster.writeFloatPixels($0, stride: size.width, in: IntRect(size: size)) }
        var layer = Layer(name: "Paint", content: .pixels(raster))
        if locked { layer.locks.insert(.transparency) }
        let document = Document(size: size, pixelFormat: .rgba32f, layers: [layer])
        let s = EditorSession(document: document, name: "Float32 paint", app: AppModel())
        s.setActiveTool(id)
        return s
    }

    private func event(_ point: IntPoint, modifiers: ToolModifiers = []) -> ToolEvent {
        ToolEvent(location: point.cgPoint + CGPoint(x: 0.5, y: 0.5), modifiers: modifiers)
    }

    private func stroke(_ s: EditorSession, from: IntPoint, to: IntPoint? = nil, modifiers: ToolModifiers = []) {
        let tool = s.activeTool
        tool.mouseDown(event(from, modifiers: modifiers), s)
        if let to { tool.mouseDragged(event(to), s) }
        tool.mouseUp(event(to ?? from), s)
        s.endPendingToolEdits()
    }

    private func pixel(_ s: EditorSession, _ p: IntPoint) -> SIMD4<Float> {
        s.document.activeLayer?.raster?.pixel(atDocument: p) ?? .zero
    }

    private func checkHistory(_ s: EditorSession, before: SIMD4<Float>, expected: SIMD4<Float>,
                              previousSteps: Int = 1, tolerance: Float = 0) throws {
        let result = pixel(s, target)
        for channel in 0..<4 { #expect(abs(result[channel] - expected[channel]) <= tolerance) }
        try #require(s.history.entries.count == previousSteps + 1)
        s.undo()
        #expect(pixel(s, target) == before)
        s.redo()
        #expect(pixel(s, target) == result)
    }
}
