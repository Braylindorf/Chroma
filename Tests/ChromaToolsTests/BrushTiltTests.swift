import ChromaCore
import CoreGraphics
import CryptoKit
import Foundation
import Testing
@testable import ChromaTools

/// The tip's angle and roundness under a tilted pen, in every storage the brush writes.
extension PaintBrushTests {
    // MARK: Switched off

    enum Storage: String, CaseIterable, Sendable {
        case rgb8, rgb16, half, rgb32, gray16, lab16, mask8, mask16, cmyk8, cmyk16

        var isInk: Bool { self == .cmyk8 || self == .cmyk16 }
    }

    /// What strokes with set tips and a tilting pen store while the tilt switches are off.
    private static let recorded: [Storage: String] = [
        .rgb8: "12e2a5cd63ce1cec", .rgb16: "1ff8ca0e965594b4", .half: "b4b5402da418d297", .rgb32: "f6d7effae5a24221",
        .gray16: "1ff8ca0e965594b4", .lab16: "1ff8ca0e965594b4", .mask8: "5d33306d941b4f85", .mask16: "bbd76f32b066d191",
        .cmyk8: "5cca056e9d418437", .cmyk16: "f764d9c3460bc489"
    ]

    @Test(arguments: Storage.allCases) func strokesWithoutTiltDynamicsKeepTheirPixels(_ storage: Storage) throws {
        let digest = try Self.paintedDigest(storage, tilted: true)
        #expect(digest == Self.recorded[storage], "\(storage.rawValue)")
    }

