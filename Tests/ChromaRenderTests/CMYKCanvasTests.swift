import ChromaCore
@testable import ChromaRender
import CoreGraphics
import Metal
import simd
import Testing

@Suite struct CMYKCanvasTests {
    @Test func canvasSwitchesBetweenInkProofAndWorkingRGB() throws {
        let format = CMYKFormat.cmyk16
        let doc = Document(size: .init(width: 4, height: 2), inkFormat: format, profile: try .generic(),
                           background: .init(ink: [15000, 20000, 32000, 5000], alpha: format.maximum))
        let preparer = CanvasPreparation(compositor: Compositor())
        func frame(_ input: Document) throws -> CanvasFrame {
            try #require(try preparer.prepare(input, dirty: input.bounds, selection: nil, pixelFormat: .rgba16Float))
        }
        let ink = try frame(doc)
        #expect(ink.displaysLinearP3)
        let rgb = try doc.convertedFromInks(toRGBAt: .sixteen)
        let converted = try frame(rgb)
        #expect(!converted.displaysLinearP3)
        let expected = try #require(rgb.activeLayer?.raster?.pixel(atDocument: .zero))
        let drawn = try drawCanvas(converted, viewport: Viewport(zoom: 1, center: CGPoint(x: 2, y: 1)),
                                   viewSize: doc.size.cgSize, drawableSize: doc.size)
        #expect(simd_abs(drawn.pixel(1, 1) - expected).max() < 0.001)
        #expect(try frame(doc).displaysLinearP3)
    }

