import ChromaCore
import CoreGraphics
import Testing
@testable import ChromaTools

@MainActor
@Suite struct PaintRetouchTests {
    @Test(arguments: [true, false])
    func cloneOffsetUsesCommittedLayerAndAlignment(_ aligned: Bool) throws {
        var image = PixelBuffer(width: 60, height: 20)
        image.setPixel(6, 6, paintRed.premultiplied)
        image.setPixel(7, 6, paintBlue.premultiplied)
        image.setPixel(16, 6, RGBA.white.premultiplied)
        let ctx = MockToolContext(Document(size: image.size, layers: [.pixels("Sample", buffer: image)]))
        let layer = try #require(ctx.document.activeLayerID)
        ctx.options.paint.cloneStamp = BrushSettings(diameter: 3, hardness: 1)
        ctx.options.paint.cloneAligned = aligned
        ctx.document.updateLayer(layer) {
            $0.withPixels {
                $0.write(PixelBuffer(width: 1, height: 1, fill: .black), atDocument: IntPoint(x: 6, y: 6))
            }
        }
        let clone = try #require(PaintTools.make(.cloneStamp))
        clone.mouseDown(paintEvent(6.5, 6.5, .option), ctx)
        clone.mouseUp(paintEvent(6.5, 6.5, .option), ctx)
        #expect(ctx.actions.isEmpty)
        #expect(clone.cursor(ctx) == .crosshair)
        click(clone, paintEvent(26.5, 6.5), ctx)
        #expect(ctx.color(26, 6) == paintRed)
        #expect(ctx.color(27, 6) == paintBlue)
        click(clone, paintEvent(36.5, 6.5), ctx)
        #expect(ctx.color(36, 6) == (aligned ? .white : .black))
        #expect(ctx.actions == ["Clone Stamp Tool", "Clone Stamp Tool"])
    }

    @Test func cloneSamplesMergedOnceAndDoesNotFeedBackDuringStroke() throws {
        var merged = PixelBuffer(width: 64, height: 16)
        merged.setPixel(4, 6, paintBlue.premultiplied)
        let ctx = MockToolContext(width: 64, height: 16)
        ctx.merged = merged
        ctx.options.paint.cloneSampleAllLayers = true
        ctx.options.paint.cloneStamp = BrushSettings(diameter: 2, hardness: 1, spacing: 0.5)
        ctx.options.paint.cloneStamp.smoothing = 0
        let clone = try #require(PaintTools.make(.cloneStamp))
        click(clone, paintEvent(4.5, 6.5, .option), ctx)
        clone.mouseDown(paintEvent(14.5, 6.5), ctx)
        clone.mouseDragged(paintEvent(24.5, 6.5), ctx)
        clone.mouseUp(paintEvent(24.5, 6.5), ctx)
        #expect(ctx.composites == 1)
        #expect(ctx.color(14, 6).b == 1)
        #expect(ctx.pixel(24, 6).w == 0)
        let mark = try #require(clone.overlay(ctx).last)
        if case .crosshair(let point) = mark {
            #expect(point == CGPoint(x: 14.5, y: 6.5))
        } else { Issue.record("Expected the translated clone source marker") }
    }

    @Test func healingRepairsDustWhileRetainingNearbyToneAndTexture() throws {
        var image = PixelBuffer(width: 64, height: 64)
        func clean(_ x: Int, _ y: Int) -> Float {
            0.35 + Float(x) / 500 + ((x + y).isMultiple(of: 2) ? 0.05 : 0)
        }
        for y in 0..<64 {
            for x in 0..<64 { image.setPixel(x, y, RGBA(white: clean(x, y)).premultiplied) }
        }
        for y in 29...31 {
            for x in 29...31 { image.setPixel(x, y, RGBA.black.premultiplied) }
        }
        let ctx = MockToolContext(Document(size: image.size, layers: [.pixels("Photo", buffer: image)]))
        ctx.options.paint.healing = BrushSettings(diameter: 13, hardness: 0.85)
        let tool = try #require(PaintTools.make(.spotHealing))
        click(tool, paintEvent(30.5, 30.5), ctx)
        #expect(abs(ctx.color(30, 30).r - clean(30, 30)) < 0.065)
        #expect(abs(ctx.color(30, 30).r - ctx.color(31, 30).r) > 0.02)
        #expect(ctx.pixel(25, 25) == image.pixel(25, 25))
        #expect(ctx.actions == ["Spot Healing Brush Tool"])
    }

