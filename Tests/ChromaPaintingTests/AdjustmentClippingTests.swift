import AppKit
import ChromaCore
import Testing
@testable import ChromaIO
@testable import ChromaRender
@testable import ChromaTools
@testable import ChromaUI

@MainActor
struct AdjustmentClippingTests {
    private let size = IntSize(width: 4, height: 1)
    private let backdrop = RGBA(r: 0.19, g: 0.31, b: 0.65, a: 0.75)
    private let foreground = RGBA(r: 0.70, g: 0.35, b: 0.21, a: 0.55)

    private func makeSession() -> (EditorSession, LayerID) {
        let background = Layer(name: "Background", content: .solidColor(backdrop))
        let base = Layer.pixels("Paint", buffer: PixelBuffer(width: 2, height: 1, fill: foreground),
                                at: IntPoint(x: 1, y: 0), format: .rgba16f)
        var doc = Document(size: size, pixelFormat: .rgba16f, layers: [background, base])
        doc.setActiveLayer(base.id)
        return (EditorSession(document: doc, name: "Adjustment clipping", app: AppModel()), base.id)
    }

    private func expect(_ actual: SIMD4<Float>, _ expected: SIMD4<Float>, tolerance: Float = 0.003,
                        sourceLocation: SourceLocation = #_sourceLocation) {
        #expect((0..<4).allSatisfy { abs(actual[$0] - expected[$0]) <= tolerance },
                "Expected \(expected), got \(actual)", sourceLocation: sourceLocation)
    }

    private func expected(_ source: SIMD4<Float>, adjustedBy adjustment: Adjustment,
                          blend: BlendMode = .normal, weight: Float = 1) -> SIMD4<Float> {
        let color = SIMD3(source.x, source.y, source.z) / source.w
        let adjusted = AdjustmentMath.apply(adjustment, to: SIMD4(color, source.w))
        let blended = BlendMath.blendColor(color, SIMD3(adjusted.x, adjusted.y, adjusted.z), blend)
        return source + (SIMD4(blended * source.w, source.w) - source) * weight
    }

    @Test func stackedAdjustmentsRespectTheBaseInEachComposite() throws {
        let (session, base) = makeSession()
        let unadjusted = BlendMath.composite(src: foreground.premultiplied, dst: backdrop.premultiplied, mode: .normal)
        var hue = HueSaturationParams()
        hue.hue = 55
        let adjustment = Adjustment.hueSaturation(hue)
        session.addAdjustmentLayer(adjustment)
        let first = try #require(session.document.activeLayerID)
        #expect(session.availability.clippingMask == nil)
        #expect(session.menuFacts.isClippingMask == false)
        let unclipped = session.compositeImage()
        expect(unclipped.pixel(0, 0), expected(backdrop.premultiplied, adjustedBy: adjustment))
        expect(unclipped.pixel(1, 0), expected(unadjusted, adjustedBy: adjustment))

        let row = try #require(session.layerRows.row(first))
        let menu = LayerMenus.layer(row, session: session, rename: {})
        let create = try #require(menu.items.first { $0.title == "Create Clipping Mask" })
        #expect(create.isEnabled)
        let prior = session.history.entries.count
        _ = (create.target as? NSObject)?.perform(create.action, with: create)
        #expect(session.history.entries.count == prior + 1)
        #expect(session.menuFacts.isClippingMask)
        session.undo()
        #expect(!session.menuFacts.isClippingMask)
        session.redo()
        #expect(session.menuFacts.isClippingMask)
        let clipped = session.compositeImage()
        let corrected = expected(foreground.premultiplied, adjustedBy: adjustment)
        let firstOnly = BlendMath.composite(src: corrected, dst: backdrop.premultiplied, mode: .normal)
        expect(clipped.pixel(0, 0), backdrop.premultiplied)
        expect(clipped.pixel(1, 0), firstOnly)

        session.addAdjustmentLayer(.invert)
        let last = try #require(session.document.activeLayerID)
        session.toggleClippingMask(last)
        session.perform("Set adjustment appearance") { doc in
            doc.updateLayer(last) { layer in
                layer.blendMode = .multiply
                layer.opacity = 0.5
                var mask = LayerMask(size: self.size, fill: 0)
                mask.buffer[1, 0] = 128
                mask.touch()
                layer.mask = mask
            }
        }
        let correctedTwice = expected(corrected, adjustedBy: .invert, blend: .multiply, weight: 0.5 * 128 / 255)
        let wanted = BlendMath.composite(src: correctedTwice, dst: backdrop.premultiplied, mode: .normal)
        func check(_ pixels: PixelBuffer, tolerance: Float = 0.003, sourceLocation: SourceLocation = #_sourceLocation) {
            expect(pixels.pixel(0, 0), backdrop.premultiplied, tolerance: tolerance, sourceLocation: sourceLocation)
            expect(pixels.pixel(1, 0), wanted, tolerance: tolerance, sourceLocation: sourceLocation)
            expect(pixels.pixel(2, 0), firstOnly, tolerance: tolerance, sourceLocation: sourceLocation)
        }
        check(session.compositeImage())
        let doc = session.document
        check(try session.compositor.sample(doc, in: doc.bounds))
        check(try session.compositor.displayPreview(doc, maxDimension: size.width).pixels)
        check(TrimComposite.flatten(doc))
        let preview = try NativePreview.png(doc, flattened: nil)
        check(try #require(DocumentIO.decodeImage(data: preview, workingProfile: doc.colorProfile)), tolerance: 0.008)
        let viewport = Compositor()
        let target = CanvasTarget(rect: doc.bounds, grid: .full)
        func renderViewport() throws -> PixelBuffer {
            let texture = try viewport.renderForDisplay(session.document, dirty: nil, target: target)
            let context = viewport.context
            let output = try context.makeTexture(width: texture.width, height: texture.height)
            let command = try context.makeFrameCommand(label: "Clipping test readback")
            let blit = try #require(command.makeBlitCommandEncoder())
            blit.copy(from: texture, origin: .init(), size: .init(width: texture.width, height: texture.height, depth: 1),
                      to: output, origin: .init())
            blit.endEncoding()
            try command.complete()
            return context.readback(output)
        }
        check(try renderViewport())
        // A live parameter change dirties the clip, and the split must return to the chain's base.
        session.updateAdjustment(last, .hueSaturation(HueSaturationParams()), commit: false)
        let updated = try renderViewport()
        expect(updated.pixel(0, 0), backdrop.premultiplied)
        let updatedBase = expected(corrected, adjustedBy: .hueSaturation(HueSaturationParams()),
                                   blend: .multiply, weight: 0.5 * 128 / 255)
        expect(updated.pixel(1, 0), BlendMath.composite(src: updatedBase, dst: backdrop.premultiplied, mode: .normal))
        session.updateAdjustment(last, .invert, commit: false)
        check(try renderViewport())

        let bands = try Compositor.exportSource(for: doc)
        try bands.withBand(containing: 0) { band in
            expect(band.pixel(x: 1, y: 0), wanted)
        }
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: url) }
        try DocumentIO.export(bands, workingProfile: doc.colorProfile, resolution: doc.resolution,
                              format: .png, options: .init(), to: url)
        let exported = try Data(contentsOf: url)
        check(try #require(DocumentIO.decodeImage(data: exported, workingProfile: doc.colorProfile)), tolerance: 0.008)
        session.mergeLayers([base, first, last], into: base, name: "Merge Layers")
        check(session.compositeImage())
        session.undo()
        session.flattenImage()
        let flattened = session.compositeImage()
        expect(flattened.pixel(1, 0), BlendMath.composite(src: wanted, dst: RGBA.white.premultiplied, mode: .normal))
    }

    @Test(arguments: [ColorMode.rgb, .grayscale, .lab]) func clippedCreationRecordsOneStep(_ mode: ColorMode) throws {
        let background = Layer.pixels("Base", buffer: PixelBuffer(width: 1, height: 1, fill: RGBA(white: 0.2, a: 0.5)),
                                      at: IntPoint(x: 1, y: 0), format: .rgba16f)
        var document = Document(size: size, pixelFormat: .rgba16f, layers: [background])
        document.colorMode = mode
        let session = EditorSession(document: document, name: "Clipping", app: AppModel())
        #expect(session.menuFacts.clippingMaskReason == "There's no layer below to clip to.")

        session.addAdjustmentLayer(.invert, clipToBelow: true)
        let adjustment = try #require(session.document.activeLayerID)
        #expect(session.history.currentIndex == 1)
        #expect(session.menuFacts.clippingMaskReason == nil)
        #expect(session.menuFacts.isClippingMask)
        let result = session.compositeImage()
        expect(result.pixel(0, 0), .zero)
        expect(result.pixel(1, 0), SIMD4(0.4, 0.4, 0.4, 0.5))
        session.undo()
        #expect(session.document.layer(adjustment) == nil)
        #expect(session.menuFacts.clippingMaskReason != nil)
        session.redo()
        #expect(session.document.layer(adjustment)?.isClippingMask == true)
        expect(session.compositeImage().pixel(1, 0), result.pixel(1, 0))

        session.addAdjustmentLayer(.invert, clipToBelow: true)
        #expect(session.history.currentIndex == 2)
        #expect(session.menuFacts.isClippingMask)
        expect(session.compositeImage().pixel(1, 0), SIMD4(0.1, 0.1, 0.1, 0.5))
        session.undo()
        session.toggleClippingMask(adjustment)
        session.addAdjustmentLayer(.invert, clipToBelow: true)
        #expect(!session.menuFacts.isClippingMask)
        #expect(session.menuFacts.clippingMaskReason == "Clip the adjustment below to a layer with content first.")
    }

    @Test func bottomOrphanRendersAsABaseAfterMoveOrDeletion() throws {
        let (session, base) = makeSession()
        session.toggleClippingMask(base)
        session.addAdjustmentLayer(.invert)
        let clip = try #require(session.document.activeLayerID)
        session.toggleClippingMask(clip)
        let background = session.document.layers[0].id
        let expectedColor = expected(foreground.premultiplied, adjustedBy: .invert)
        session.moveLayer(background, toParent: nil, index: 2)
        session.setVisibility(background, false)
        expect(session.compositeImage().pixel(1, 0), expectedColor)
        session.undo()
        session.undo()
        session.deleteLayers([background])
        #expect(session.document.layer(base)?.isClippingMask == true)
        #expect(session.layerRows.row(base)?.state.isClippingMask == false)
        expect(session.compositeImage().pixel(1, 0), expectedColor)
        expect(TrimComposite.flatten(session.document).pixel(1, 0), expectedColor)

        // The leftover flag on the bottom layer can still be released, so it doesn't clip again when moved up.
        session.selectLayer(base)
        #expect(session.menuFacts.clippingMaskReason == nil)
        session.toggleClippingMask(base)
        #expect(session.document.layer(base)?.isClippingMask == false)
        session.toggleClippingMask(base)
        #expect(session.document.layer(base)?.isClippingMask == false)
        #expect(session.menuFacts.clippingMaskReason == "There's no layer below to clip to.")
    }
}