    @Test(arguments: CMYKFormat.allCases)
    func layerOffsetsUpdateVisibleCoverageAcrossTileBoundaries(format: CMYKFormat) throws {
        let context = try MetalContext()
        var doc = Document(size: IntSize(width: 512, height: 16), inkFormat: format, profile: try .generic())
        let id = try #require(doc.activeLayerID)
        doc.updateLayer(id) { $0.withInks {
            $0.fill(IntRect(x: 248, y: 0, width: 8, height: 8), with: .black(format))
        } }
        var hidden = Layer(name: "Hidden plates", content: try #require(doc.activeLayer?.content))
        hidden.isVisible = false
        doc.layers.append(hidden)
        let target = CanvasTarget(rect: doc.bounds, grid: DisplayGrid(factor: 1))
        let canvas = CMYKCanvas()
        let first = try canvas.render(doc, target: target, context: context, forCanvas: false)
        doc.updateLayer(hidden.id) { $0.withInks { $0.offset = IntPoint(x: 8, y: 0) } }
        let hiddenMove = try canvas.render(doc, target: target, context: context, forCanvas: false)
        #expect(hiddenMove === first)
        doc.updateLayer(id) { $0.withInks { $0.offset = IntPoint(x: 8, y: 0) } }
        let visibleMove = try canvas.render(doc, target: target, context: context, forCanvas: false)
        let before = context.readback(first)
        let after = context.readback(visibleMove)
        #expect(before.pixel(250, 2).w == 1)
        #expect(after.pixel(250, 2).w == 0)
        #expect(after.pixel(258, 2) == before.pixel(250, 2))
    }

    @Test(arguments: CMYKFormat.allCases)
    func mipOfColorManagedComposite(format: CMYKFormat) throws {
        let profile = try CMYKProfile.generic()
        let context = try MetalContext()
        let size = IntSize(width: 512, height: 16)
        var document = Document(size: size, inkFormat: format, profile: profile)
        let id = try #require(document.activeLayerID)
        document.updateLayer(id) { layer in
            layer.withInks { raster in
                raster.offset = IntPoint(x: -3,y: -1)
                raster.edit(IntRect(size: size)) { point, _ in point.x.isMultiple(of: 2) ? .paper(format) : .black(format) }
            }
        }
        let compositor = Compositor(context: context)
        let full = context.readback(try compositor.render(document))
        let target = CanvasTarget(rect: document.bounds, grid: DisplayGrid(factor: 4))
        let fit = context.readback(try compositor.renderForDisplay(document, dirty: nil, target: target))
        for x in [0,63,64,127] {
            let average = (full.pixel(x*4,0)+full.pixel(x*4+1,0))/2
            let difference = simd_abs(fit.pixel(x,0)-average)
            #expect(difference.max() < 0.001)
            #expect(fit.pixel(x,0).w == 1)
        }
        let change = IntRect(x: 254,y: 0,width: 8,height: 4)
        document.updateLayer(id) { $0.withInks { $0.fill(change, with: .black(format)) } }
        let updated = context.readback(try compositor.renderForDisplay(document, dirty: change, target: target))
        #expect(updated.pixel(64,0) == full.pixel(1,0))
        #expect(updated.pixel(62,0) == fit.pixel(62,0))
    }
}

extension CMYKCanvasTests {
    @Test func authoritative16BitInkAndAlpha() throws {
        let context = try MetalContext()
        var tile = CMYKTile(format: .cmyk16)
        tile.editPlanes { ink, alpha in
            let colors = ink.bindMemory(to: SIMD4<UInt16>.self)
            let coverage = alpha.bindMemory(to: UInt16.self)
            for i in 0...65535 {
                let value = UInt16(i)
                colors[i] = SIMD4(value, 65535-value, UInt16(truncatingIfNeeded: 47*i), 65535)
                coverage[i] = max(1, value)
            }
        }
        let composite = try CMYKComposite(size: IntSize(width: Tile.size, height: Tile.size), context: context)
        let command = try context.makeFrameCommand(label: "CMYK16 plate precision")
        try composite.composite(CMYKTileBinding(tile, context: context), opacity: 1, first: true, command: command)
        try command.complete()
        var inks = [SIMD4<Float>](repeating: .zero, count: 65536)
        var alphas = [Float](repeating: 0, count: 65536)
        let rect = MTLRegionMake2D(0,0,Tile.size,Tile.size)
        inks.withUnsafeMutableBytes { composite.ink.getBytes($0.baseAddress!, bytesPerRow: Tile.size*16, from: rect, mipmapLevel: 0) }
        alphas.withUnsafeMutableBytes { composite.alpha.getBytes($0.baseAddress!, bytesPerRow: Tile.size*4, from: rect, mipmapLevel: 0) }
        var differences = 0
        for i in inks.indices {
            var merged = AssociatedInks()
            merged.ink = inks[i]
            merged.alpha = alphas[i]
            if merged.quantized(to: .cmyk16) != tile.sample(at: i) { differences += 1 }
        }
        #expect(differences == 0)
    }
}

extension CMYKCanvasTests {
    @Test(arguments: [ChromaCore.BlendMode.normal, .passThrough])
    func groupMaskAndPartialMipEdges(mode: ChromaCore.BlendMode) throws {
        let profile = try CMYKProfile.generic(), format = CMYKFormat.cmyk16
        let context = try MetalContext()
        let size = IntSize(width: 257, height: 3), bounds = IntRect(size: size)
        var backdrop = CMYKRaster(format: format)
        backdrop.fill(bounds, with: CMYKSample(ink: SIMD4(65535,0,0,0), alpha: 32767))
        var front = CMYKRaster(format: format, at: IntPoint(x: -2,y: 1))
        front.fill(bounds, with: CMYKSample(ink: SIMD4(0,1,0,65535), alpha: 49152))
        var layer = Layer(name: "Black", content: .inks(front))
        var mask = LayerMask(size: IntSize(width: 1,height: 3), fill: 97, origin: IntPoint(x: 256,y: 0))
        mask.defaultValue = 240
        layer.mask = mask
        var group = Layer.group("Group", children: [layer])
        group.blendMode = mode
        group.opacity = 0.58
        group.mask = LayerMask(size: size, fill: 206)
        var doc = Document(size: size, inkFormat: format, profile: profile)
        doc.layers = [Layer(name: "Cyan", content: .inks(backdrop)), group]
        let compositor = Compositor(context: context)
        let full = context.readback(try compositor.render(doc))
        let dest = try #require(CGColorSpace(name: CGColorSpace.displayP3)?.copyICCData())
        let cmm = try InkColorTransform(sourceICC: profile.bytes, destinationICC: dest as Data)
        for x in [0,255,256] {
            let ref = doc.mergedInks(at: IntPoint(x: x, y: 1)), value = full.pixel(x,1)
            let rgb = try cmm.convert([ref.straight.x,ref.straight.y,ref.straight.z,ref.straight.w])
            #expect(abs(value.w-ref.alpha) < 0.001)
            for i in 0..<3 {
                let v = abs(rgb[i]), linear = copysign(v <= 0.04045 ? v/12.92 : pow((v+0.055)/1.055, 2.4), rgb[i])
                #expect(abs(value[i]-linear*ref.alpha) < 0.001)
            }
        }
        let tiny = CanvasTarget(rect: bounds, grid: DisplayGrid(factor: 256))
        let mip = context.readback(try compositor.renderForDisplay(doc, dirty: nil, target: tiny))
        #expect(simd_abs(mip.pixel(1,0)-full.pixel(256,0)).max() < 0.001)
        #expect(simd_abs(mip.pixel(0,0)-full.pixel(0,0)).max() < 0.001)
    }

