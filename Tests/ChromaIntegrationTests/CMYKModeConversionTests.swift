import ChromaCore
import ChromaRender
import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Foundation
import SwiftUI
import Testing

@MainActor @Suite(.serialized) struct CMYKModeConversionTests {
    private func finish(_ session: EditorSession) async throws {
        let clock = ContinuousClock(), end = clock.now + .seconds(30)
        while session.isConvertingMode && clock.now < end { try await Task.sleep(for: .milliseconds(5)) }
        try #require(!session.isConvertingMode)
    }

    @Test(arguments: ColorMode.allCases)
    func newDocumentMenuState(_ mode: ColorMode) throws {
        for depth in mode.supportedDepths {
            let s = AppModel().createDocument(.init(size: .init(width: 2, height: 1), colorMode: mode, bitDepth: depth))
            #expect(s.menuFacts.colorMode == mode && s.menuFacts.bitDepth == depth)
            let menu = NSHostingMenu(rootView: ImageCommands.modeItems(for: s))
            menu.update()
            let checked = menu.items.filter { $0.state == .on }.map(\.title)
            #expect(checked == [mode.displayName, depth.displayName])
            for index in menu.items.indices where menu.items[index].state == .on {
                menu.performActionForItem(at: index)
            }
            #expect(!s.isConvertingMode && s.history.entries.count == 1)
        }
    }

    @Test(arguments: CMYKFormat.allCases, [ColorMode.rgb, .grayscale, .lab, .bitmap])
    func paintedLayersMatchProofAndUndoExactly(format: CMYKFormat, mode: ColorMode) async throws {
        let size = IntSize(width: 32, height: 12)
        let point = IntPoint(x: 17, y: 4)
        let patch = IntRect(x: 17, y: 4, width: 1, height: 1)
        let hidden = CMYKSample(ink: SIMD4(1, 2, 3, format.maximum), alpha: 0)
        var inks = CMYKRaster(format: format, at: IntPoint(x: 2, y: -3))
        inks.fill(patch, with: hidden)
        var hiddenLayer = Layer(name: "Underpaint", content: .inks(inks))
        hiddenLayer.opacity = 0.35
        hiddenLayer.fillOpacity = 0.7
        hiddenLayer.isVisible = false
        hiddenLayer.locks = [.position, .pixels]
        hiddenLayer.mask = LayerMask(size: size, fill: 83)
        // Exercise the owned Generic CMYK transform and the platform fallback for an eight-bit XYZ PCS LUT.
        var icc = try CMYKProfile.generic().bytes
        if format == .cmyk16 { icc.replaceSubrange(20..<24, with: "XYZ ".utf8) }
        let profile = try CMYKProfile(bytes: icc, origin: .assigned)
        var doc = Document(size: size, inkFormat: format, profile: profile)
        doc.colorProfile = .displayP3
        let group = Layer.group("Paint group", children: [hiddenLayer, doc.layers[0]])
        doc.layers = [group]
        let s = EditorSession(document: doc, name: "Press proof", app: AppModel())
        let sample = CMYKSample(ink: SIMD4(format.maximum/4, format.maximum/8, format.maximum/3, 17),
                                alpha: format.maximum/2)
        s.fillInks(sample)
        let inkTool = s.tool(for: .brush)
        let before = s.document
        let history = s.history.currentIndex
        let proof = try s.compositor.sample(before, in: patch).color(0, 0)
        let extendedP3 = try #require(CGColorSpace(name: CGColorSpace.extendedDisplayP3))
        let components = try #require(proof.cgColor(in: before.presentationColorSpace)
            .converted(to: extendedP3, intent: .relativeColorimetric, options: nil)?.components)
        let expected = mode.constrained(RGBA(r: Float(components[0]), g: Float(components[1]),
                                             b: Float(components[2]), a: proof.a), in: before.colorSpace)

        s.convertMode(to: mode, depth: format.depth)
        try await finish(s)
        let depth = mode.clampedDepth(format.depth)
        #expect(s.menuFacts.colorMode == mode && s.menuFacts.bitDepth == depth)
        #expect(s.document.cmykProfile == nil && s.activeInkSwatches == nil)
        #expect(s.history.current.name == "Convert Mode" && s.history.currentIndex == history + 1)
        #expect(s.document.activeLayerID == before.activeLayerID && s.document.selectedLayerIDs == before.selectedLayerIDs)
        let convertedGroup = try #require(s.document.layer(group.id))
        #expect(convertedGroup.children?.map(\.id) == group.children?.map(\.id))
        #expect(convertedGroup.blendMode == group.blendMode)
        let converted = try #require(s.document.layer(hiddenLayer.id))
        #expect(converted.name == hiddenLayer.name && !converted.isVisible)
        #expect(converted.opacity == hiddenLayer.opacity && converted.fillOpacity == hiddenLayer.fillOpacity)
        #expect(converted.locks == hiddenLayer.locks && converted.mask?.identity == hiddenLayer.mask?.identity)
        #expect(converted.raster?.offset == inks.offset && converted.raster?.pixel(atDocument: point) == .zero)
        let raster = try #require(s.document.activeLayer?.raster)
        let target = mode.pixelFormat(for: depth)
        #expect(raster.surface.format == target)
        let pixel = raster.pixel(atDocument: point)
        if target == .rgba16u {
            let profile: WorkingColorProfile = mode == .grayscale ? .genericGray() : before.colorProfile.rgbRepresentation
            let reference = try InkColorTransform(sourceICC: icc, destinationICC: profile.bytes)
            let input = try #require(before.activeLayer?.inkRaster?.sample(at: point))
            let straight = try reference.convert((0..<4).map { Float(input.ink[$0]) / 65535 })
            let words = try #require(raster.exact16Pixel(at: point))
            let hiddenRaster = try #require(converted.raster)
            let hiddenWords = try #require(hiddenRaster.exact16Pixel(at: point))
            #expect(words.w == input.alpha && hiddenWords.w == 0 && hiddenWords != .zero)
            #expect(converted.mask?.wordBuffer?.data == Array(repeating: UInt16(83) * 257, count: size.area))
            for c in 0..<3 {
                let clamped = min(1, max(0, straight[mode == .grayscale ? 0 : c]))
                let proof = clamped * Float(input.alpha) / 65535
                #expect(abs(pixel[c] - proof) <= 0.005, "Converted \(pixel[c]), bounded proof \(proof)")
            }
        } else {
            for c in 0..<4 {
                #expect(abs(pixel[c] - expected.premultiplied[c]) <= 0.005, "Converted \(pixel), proof \(expected.premultiplied)")
            }
        }
        #expect(type(of: s.tool(for: .brush)) != type(of: inkTool))
        #expect(s.filterReason(.gaussianBlur) == nil)
        let operations: [InkOperation] = [.transform, .clipboard, .layerEffects, .adjustmentLayer, .pattern,
                                          .colorSelection, .merge, .clipping, .maskApplication, .stroke, .adjustment(.vibrance)]
        for op in operations {
            let reason = op.readsComposite ? Document.exactCompositeReason(mode: mode, depth: depth) : nil
            #expect(s.inkReason(op) == (depth == .sixteen ? reason : nil) && s.allows(op) == (s.inkReason(op) == nil), "\(op)")
        }