    private static func paintedDigest(_ storage: Storage, tilted: Bool) throws -> String {
        var hash = SHA256()
        for (tool, mode) in [(ToolID.brush, EraserMode.brush), (.pencil, .brush), (.eraser, .block), (.eraser, .brush)] {
            let ctx = try context(storage)
            ctx.options.paint.eraserMode = mode
            for tip in [\PaintOptions.brush, \.pencil, \.eraser] {
                ctx.options.paint[keyPath: tip] = BrushSettings(diameter: 19, hardness: 0.6, spacing: 0.23)
                ctx.options.paint[keyPath: tip].angle = 31.5
                ctx.options.paint[keyPath: tip].roundness = 0.37
                ctx.options.paint[keyPath: tip].flow = 0.7
            }
            paintStroke(storage.isInk ? ToolFactory.makeCMYK(tool) : ToolFactory.make(tool), ctx, tilted: tilted)
            #expect(ctx.actions.count == 1 && ctx.messages.isEmpty, "\(storage.rawValue) \(tool.rawValue): \(ctx.messages)")
            hash.update(data: bytes(ctx))
        }
        return hash.finalize().prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    static func context(_ storage: Storage, size: IntSize = IntSize(width: 160, height: 120)) throws -> MockToolContext {
        let document: Document
        switch storage {
        case .cmyk8, .cmyk16:
            var ink = Document(size: size, inkFormat: storage == .cmyk8 ? .cmyk8 : .cmyk16, profile: try .generic())
            let maximum = try #require(ink.foregroundInk).alpha
            ink.updateLayer(try #require(ink.activeLayerID)) {
                $0.withInks { $0.fill(IntRect(x: 0, y: 0, width: 90, height: 120),
                                      with: CMYKSample(ink: SIMD4(maximum / 3, maximum / 7, maximum / 2, 0), alpha: maximum)) }
            }
            document = ink
        default:
            let format: PixelFormat = switch storage {
            case .rgb8, .mask8: .rgba8
            case .half: .rgba16f
            case .rgb32: .rgba32f
            default: .rgba16u
            }
            var pixels = Document(size: size, pixelFormat: format, background: nil)
            if storage == .gray16 { pixels.colorMode = .grayscale }
            if storage == .lab16 { pixels.colorMode = .lab }
            pixels.updateLayer(try #require(pixels.activeLayerID)) { layer in
                layer.withPixels { $0.surface.write(PixelBuffer(width: 90, height: 120, fill: RGBA(white: 0.55, a: 0.8)), at: .zero) }
                if storage == .mask8 || storage == .mask16 { layer.mask = LayerMask(size: size, fill: 90) }
                if storage == .mask16 { layer.mask?.promoteTo16Bit() }
            }
            document = pixels
        }
        let ctx = MockToolContext(document)
        ctx.foregroundColor = RGBA(r: 0.8, g: 0.3, b: 0.1)
        ctx.backgroundColor = RGBA(r: 0.2, g: 0.5, b: 0.9)
        if storage == .mask8 || storage == .mask16 { ctx.paintTarget = .mask }
        return ctx
    }

    /// A bend with changing pressure and, when `tilted`, a pen that leans further and turns as it goes.
    static func paintStroke(_ tool: any Tool, _ ctx: MockToolContext, tilted: Bool, lean: Double = 0.9) {
        let count = 14
        for index in 0...count {
            let t = Double(index) / Double(count)
            let turn = 0.4 + 2.3 * t
            let event = ToolEvent(location: CGPoint(x: 22.3 + 110 * t, y: 60 + 34 * sin(t * 5)), pressure: Float(0.55 + 0.4 * t),
                                  tilt: tilted ? CGPoint(x: cos(turn) * lean * t, y: sin(turn) * lean * t) : .zero,
                                  timestamp: t, isTablet: true)
            switch index {
            case 0: tool.mouseDown(event, ctx)
            case count: tool.mouseUp(event, ctx)
            default: tool.mouseDragged(event, ctx)
            }
        }
    }

    /// Every stored byte of the painted layer, or of the mask being painted.
    static func bytes(_ ctx: MockToolContext) -> Data {
        guard let layer = ctx.document.activeLayer else { return Data() }
        var data = Data()
        if ctx.paintTarget == .mask, let mask = layer.mask {
            if let words = mask.wordBuffer { words.data.withUnsafeBytes { data.append(contentsOf: $0) } }
            else { data.append(contentsOf: mask.buffer.data) }
        } else if let inks = layer.inkRaster {
            for y in 0..<ctx.document.size.height {
                for x in 0..<ctx.document.size.width {
                    let sample = inks.sample(at: IntPoint(x: x, y: y))
                    for value in [sample.ink.x, sample.ink.y, sample.ink.z, sample.ink.w, sample.alpha] {
                        withUnsafeBytes(of: value) { data.append(contentsOf: $0) }
                    }
                }
            }
        } else if let raster = layer.raster {
            for (coord, tile) in raster.surface.tiles.sorted(by: { ($0.key.y, $0.key.x) < ($1.key.y, $1.key.x) }) {
                data.append(Data("tile \(coord.x) \(coord.y) ".utf8))
                tile.withUnsafeBytes { data.append(contentsOf: $0) }
            }
        }
        return data
    }

    // MARK: Tip geometry

    /// The painted shape of one dab: which way its long axis points (degrees, half a turn is the same tip) and its
    /// short side over its long side, from the second moments of the pixels it covers.
    private func dab(tilt: CGPoint, angle: Double = 20, roundness: Double = 0.5, _ change: (inout BrushSettings) -> Void = { _ in },
                     id: ToolID = .brush, tablet: Bool = true) throws -> (angle: Double, roundness: Double) {
        let ctx = MockToolContext(width: 128, height: 128)
        let tip = id == .pencil ? \PaintOptions.pencil : \.brush
        ctx.options.paint[keyPath: tip] = BrushSettings(diameter: 80, hardness: 1)
        ctx.options.paint[keyPath: tip].angle = angle
        ctx.options.paint[keyPath: tip].roundness = roundness
        ctx.options.paint[keyPath: tip].tiltControlsAngle = true
        change(&ctx.options.paint[keyPath: tip])
        click(try #require(PaintTools.make(id)), ToolEvent(location: CGPoint(x: 64.5, y: 64.5), tilt: tilt, isTablet: tablet), ctx)
        var xx = 0.0, yy = 0.0, xy = 0.0
        for y in 0..<128 {
            for x in 0..<128 {
                let w = Double(ctx.pixel(x, y).w), dx = Double(x) - 64, dy = Double(y) - 64
                xx += w * dx * dx; yy += w * dy * dy; xy += w * dx * dy
            }
        }
        let spread = hypot(xx - yy, 2 * xy), sum = xx + yy
        return (atan2(2 * xy, xx - yy) / 2 * 180 / .pi, ((sum - spread) / (sum + spread)).squareRoot())
    }

    private func tilt(_ degrees: Double, _ lean: Double) -> CGPoint {
        CGPoint(x: cos(degrees * .pi / 180) * lean, y: sin(degrees * .pi / 180) * lean)
    }

    private func apart(_ a: Double, _ b: Double) -> Double { abs((a - b).remainder(dividingBy: 180)) }

    /// A leaning pen points the tip's long axis the way it leans. Leaning the opposite way is the same tip.
    @Test(arguments: [0.0, 33, 90, 137, 180, 225, 290, 359], [ToolID.brush, .pencil])
    func tipPointsTheWayThePenLeans(_ direction: Double, _ id: ToolID) throws {
        for lean in [0.4, 1] {
            let tip = try dab(tilt: tilt(direction, lean), id: id)
            #expect(apart(tip.angle, direction) < 1.5, "\(tip)")
            #expect(abs(tip.roundness - 0.5) < 0.02, "the angle switch leaves the roundness alone: \(tip)")
        }
    }

    /// The set angle holds while the pen is upright, and the tip turns from there without jumping.
    @Test func turningStartsFromTheSetAngle() throws {
        for direction in stride(from: 0.0, to: 360, by: 45) {
            #expect(apart(try dab(tilt: tilt(direction, 0.02)).angle, 20) < 3, "\(direction)")
            var last = 20.0
            for lean in stride(from: 0.01, through: 0.4, by: 0.01) {
                let angle = BrushTipPose(settings { $0.angle = 20; $0.tiltControlsAngle = true }, tilt: tilt(direction, lean)).angle
                #expect(apart(angle, last) <= 7, "from \(last) to \(angle) at \(lean) toward \(direction)")
                last = angle
            }
            #expect(apart(last, direction) <= 0.5)
        }
    }

    @Test func tipFlattensAsThePenLeans() throws {
        func roundness(_ lean: Double, set: Double = 0.8) throws -> Double {
            let tip = try dab(tilt: tilt(70, lean), roundness: set) { $0.tiltControlsAngle = false; $0.tiltControlsRoundness = true }
            #expect(apart(tip.angle, 20) < 1.5, "the roundness switch leaves the angle alone: \(tip)")
            return tip.roundness
        }
        var last = try roundness(0)
        #expect(abs(last - 0.8) < 0.02)
        for lean in [0.2, 0.4, 0.6, 0.8, 1] {
            let next = try roundness(lean)
            #expect(next < last - 0.05, "\(lean): \(next) after \(last)")
            last = next
        }
        #expect(last > 0.04 && last < 0.12)
        // A corner reading past the circle is as far over as a pen goes, and the tip keeps its least roundness.
        let corner = BrushTipPose(settings { $0.roundness = 0.03; $0.tiltControlsRoundness = true }, tilt: CGPoint(x: 1, y: 1))
        #expect(corner.roundness == 0.01)
    }

    /// Both switches on, a mouse and an upright pen paint exactly what they paint with both off.
    @Test(arguments: Storage.allCases) func anUprightPenAndAMousePaintTheSetTip(_ storage: Storage) throws {
        for tool in [ToolID.brush, .pencil, .eraser] {
            func painted(_ on: Bool) throws -> Data {
                let ctx = try Self.context(storage)
                for tip in [\PaintOptions.brush, \.pencil, \.eraser] {
                    ctx.options.paint[keyPath: tip] = settings { $0.angle = 31.5; $0.roundness = 0.375; $0.tiltControlsAngle = on; $0.tiltControlsRoundness = on }
                }
                Self.paintStroke(storage.isInk ? ToolFactory.makeCMYK(tool) : ToolFactory.make(tool), ctx, tilted: false)
                return Self.bytes(ctx)
            }
            let same = try painted(true) == painted(false)
            #expect(same, "\(storage.rawValue) \(tool.rawValue)")
        }
    }

    /// With the switches on, a leaning pen changes the pixels in every storage, as one step.
    @Test(arguments: Storage.allCases) func leaningChangesTheStrokeEverywhere(_ storage: Storage) throws {
        for tool in [ToolID.brush, .pencil, .eraser] {
            func painted(tilted: Bool) throws -> Data {
                let ctx = try Self.context(storage)
                for tip in [\PaintOptions.brush, \.pencil, \.eraser] {
                    ctx.options.paint[keyPath: tip] = settings { $0.tiltControlsAngle = true; $0.tiltControlsRoundness = true }
                }
                Self.paintStroke(storage.isInk ? ToolFactory.makeCMYK(tool) : ToolFactory.make(tool), ctx, tilted: tilted)
                #expect(ctx.actions.count == 1)
                return Self.bytes(ctx)
            }
            let differs = try painted(tilted: true) != painted(tilted: false)
            #expect(differs, "\(storage.rawValue) \(tool.rawValue)")
        }
    }

    /// A stroke painted off the main thread gets the same tips as one painted on it.
    @Test(arguments: [Storage.rgb8, .half, .rgb32, .mask8]) func leaningStrokesMatchOnTheWorker(_ storage: Storage) throws {
        for id in [ToolID.brush, .pencil, .eraser] {
            func painted(_ rasterization: BrushTool.Rasterization) throws -> Data {
                let ctx = try Self.context(storage)
                for tip in [\PaintOptions.brush, \.pencil, \.eraser] {
                    ctx.options.paint[keyPath: tip] = settings { $0.tiltControlsAngle = true; $0.tiltControlsRoundness = true }
                }
                let tool = BrushTool(id: id, rasterization: rasterization)
                Self.paintStroke(tool, ctx, tilted: true)
                tool.commitPending(ctx)
                #expect(ctx.actions.count == 1)
                return Self.bytes(ctx)
            }
            let same = try painted(.worker) == painted(.synchronous)
            #expect(same, "\(storage.rawValue) \(id.rawValue)")
        }
    }

    /// Native inks cover the same pixels as an RGB layer under the same leaning stroke.
    @Test func inkStrokesLeanLikeRGBStrokes() throws {
        let size = IntSize(width: 160, height: 120)
        let ink = MockToolContext(Document(size: size, inkFormat: .cmyk16, profile: try .generic()))
        let rgb = MockToolContext(Document(size: size, pixelFormat: .rgba16u, background: nil))
        for ctx in [ink, rgb] {
            ctx.options.paint.brush = settings { $0.tiltControlsAngle = true; $0.tiltControlsRoundness = true }
            Self.paintStroke(ctx === ink ? ToolFactory.makeCMYK(.brush) : ToolFactory.make(.brush), ctx, tilted: true)
        }
        var painted = 0, worst: Float = 0
        for y in 0..<size.height {
            for x in 0..<size.width {
                let alpha = rgb.pixel(x, y).w
                let coverage = Float(try #require(ink.document.activeLayer?.inkRaster).sample(at: IntPoint(x: x, y: y)).alpha) / 65535
                worst = max(worst, abs(alpha - coverage))
                if alpha > 0 { painted += 1 }
            }
        }
        #expect(painted > 1000)
        #expect(worst < 0.0001)
    }

    /// The square eraser stays upright and square however the pen leans.
    @Test(arguments: [Storage.rgb8, .cmyk16]) func squareEraserIgnoresTilt(_ storage: Storage) throws {
        func erased(tilted: Bool) throws -> Data {
            let ctx = try Self.context(storage)
            ctx.options.paint.eraserMode = .block
            ctx.options.paint.eraser = settings { $0.tiltControlsAngle = true; $0.tiltControlsRoundness = true }
            let tool = storage.isInk ? ToolFactory.makeCMYK(.eraser) : ToolFactory.make(.eraser)
            Self.paintStroke(tool, ctx, tilted: tilted)
            #expect(ctx.actions.count == 1)
            #expect(tool.brushOutlineShape(ctx) == BrushOutlineShape(isSquare: true))
            return Self.bytes(ctx)
        }
        let same = try erased(tilted: true) == erased(tilted: false)
        #expect(same)
    }

    /// Stroke Path has no pen, so it paints the set tip.
    @Test func strokePathUsesTheSetTip() throws {
        func stroked(_ on: Bool) throws -> Data {
            let ctx = try Self.context(.rgb16)
            ctx.options.paint.brush = settings { $0.angle = 40; $0.roundness = 0.3; $0.tiltControlsAngle = on; $0.tiltControlsRoundness = on }
            let path = VectorPath(name: "Line", subpaths: [Subpath(anchors: [PathAnchor(CGPoint(x: 20, y: 20)), PathAnchor(CGPoint(x: 130, y: 90))])])
            PathOps.stroke(path, in: ctx, with: .brush)
            #expect(ctx.actions == ["Stroke Path"])
            return Self.bytes(ctx)
        }
        let same = try stroked(true) == stroked(false)
        #expect(same)
    }

    // MARK: Sampling

    /// Dabs between two device samples take the tilt between them, so the tip turns along the stroke.
    @Test func dabsBetweenSamplesLeanInBetween() throws {
        let set = settings { $0.diameter = 10; $0.spacing = 1; $0.smoothing = 0; $0.tiltControlsAngle = true; $0.tiltControlsRoundness = true }
        let start = BrushSample(ToolEvent(location: .zero, tilt: CGPoint(x: 1, y: 0), isTablet: true))
        var path = BrushPath(start: start, settings: set)
        var dabs = [start]
        path.line(to: BrushSample(ToolEvent(location: CGPoint(x: 100, y: 0), tilt: CGPoint(x: 0, y: 1), isTablet: true)), into: &dabs)
        let poses = dabs.map { BrushTipPose(set, tilt: $0.tilt) }
        #expect(poses.count == 11)
        #expect(poses.first?.angle == 0 && apart(poses[5].angle, 45) <= 0.5 && apart(poses[10].angle, 90) <= 0.5)
        for (a, b) in zip(poses, poses.dropFirst()) { #expect(apart(a.angle, b.angle) < 13 && a.angle != b.angle) }
        #expect(poses[5].roundness > poses[0].roundness)
    }

    /// A pen that reports no tilt as it lifts keeps the tip it was painting with.
    @Test func liftingThePenKeepsTheTip() {
        let set = settings { $0.tiltControlsAngle = true }
        let start = BrushSample(ToolEvent(location: .zero, pressure: 0.5, tilt: CGPoint(x: 0, y: 0.7), isTablet: true))
        var path = BrushPath(start: start, settings: set)
        var dabs = [start]
        path.accept(.finish(BrushSample(ToolEvent(location: CGPoint(x: 80, y: 0), pressure: 0, isTablet: true)), usePreviousPressure: true),
                    shape: .ellipse, into: &dabs)
        #expect(dabs.count > 5)
        #expect(dabs.allSatisfy { $0.tilt == start.tilt && $0.pressure == 0.5 })
    }

    /// Tilt changes the tip in whole degrees and percents, so a steady hand reuses the kernels it already has.
    @Test func tipsAreSharedInWholeSteps() {
        let set = settings { $0.angle = 31.5; $0.roundness = 0.6; $0.tiltControlsAngle = true; $0.tiltControlsRoundness = true }
        #expect(BrushTipPose(set, tilt: tilt(60.3, 0.5)) == BrushTipPose(set, tilt: tilt(60.5, 0.502)))
        #expect(BrushTipPose(set, tilt: tilt(60.3, 0.5)) != BrushTipPose(set, tilt: tilt(63, 0.5)))
        #expect(BrushTipPose(set, tilt: tilt(60.3, 0.5)) != BrushTipPose(set, tilt: tilt(60.3, 0.53)))
        var cache = BrushTipCache(settings: set, shape: .ellipse)
        func storage(_ tilt: CGPoint) -> UnsafeRawPointer? {
            let sample = BrushSample(ToolEvent(location: CGPoint(x: 50, y: 50), tilt: tilt, isTablet: true))
            return cache.footprint(sample).mask?.withUnsafeBytes(\.baseAddress)
        }
        #expect(storage(tilt(60.3, 0.5)) == storage(tilt(60.5, 0.502)))
        #expect(storage(tilt(60.3, 0.5)) != storage(tilt(90, 0.5)))
        // Every pose the pen can reach stays within the cache's budget.
        for i in 0..<4000 {
            _ = storage(tilt(Double(i) * 1.7, Double(i % 100) / 100))
            #expect(cache.cachedPixels <= BrushTipCache.budget)
        }
    }

    @Test func aBadTiltPaintsTheSetTip() {
        let set = settings { $0.angle = 12; $0.tiltControlsAngle = true; $0.tiltControlsRoundness = true }
        for bad in [CGPoint(x: Double.nan, y: 0.2), CGPoint(x: Double.infinity, y: -Double.infinity)] {
            let pose = BrushTipPose(set, tilt: bad)
            #expect(pose.angle == 12 && pose.roundness == set.roundness)
        }
    }

    // MARK: Outline

    /// The cursor outline is the tip under the pen, including its tilt.
    @Test func outlineFollowsTheTip() throws {
        for storage in [Storage.rgb8, .cmyk8] {
            let ctx = try Self.context(storage)
            let tool = storage.isInk ? ToolFactory.makeCMYK(.brush) : ToolFactory.make(.brush)
            #expect(tool.brushOutlineShape(ctx) == .circle)
            ctx.options.paint.brush = settings { $0.angle = 25; $0.roundness = 0.4 }
            #expect(tool.brushOutlineShape(ctx) == BrushOutlineShape(angle: 25, roundness: 0.4))
            ctx.options.paint.brush.tiltControlsAngle = true
            ctx.options.paint.brush.tiltControlsRoundness = true
            tool.mouseMoved(ToolEvent(location: CGPoint(x: 50, y: 50), tilt: tilt(80, 0.5), isTablet: true), ctx)
            let leaning = tool.brushOutlineShape(ctx)
            #expect(apart(leaning.angle, 80) <= 0.5)
            #expect(leaning.roundness < 0.3 && leaning.roundness > 0.1)
        }
        // A one-pixel Pencil paints a pixel whatever its settings.
        let ctx = MockToolContext()
        ctx.options.paint.pencil.roundness = 0.2
        let pencil = try #require(PaintTools.make(.pencil))
        #expect(pencil.brushOutlineShape(ctx) == .circle)
        ctx.options.paint.pencil.diameter = 12
        #expect(pencil.brushOutlineShape(ctx).roundness == 0.2)
        #expect(try #require(PaintTools.make(.eyedropper)).brushOutlineShape(ctx) == .circle)
    }

    private func settings(_ change: (inout BrushSettings) -> Void) -> BrushSettings {
        var result = BrushSettings(diameter: 24, hardness: 0.8, spacing: 0.1)
        result.roundness = 0.5
        change(&result)
        return result
    }
}
