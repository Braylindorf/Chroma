import ChromaCore
@testable import ChromaTestSupport
import ChromaTools
import Foundation
@testable import ChromaUI
import Testing

@MainActor @Suite(.serialized) struct FillEngineOptionsTests {
    private static let point = IntPoint(x: 17, y: 17)
    private static let hole = IntRect(x: 14, y: 14, width: 8, height: 8)
    nonisolated private static let modes = [ColorMode.rgb, .grayscale, .lab, .bitmap]
        .flatMap { mode in mode.supportedDepths.map { (mode, $0) } }

    @Test(arguments: [PixelFormat.rgba8, .rgba16u, .rgba32f], [false, true])
    func zeroOpacityPreservesSavedStateAndRedo(_ format: PixelFormat, mask: Bool) throws {
        let edits: [(String, (EditorSession) -> Void)] = [
            ("Fill", { $0.fillSelection(with: .black, opacity: 0) }),
            ("Stroke", { $0.strokeSelection(width: 1, color: .black, location: .inside, blendMode: .normal, opacity: 0) }),
            ("Fill with Pattern", { $0.fillSelection(with: self.solidPattern, opacity: 0) }),
        ]
        for (name, edit) in edits {
            let s = session(format: format, defect: 0.8, mask: mask)
            s.selectAll()
            s.markSavedAtCurrentState()
            s.newLayer()
            s.undo()
            if mask { s.paintTarget = .mask }
            try #require(!s.isDirty && s.history.canRedo)
            let history = s.history
            let layer = try #require(s.document.activeLayer)
            let surface = try #require(layer.raster?.surface)
            let bytes = surface.tiles.mapValues { $0.withUnsafeBytes { Data($0) } }
            edit(s)
            #expect(s.history.current.id == history.current.id, "\(name)")
            #expect(s.history.entries.map(\.id) == history.entries.map(\.id), "\(name)")
            #expect(!s.isDirty && s.history.canRedo, "\(name)")
            let after = try #require(s.document.activeLayer?.raster?.surface)
            #expect(after.storageRevision == surface.storageRevision, "\(name)")
            #expect(after.tiles.mapValues { $0.withUnsafeBytes { Data($0) } } == bytes, "\(name)")
            #expect(s.document.activeLayer?.mask?.revision == layer.mask?.revision, "\(name)")

            s.fillSelection(with: .black, opacity: 1)
            #expect(s.history.current.name == "Fill", "After \(name)")
            #expect(s.history.currentIndex == history.currentIndex + 1, "After \(name)")
            #expect(s.isDirty && !s.history.canRedo, "After \(name)")
            s.undo()
            #expect(s.history.current.id == history.current.id && !s.isDirty, "After \(name)")
        }
    }

    @Test(arguments: CMYKFormat.allCases)
    func zeroOpacityInkFillPreservesRedo(_ format: CMYKFormat) throws {
        let d = Document(size: IntSize(width: 8, height: 8), inkFormat: format, profile: try .generic())
        let s = EditorSession(document: d, name: "Ink Fill", app: AppModel(), viewDefaults: TestDefaults.make("ink-fill"))
        s.markSavedAtCurrentState()
        s.newLayer()
        s.undo()
        try #require(!s.isDirty && s.history.canRedo)
        let history = s.history
        let revision = try #require(s.document.activeLayer?.inkRaster?.revision)
        FillDialog.applyInkFill(.black, to: s, opacity: 0, preserve: false)
        #expect(s.history.entries.map(\.id) == history.entries.map(\.id))
        #expect(!s.isDirty && s.history.canRedo)
        #expect(s.document.activeLayer?.inkRaster?.revision == revision)
    }