    @Test func fallbackPopulatesLinearP3Cache() throws {
        // An eight-bit XYZ PCS LUT requires platform legs. Exercise the ISO-compensated CPU route.
        var bytes = try CMYKProfile.generic().bytes
        bytes.replaceSubrange(20..<24, with: "XYZ ".utf8)
        let profile = try CMYKProfile(bytes: bytes, origin: .assigned)
        let context = try MetalContext()
        #expect(try ProfileDisplayKernel(profile: profile, device: context.device) == nil)
        let sample = CMYKSample(ink: SIMD4(27,81,63,190), alpha: 127)
        let doc = Document(size: IntSize(width: 1,height: 1), inkFormat: .cmyk8, profile: profile, background: sample)
        let pixel = context.readback(try Compositor(context: context).render(doc)).pixel(0,0)
        let dest = try #require(CGColorSpace(name: CGColorSpace.displayP3)?.copyICCData())
        let oracle = try InkColorTransform(sourceICC: profile.bytes, destinationICC: dest as Data)
        guard case .colorSyncFallback(let reason) = oracle.route else {
            Issue.record("Expected ColorSync legs for the eight-bit PCSXYZ LUT")
            return
        }
        #expect(!reason.isEmpty)
        #expect(try oracle.convert([0, 0, 0, 0]) == [1, 1, 1])
        #expect(try profile.separating(.white, from: .sRGB, format: .cmyk16) == .paper(.cmyk16))
        let rgb = try oracle.convert((0..<4).map { Float(sample.ink[$0])/255 })
        for i in 0..<3 {
            let v = abs(rgb[i]), linear = copysign(v <= 0.04045 ? v/12.92 : pow((v+0.055)/1.055, 2.4), rgb[i])
            #expect(abs(pixel[i]-linear*127/255) < 0.001)
        }
    }
}

extension CMYKCanvasTests {
    @Test(arguments: CMYKFormat.allCases)
    func submittedCommandRetainsEvictedTile(format: CMYKFormat) throws {
        let context = try MetalContext()
        let gpuGate = try #require(context.device.makeSharedEvent())
        let command = try context.makeFrameCommand(label: "Evicted CMYK tile")
        switch command {
        case .legacy(let buffer): buffer.encodeWaitForEvent(gpuGate, value: 1)
        case .metal4:
            let blocker = try #require(context.queue.makeCommandBuffer())
            let ready = try #require(context.device.makeSharedEvent())
            blocker.encodeWaitForEvent(gpuGate, value: 1)
            let frames = try #require(context.metal4Frames)
            frames.commitBootstrap(blocker, signal: ready)
        }
        defer { gpuGate.signaledValue = 1 }
        let rect = IntRect(x: 0,y: 0,width: Tile.size,height: Tile.size)
        var raster = CMYKRaster(format: format)
        raster.fill(rect, with: .black(format))
        let coord = TileCoord(x: 0,y: 0)
        var tile = try #require(raster.tiles[coord])
        let original = tile.version
        var cache = RenderTextureLRU<UInt64, CMYKTileBinding>(budget: format.byteCount)
        let composite = try CMYKComposite(size: rect.size, context: context)
        try autoreleasepool {
            let binding = try CMYKTileBinding(tile, context: context)
            cache.store(binding, for: original, bytes: format.byteCount)
            try composite.composite(binding, opacity: 1, first: true, command: command)
        }
        command.commit()
        raster = CMYKRaster(format: format)
        tile.editPlanes { ink, _ in _ = ink.initializeMemory(as: UInt8.self, repeating: 0) }
        cache.store(try CMYKTileBinding(tile, context: context), for: tile.version, bytes: format.byteCount)
        cache.trim()
        #expect(cache.value(for: original) == nil)
        #expect(!command.finished)
        gpuGate.signaledValue = 1
        try command.waitUntilCompleted()
        var pixel = SIMD4<Float>.zero
        withUnsafeMutableBytes(of: &pixel) {
            composite.ink.getBytes($0.baseAddress!, bytesPerRow: 16, from: MTLRegionMake2D(0,0,1,1), mipmapLevel: 0)
        }
        #expect(pixel == SIMD4(0,0,0,1))
    }
}

extension CMYKCanvasTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CHROMA_INK_PROBE"] == "1"))
    func integratedDisplayTimings() throws {
        let size = IntSize(width: 6000,height: 4000), view = CGSize(width: 1280,height: 800)
        let profile = try CMYKProfile.generic()
        for format in CMYKFormat.allCases {
            let compositor = Compositor()
            var doc = Document(size: size, inkFormat: format, profile: profile, background: .paper(format))
            for i in 0..<30 {
                var raster = CMYKRaster(format: format)
                raster.fill(IntRect(x: 2400+i*20,y: 1750+i*7,width: 300,height: 256), with: .black(format))
                var layer = Layer(name: "ink", content: .inks(raster))
                layer.opacity = 0.25
                doc.layers.append(layer)
            }
            let id = try #require(doc.layers.last?.id)
            for zoom in [0.2,1.0] {
                var viewport = Viewport()
                viewport.center = CGPoint(x: 3000,y: 2000)
                viewport.zoom = zoom
                var costs = [Double]()
                let initial = DispatchTime.now().uptimeNanoseconds
                try compositor.renderViewportFrame(doc, viewport: viewport, viewSize: view, dirty: nil)
                let first = Double(DispatchTime.now().uptimeNanoseconds-initial)/1e6
                for i in 0..<25 {
                    let dirty = IntRect(x: 3000+i*3,y: 2000,width: 8,height: 8)
                    doc.updateLayer(id) { $0.withInks { $0.fill(dirty, with: i.isMultiple(of: 2) ? .paper(format) : .black(format)) } }
                    let start = DispatchTime.now().uptimeNanoseconds
                    try compositor.renderViewportFrame(doc, viewport: viewport, viewSize: view, dirty: dirty)
                    costs.append(Double(DispatchTime.now().uptimeNanoseconds-start)/1e6)
                }
                costs.sort()
                print("CMYK display frame \(format) 31 layers 6000x4000 zoom \(zoom) first \(first) p50 \(costs[12]) p95 \(costs[23]) ms")
            }
        }
    }
}