    @Test func oversizedHealingTipFindsAClippedDonor() throws {
        var image = PixelBuffer(width: 16, height: 16, fill: RGBA(white: 0.5))
        image.setPixel(8, 8, RGBA.black.premultiplied)
        let ctx = MockToolContext(Document(size: image.size, layers: [.pixels("Dust", buffer: image)]))
        let tool = try #require(PaintTools.make(.spotHealing))
        click(tool, paintEvent(8.5, 8.5), ctx)
        #expect(ctx.color(8, 8).r > 0.45)
        #expect(ctx.actions == ["Spot Healing Brush Tool"])
    }

    @Test func blurAndSharpenApplyDifferentKernels() throws {
        var image = PixelBuffer(width: 32, height: 24, fill: RGBA(white: 0.25))
        image.setPixel(12, 12, RGBA(white: 0.6).premultiplied)
        let doc = Document(size: image.size, layers: [.pixels("Photo", buffer: image)])
        let blur = try #require(PaintTools.make(.blur))
        let blurring = MockToolContext(doc)
        blurring.options.paint.retouchStrength = 1
        click(blur, paintEvent(12.5, 12.5), blurring)
        #expect(blurring.color(12, 12).r < 0.4)
        #expect(blurring.color(13, 12).r > 0.25)
        let sharp = try #require(PaintTools.make(.sharpen))
        let sharpening = MockToolContext(doc)
        sharpening.options.paint.retouchStrength = 1
        click(sharp, paintEvent(12.5, 12.5), sharpening)
        #expect(sharpening.color(12, 12).r > image.color(12, 12).r)
        #expect(sharpening.color(13, 12).r < 0.25)
    }

    @Test func smudgeCarriesPigmentAndFingerPaintingStartsWithForeground() throws {
        var image = PixelBuffer(width: 32, height: 32, fill: paintBlue)
        for y in 0..<32 {
            for x in 0..<12 { image.setPixel(x, y, paintRed.premultiplied) }
        }
        let ctx = MockToolContext(Document(size: image.size, layers: [.pixels("Photo", buffer: image)]))
        ctx.options.paint.retouch = BrushSettings(diameter: 4, hardness: 1, spacing: 0.25)
        ctx.options.paint.retouch.smoothing = 0
        ctx.options.paint.retouchStrength = 1
        let tool = try #require(PaintTools.make(.smudge))
        tool.mouseDown(paintEvent(8.5, 12.5), ctx)
        tool.mouseDragged(paintEvent(18.5, 12.5), ctx)
        tool.mouseUp(paintEvent(19.5, 12.5), ctx)
        #expect(ctx.color(15, 12).r > 0.5)
        #expect(ctx.color(31, 12) == paintBlue)
        ctx.options.paint.smudgeFingerPainting = true
        ctx.foregroundColor = .white
        click(tool, paintEvent(25.5, 12.5), ctx)
        #expect(ctx.color(25, 12) == .white)
    }

    @Test func dodgeBurnAndSpongeChangeColorWhilePreservingAlpha() throws {
        let original = RGBA(r: 0.7, g: 0.4, b: 0.3, a: 0.5)
        for id: ToolID in [.dodge, .burn, .sponge] {
            let ctx = MockToolContext(background: original)
            ctx.options.paint.toningExposure = 1
            let tool = try #require(PaintTools.make(id))
            click(tool, paintEvent(20.5, 20.5), ctx)
            let result = ctx.color(20, 20)
            #expect(result.a == 0.5)
            switch id {
            case .dodge: #expect(result.luma > original.luma)
            case .burn: #expect(result.luma < original.luma)
            case .sponge:
                #expect(result.r == result.g && result.r == result.b)
                #expect(abs(result.luma - original.luma) < 0.001)
            default: break
            }
        }
    }
}