    @Test(arguments: [50.0, 100, 137, 300])
    func scaledPatternRepeatsAcrossStorageTiles(_ percent: Double) throws {
        let size = IntSize(width: 270, height: 10)
        let s = session(size: size, format: .rgba32f)
        let pattern = ChromaCore.Pattern(name: "Checker", width: 2, height: 2, rgba8: Data([
            0, 0, 0, 255, 255, 255, 255, 255, 255, 255, 255, 255, 0, 0, 0, 255
        ]))
        s.fillSelection(with: pattern, scale: percent)
        let raster = try #require(s.document.activeLayer?.raster)
        for y in 0..<size.height {
            for x in 0..<size.width {
                let expected: Double
                if percent == 50 {
                    expected = 0.5
                } else {
                    // A two-pixel stripe filtered linearly is a triangular wave.
                    func stripe(_ i: Int) -> Double {
                        let center = (Double(i) + 0.5) * 100 / percent - 0.5
                        let phase = center - 2 * floor(center / 2)
                        return min(phase, 2 - phase)
                    }
                    let u = stripe(x), v = stripe(y)
                    expected = u * (1 - v) + v * (1 - u)
                }
                let pixel = raster.pixel(atDocument: IntPoint(x: x, y: y))
                #expect(abs(Double(pixel.x) - expected) < 0.000001)
                #expect(pixel.w == 1)
            }
        }
        #expect(s.history.entries.count == 2)
        s.undo()
        #expect(s.document.activeLayer?.raster?.surface.tiles.isEmpty == true)
        s.redo()
        #expect(s.document.activeLayer?.raster?.surface.storageRevision == raster.surface.storageRevision)
    }

    /// Each pixel of a reduced pattern is the plain average of everything it covers, across repeats and storage tiles.
    @Test(arguments: [71.0, 37, 4])
    func reducedPatternAveragesWhatEachPixelCovers(_ percent: Double) throws {
        let size = IntSize(width: 264, height: 9), tile = IntSize(width: 3, height: 5)
        let bytes = (0..<tile.area).flatMap { [UInt8($0 * 17), UInt8(255 - $0 * 11), UInt8($0 * 59 % 256), UInt8(40 + $0 * 15)] }
        let pattern = ChromaCore.Pattern(name: "Uneven", width: tile.width, height: tile.height, rgba8: Data(bytes))
        let s = session(size: size, format: .rgba32f)
        s.fillSelection(with: pattern, scale: percent)
        let raster = try #require(s.document.activeLayer?.raster)
        /// The pattern columns or rows under one pixel, with how much of each is covered.
        func covered(_ pixel: Int) -> [(Int, Double)] {
            let start = Double(pixel) * 100 / percent, end = Double(pixel + 1) * 100 / percent
            return (Int(start)...Int(end)).map { ($0, max(0, min(end, Double($0 + 1)) - max(start, Double($0)))) }
        }
        for y in 0..<size.height {
            for x in 0..<size.width where x < 20 || x > 250 {
                var sum = SIMD4<Double>.zero, weight = 0.0
                for (row, high) in covered(y) {
                    for (column, wide) in covered(x) {
                        sum += SIMD4<Double>(pattern.premultipliedPixel(atX: column, y: row)) * (high * wide)
                        weight += high * wide
                    }
                }
                let difference = SIMD4<Double>(raster.pixel(atDocument: IntPoint(x: x, y: y))) - sum / weight
                #expect(max(difference.max(), -difference.min()) < 0.000002, "\(x), \(y)")
            }
        }
    }