extension CMYKCanvasTests {
    @Test func rotatedFractionalZoomUsesFinishedColorAtTileSeam() throws {
        let size = IntSize(width: 512, height: 128)
        let format = CMYKFormat.cmyk16, m = format.maximum
        var doc = Document(size: size, inkFormat: format, profile: try .generic(), background: .paper(format))
        var stripes = CMYKRaster(format: format)
        stripes.edit(doc.bounds) { p, _ in
            p.x.isMultiple(of: 2) ? .black(format) : CMYKSample(ink: SIMD4(m, 0, m, 0), alpha: 0)
        }
        doc.layers.append(Layer(name: "Fine stripes", content: .inks(stripes)))
        let compositor = Compositor(), preparer = CanvasPreparation(compositor: compositor)
        let full = compositor.context.readback(try compositor.render(doc))
        let reference = (full.pixel(255, 64) + full.pixel(256, 64)) / 2
        for zoom in [0.25, 0.375, 0.5] {
            let view = CGSize(width: 40, height: 24), drawable = IntSize(width: 40, height: 24)
            let viewport = Viewport(zoom: zoom, center: CGPoint(x: 256.25, y: 64.125), rotation: 0.31)
            let grid = DisplayGrid(factor: zoom == 0.25 ? 4 : 2)
            let frame = try #require(try preparer.prepare(doc, dirty: nil, selection: nil, pixelFormat: .rgba16Float,
                                                          target: CanvasTarget(rect: doc.bounds, grid: grid),
                                                          viewport: viewport, viewSize: view))
            let pixels = try drawCanvas(frame, viewport: viewport, viewSize: view, drawableSize: drawable)
            for y in 7..<17 {
                for x in 14..<26 {
                    #expect(simd_abs(pixels.pixel(x,y) - reference).max() < 0.001)
                }
            }
        }
    }
}