        s.undo()
        #expect(s.menuFacts.colorMode == .cmyk && s.activeInkSwatches != nil)
        #expect(s.document.cmykProfile == profile && s.inkReason(.filter) != nil)
        for layer in before.allLayers {
            guard let original = layer.inkRaster else { continue }
            let restored = try #require(s.document.layer(layer.id)?.inkRaster)
            #expect(restored.tiles.keys == original.tiles.keys)
            for (coord, tile) in original.tiles {
                #expect(restored.tiles[coord]?.storage === tile.storage)
            }
        }
        s.redo()
        #expect(s.menuFacts.colorMode == mode && s.document.activeLayer?.raster?.pixel(atDocument: point) == pixel)
    }

    @Test(arguments: CMYKFormat.allCases)
    func pendingStrokeCancellationAndRepeatedRoundTrips(_ format: CMYKFormat) async throws {
        let s = AppModel().createDocument(.init(size: .init(width: 160, height: 120), background: .transparent,
                                                colorMode: .cmyk, bitDepth: format.depth))
        let event = ToolEvent(location: CGPoint(x: 70.5, y: 60.5))
        s.setActiveTool(.brush)
        s.options.paint.brush.diameter = 80
        s.activeTool.mouseDown(event, s)
        s.activeTool.mouseUp(event, s)
        #expect(s.activeTool.hasPendingState)
        s.convertMode(to: .rgb, depth: .thirtyTwo)
        try await finish(s)
        #expect(s.document.pixelFormat == .rgba32f)
        #expect(s.document.activeLayer?.raster?.pixel(atDocument: event.pixel).w == 1)
        s.undo()
        #expect(s.document.activeLayer?.inkRaster?.sample(at: event.pixel) == .black(format))
        #expect(s.history.currentIndex == 1)
        s.convertMode(to: .rgb, depth: .sixteen)
        s.cancelInkConversion()
        try await finish(s)
        #expect(s.document.colorMode == .cmyk && s.history.currentIndex == 1)
        s.convertMode(to: .grayscale, depth: .thirtyTwo)
        s.newLayer()
        try await finish(s)
        #expect(s.document.colorMode == .cmyk && s.document.layers.count == 2)
        for _ in 0..<2 {
            s.convertMode(to: .rgb, depth: format.depth)
            try await finish(s)
            #expect(s.document.colorMode == .rgb)
            s.convertMode(to: .cmyk, depth: format.depth)
            try await finish(s)
            #expect(s.document.inkFormat == format)
        }
    }
}

extension CMYKModeConversionTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CHROMA_INK_PROBE"] == "1"))
    func layeredConversionTiming() async throws {
        for format in CMYKFormat.allCases {
            let size = IntSize(width: 6000, height: 4000)
            var doc = Document(size: size, inkFormat: format, profile: try .generic(), background: .paper(format))
            for i in 0..<3 {
                var raster = CMYKRaster(format: format)
                let patch = IntRect(x: 560 + 900*i, y: 300 + 520*i, width: 2400, height: 1400)
                raster.edit(patch) { p, _ in
                    CMYKSample(ink: SIMD4(UInt16(truncatingIfNeeded: p.x * 31) & format.maximum,
                                          UInt16(truncatingIfNeeded: p.y * 17) & format.maximum,
                                          format.maximum/4, format.maximum/8), alpha: format.maximum)
                }
                doc.layers.append(Layer(name: "Process patch", content: .inks(raster)))
            }
            let session = EditorSession(document: doc, name: "Timing", app: AppModel())
            for _ in 0..<3 {
                let start = ProcessInfo.processInfo.systemUptime
                session.convertMode(to: .rgb, depth: format.depth)
                let submitted = ProcessInfo.processInfo.systemUptime
                try #require(session.isConvertingMode)
                var ticks = 0
                while session.isConvertingMode {
                    try await Task.sleep(for: .milliseconds(5))
                    ticks += 1
                }
                let end = ProcessInfo.processInfo.systemUptime
                try #require(session.document.colorMode == .rgb)
                print("CMYK to RGB \(format) 6000x4000 4 layers: total \((end-start)*1000) ms, dispatch \((submitted-start)*1000) ms, main actor ticks \(ticks)")
                session.undo()
            }
        }
    }
}