    @Test func enlargedExactPatternInterpolatesWordsWithoutByteRounding() throws {
        let size = IntSize(width: 8, height: 1)
        let s = session(size: size, format: .rgba16u)
        let a = SIMD4<UInt16>(12123, 3211, 59731, 65535)
        let b = SIMD4<UInt16>(31237, 32185, 19171, 65535)
        let pattern = ChromaCore.Pattern(name: "Native", size: IntSize(width: 2, height: 1), words: [a, b])
        s.fillSelection(with: pattern, scale: 300)
        let raster = try #require(s.document.activeLayer?.raster)
        let sample = try #require(raster.exact16Pixel(at: IntPoint(x: 2, y: 0)))
        let reference = (SIMD4<Double>(a) * 2 + SIMD4<Double>(b)) / 3
        for channel in 0..<4 { #expect(abs(Double(sample[channel]) - reference[channel]) <= 0.5) }
    }

    @Test(arguments: Self.modes)
    func patternMultiplyMatchesColorFillWithSoftCoverage(_ mode: ColorMode, _ depth: BitDepth) throws {
        let s = session(mode: mode, format: depth.pixelFormat, defect: 0.8, feather: 151)
        let plain = session(mode: mode, format: depth.pixelFormat, defect: 0.8, feather: 151)
        s.fillSelection(with: solidPattern, scale: 137, opacity: 0.4, blendMode: .multiply)
        plain.fillSelection(with: RGBA(white: 85.0 / 255), opacity: 0.4, blendMode: .multiply)
        #expect(pixel(s) == pixel(plain))
        #expect(pixel(s, at: .zero) == pixel(plain, at: .zero))
        let history = s.history.entries.count
        s.fillSelection(with: solidPattern, scale: 50, opacity: 0)
        #expect(s.history.entries.count == history)
    }

    @Test(arguments: Self.modes)
    func contentAwareBlendUsesOldPixelAndSoftCoverage(_ mode: ColorMode, _ depth: BitDepth) async throws {
        let s = session(mode: mode, format: depth.pixelFormat, defect: 0.8, feather: 151)
        let defaultFill = session(mode: mode, format: depth.pixelFormat, defect: 0.8, feather: 255)
        let before = pixel(s)
        defaultFill.fillSelectionContentAware()
        s.fillSelectionContentAware(opacity: 0.4, blendMode: .multiply)
        #expect(await eventually { s.contentAwareProgress == nil && defaultFill.contentAwareProgress == nil })
        let donor = pixel(defaultFill)
        let strength: Float = 0.4 * 151 / 255
        let candidate = before.x + (before.x * donor.x - before.x) * strength
        let expected = mode == .bitmap ? (candidate < 0.5 ? Float(0) : 1) : candidate
        let tolerance: Float = depth == .eight ? 1.0 / 255 : depth == .sixteen ? 2.0 / 65535 : 0.000001
        #expect(abs(pixel(s).x - expected) <= tolerance)
        #expect(s.history.current.name == "Content-Aware Fill" || mode == .bitmap)
        let after = pixel(s)
        s.fillSelectionContentAware(opacity: 0, blendMode: .screen)
        #expect(s.contentAwareProgress == nil)
        #expect(pixel(s) == after)
        if mode != .bitmap {
            #expect(s.history.entries.count == 2)
            s.undo()
            #expect(pixel(s) == before)
            s.redo()
            #expect(pixel(s) == after)
        }
    }

    @Test func defaultOptionsKeepNativeTileBytes() async throws {
        let implicit = session(format: .rgba16u, defect: 0.8, feather: 151)
        let explicit = session(format: .rgba16u, defect: 0.8, feather: 151)
        implicit.fillSelectionContentAware()
        explicit.fillSelectionContentAware(opacity: 1, blendMode: .normal)
        #expect(await eventually { implicit.contentAwareProgress == nil && explicit.contentAwareProgress == nil })
        try compareWords(implicit, explicit)
        // The opaque neutral donor is 32768. A 151/255 replacement by that donor
        // leaves 40786 on top of the original code 52428.
        let words = implicit.document.activeLayer?.raster?.exact16Pixel(at: Self.point)
        #expect(words?.x == 40786)
        implicit.fillSelection(with: solidPattern)
        explicit.fillSelection(with: solidPattern, scale: 100, opacity: 1, blendMode: .normal)
        try compareWords(implicit, explicit)
    }

    private func compareWords(_ a: EditorSession, _ b: EditorSession) throws {
        let lhs = try #require(a.document.activeLayer?.raster)
        let rhs = try #require(b.document.activeLayer?.raster)
        for y in 0..<a.document.size.height {
            for x in 0..<a.document.size.width {
                let p = IntPoint(x: x, y: y)
                #expect(lhs.exact16Pixel(at: p) == rhs.exact16Pixel(at: p))
            }
        }
    }

    @Test(arguments: [PixelFormat.rgba16f, .rgba32f])
    func contentAwareFloatKeepsExtendedRange(_ format: PixelFormat) async {
        let s = session(format: format, defect: 3, feather: 255)
        s.fillSelectionContentAware(opacity: 0.25)
        #expect(await eventually { s.contentAwareProgress == nil })
        #expect(abs(pixel(s).x - 2.375) < 0.000001)
    }

    @Test(arguments: [BitDepth.eight, .sixteen])
    func fillsRespectMaskDepthAndSoftCoverage(_ depth: BitDepth) async throws {
        let s = session(format: depth.pixelFormat, defect: 0.8, feather: 151, mask: true)
        let before = try #require(s.document.activeLayer?.mask)
        let original = before.coverage(atDocument: Self.point)
        s.fillSelectionContentAware(opacity: 0.4, blendMode: .multiply)
        #expect(await eventually { s.contentAwareProgress == nil })
        let after = try #require(s.document.activeLayer?.mask)
        let expected = original + (original * (128.0 / 255) - original) * (0.4 * 151 / 255)
        let maximum: Float = 65535
        let tolerance: Float = depth == .sixteen ? 1 : 128
        #expect(abs(Float(after.code(atDocument: Self.point)) - expected * maximum) <= tolerance)
        s.undo()
        #expect(s.document.activeLayer?.mask?.revision == before.revision)
        s.fillSelection(with: solidPattern, scale: 50, opacity: 0.4, blendMode: .multiply)
        let patternExpected = original + (original * (85.0 / 255) - original) * (0.4 * 151 / 255)
        let value = try #require(s.document.activeLayer?.mask?.code(atDocument: Self.point))
        #expect(abs(Float(value) - patternExpected * maximum) <= tolerance)
    }

    @Test(arguments: [PixelFormat.rgba8, .rgba16u, .rgba16f, .rgba32f])
    func scaledPatternPreservesLockedAlpha(_ format: PixelFormat) {
        let s = session(format: format, defect: 0.8, feather: 151, locks: .transparency, alpha: 0.32)
        let original = pixel(s)
        s.fillSelection(with: solidPattern, scale: 137)
        #expect(pixel(s).w == original.w)
        #expect(pixel(s).x < original.x)
    }

    @Test(arguments: [PixelFormat.rgba8, .rgba16u, .rgba16f, .rgba32f])
    func fillAndStrokeKeepALockedLayersTransparency(_ format: PixelFormat) {
        let edits: [(EditorSession) -> Void] = [
            { $0.fillSelection(with: .black) }, { $0.strokeSelection(width: 6, color: .black, location: .inside) },
        ]
        for edit in edits {
            let s = session(format: format, defect: 0.8, feather: 255, locks: .transparency, alpha: 0.32)
            let original = pixel(s, at: Self.hole.origin)
            edit(s)
            let edited = pixel(s, at: Self.hole.origin)
            #expect(edited.w == original.w && edited.x < original.x)
            #expect(s.history.entries.count == 2)
        }
    }

    @Test(arguments: CMYKFormat.allCases)
    func scaledPatternsAreRefusedOnNativeCMYKPlates(_ format: CMYKFormat) throws {
        let size = IntSize(width: 16, height: 16)
        let d = Document(size: size, inkFormat: format, profile: try .generic())
        let app = AppModel()
        let defaults = TestDefaults.make("fill-cmyk")
        app.profileLibrary = ProfileLibrary(settings: ColorSettings(defaults: defaults), files: [])
        let s = EditorSession(document: d, name: "CMYK Fill Options", app: app, viewDefaults: defaults)
        s.fillSelection(with: solidPattern, scale: 50)
        #expect(s.statusMessage?.contains("native CMYK plates") == true)
        s.fillSelectionContentAware(opacity: 0.5)
        #expect(s.statusMessage?.contains("non-CMYK document") == true)
        #expect(s.history.entries.count == 1)
    }

    @Test func fillsAreRefusedOnHiddenOrLockedPixels() {
        let hidden = session(format: .rgba8, hidden: true)
        let locked = session(format: .rgba8, locks: .pixels)
        for s in [hidden, locked] {
            s.fillSelection(with: solidPattern, scale: 50)
            #expect(s.statusMessage != nil)
            s.fillSelectionContentAware(opacity: 0.5)
            #expect(s.history.entries.count == 1)
        }
    }

    @Test func screenUsesOldPixelInBothFillCommands() async {
        let s = session(format: .rgba32f, defect: 0.8, feather: 151)
        let weight: Float = 0.4 * 151 / 255
        let original = pixel(s).x
        s.fillSelection(with: solidPattern, scale: 300, opacity: 0.4, blendMode: .screen)
        let patternReference = original + weight * (85.0 / 255) * (1 - original)
        #expect(abs(pixel(s).x - patternReference) < 0.000001)
        s.undo()
        s.fillSelectionContentAware(opacity: 0.4, blendMode: .screen)
        #expect(await eventually { s.contentAwareProgress == nil })
        let contentAwareReference = original + weight * 0.5 * (1 - original)
        #expect(abs(pixel(s).x - contentAwareReference) < 0.000001)
    }

    private var solidPattern: ChromaCore.Pattern {
        ChromaCore.Pattern(name: "Gray", width: 1, height: 1, rgba8: Data([85, 85, 85, 255]))
    }

    private func pixel(_ s: EditorSession, at point: IntPoint = Self.point) -> SIMD4<Float> {
        s.document.activeLayer?.raster?.pixel(atDocument: point) ?? .zero
    }

    private func session(size: IntSize = IntSize(width: 48, height: 40), mode: ColorMode = .rgb,
                         format: PixelFormat, defect: Float? = nil, feather: UInt8? = nil,
                         mask: Bool = false, locks: LayerLocks = [], hidden: Bool = false, alpha: Float = 1) -> EditorSession {
        var d = Document(size: size, pixelFormat: format, background: nil)
        d.colorMode = mode
        if mode == .bitmap { d.bitDepth = .one }
        var layer = Layer.pixels("Texture", format: format)
        layer.locks = locks
        layer.isVisible = !hidden
        if let defect {
            let donor = d.constrainColor(RGBA(white: 0.5, a: alpha))
            let color = d.constrainColor(RGBA(white: defect, a: alpha))
            layer.withPixels {
                $0.surface.fill(premultiplied: donor.premultiplied, in: d.bounds)
                $0.surface.fill(premultiplied: color.premultiplied, in: Self.hole)
            }
        }
        if mask {
            let origin = IntPoint(x: 3, y: 4)
            var edited = LayerMask(size: size, fill: 128, origin: origin)
            for y in Self.hole.minY..<Self.hole.maxY {
                for x in Self.hole.minX..<Self.hole.maxX { edited.buffer[x - origin.x, y - origin.y] = 204 }
            }
            if format == .rgba16u { edited.promoteTo16Bit() }
            layer.mask = edited
        }
        if let feather {
            var selection = GrayBuffer(size: size)
            for y in Self.hole.minY..<Self.hole.maxY {
                for x in Self.hole.minX..<Self.hole.maxX { selection[x, y] = feather }
            }
            d.selection = Selection(mask: selection)
        }
        d.layers = [layer]
        d.setActiveLayer(layer.id)
        let app = AppModel()
        let defaults = TestDefaults.make("fill-engine")
        app.profileLibrary = ProfileLibrary(settings: ColorSettings(defaults: defaults), files: [])
        let s = EditorSession(document: d, name: "Fill Options", app: app, viewDefaults: defaults)
        if mask { s.paintTarget = .mask }
        return s
    }
}