extension CMYKCanvasTests {
    @Test func overlappingPanelRequestsRetainTheirOwnPixels() async throws {
        let profile = try CMYKProfile.generic(), compositor = Compositor()
        let size = IntSize(width: 259, height: 13)
        let dark = Document(size: size, inkFormat: .cmyk8, profile: profile, background: .black(.cmyk8))
        let light = Document(size: size, inkFormat: .cmyk8, profile: profile, background: .paper(.cmyk8))
        try await withThrowingTaskGroup(of: Void.self) { requests in
            for index in 0..<8 {
                requests.addTask {
                    let paper = index.isMultiple(of: 2)
                    let (preview, _) = try compositor.displayPreview(paper ? light : dark, maxDimension: 64)
                    let red = preview.pixel(0,0).x
                    #expect(paper ? red > 0.8 : red < 0.3)
                }
            }
            try await requests.waitForAll()
        }
    }

    @Test func normalProcessPlateOracle() {
        // Exact positive-ink samples extracted from the Normal group and merged plates of
        // https://github.com/psd-tools/psd-tools/blob/main/tests/psd_files/blend-modes/cmyk-blend-modes.psd
        // Integer rounding puts individual 8-bit composites within one plate code of Float32 source-over.
        let patches: [(UInt16, SIMD4<UInt16>, SIMD4<UInt16>, SIMD4<Int32>)] = [
            (13, [13,2,44,0], [11,55,215,0], [11,52,206,0]),
            (98, [33,43,117,0], [48,0,219,0], [42,17,180,0]),
            (230, [44,91,216,0], [9,69,216,0], [41,89,216,0]),
            (157, [55,83,164,1], [147,0,255,0], [90,51,199,1]),
            (1, [4,0,18,0], [227,154,4,0], [226,152,4,0]),
            (253, [87,140,227,2], [155,0,181,0], [88,139,227,2])
        ]
        for (alpha, source, backdrop, merged) in patches {
            var result = AssociatedInks(.init(ink: backdrop, alpha: 255), format: .cmyk8)
            result.composite(.init(.init(ink: source, alpha: alpha), format: .cmyk8), opacity: 1)
            let measured = SIMD4<Int32>(clamping: result.quantized(to: .cmyk8).ink)
            for plate in 0..<4 { #expect(abs(measured[plate] - merged[plate]) <= 1) }
        }
    }
}

extension CMYKCanvasTests {
    @Test(arguments: [true, false]) func cancelledDisplayBatchCannotPublishUnwrittenTiles(forCanvas: Bool) throws {
        let size = IntSize(width: Tile.size * 3, height: 8)
        let doc = Document(size: size, inkFormat: .cmyk8, profile: try .generic(), background: .paper(.cmyk8))
        let cache = CMYKCanvas(), context = try MetalContext()
        let target = CanvasTarget(rect: doc.bounds, grid: .full)
        var encoded = 0
        #expect(throws: CancellationError.self) {
            _ = try cache.render(doc, target: target, context: context, forCanvas: forCanvas) {
                if encoded == 1 { throw CancellationError() }
                encoded += 1
            }
        }
        let newPixels = context.readback(try cache.render(doc, target: target, context: context, forCanvas: forCanvas))
        let expected = context.readback(try CMYKCanvas().render(doc, target: target, context: context, forCanvas: forCanvas))
        for x in [0, 256, 512] {
            #expect(expected.pixel(x,0).w == 1)
            #expect(newPixels.pixel(x,0) == expected.pixel(x,0))
        }
    }
}
