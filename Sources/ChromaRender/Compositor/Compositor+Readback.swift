import ChromaCore
import Foundation
import Metal

extension Compositor {
    // Match a modest square of full-resolution pixels even for panoramas.
    static let compositeChunk = 1024

    /// Composites and reads only the part of the document intersecting `region`.
    /// The returned buffer's origin is the clipped region's top-left.
    public func sample(_ document: Document, in region: IntRect) throws -> PixelBuffer {
        try readComposite(document, region: region.intersection(document.bounds), only: nil)
    }

    /// Renders an exact slice in the original document coordinates, including effect halos.
    package static func exportExactRegion(_ region: IntRect, in document: Document) throws -> any CompositeBandSource {
        if let reason = Document.exactCompositeReason(mode: document.colorMode, depth: document.bitDepth) {
            throw RenderError.commandFailure(reason)
        }
        guard document.bounds.contains(region), !region.isEmpty else {
            throw RenderError.commandFailure("Exact export requires a nonempty region in the canvas.")
        }
        return try autoreleasepool { try MetalCompositeBands(document, context: .shared, region: region, exactOutput: true) }
    }

    /// Composites a layered additive source for placement without rounding through a display buffer.
    package static func placementSource(for document: Document) throws -> any CompositeBandSource {
        guard document.colorMode != .cmyk else {
            throw RenderError.commandFailure("Layered placement across CMYK document profiles is unavailable.")
        }
        return try autoreleasepool {
            try MetalCompositeBands(document, context: .shared, exactOutput: document.pixelFormat != .rgba32f)
        }
    }

    /// Premultiplied composite colors of a small `region` (readouts such as Color Samplers), at the document's
    /// working precision. Exact 16-bit and 32-bit RGB-family documents composite into a Float32 target.
    /// Row-major, clipped to the document.
    public func samplePrecise(_ document: Document, in requested: IntRect) throws -> (region: IntRect, colors: [SIMD4<Float>]) {
        let region = requested.intersection(document.bounds)
        guard !region.isEmpty else { return (region, []) }
        let exact = document.bitDepth == .sixteen && document.exact16BitEditingUnavailableReason != nil
        let float32 = document.pixelFormat == .rgba32f
        guard (exact || float32), document.colorMode != .cmyk else {
            let pixels = try sample(document, in: region)
            var colors: [SIMD4<Float>] = []
            colors.reserveCapacity(pixels.width * pixels.height)
            for y in 0..<pixels.height { for x in 0..<pixels.width { colors.append(pixels.pixel(x, y)) } }
            return (region, colors)
        }
        return try LayerTreeStack.run(ifNeeded: LayerTreeStack.needsWorker(document)) {
            try self.readPreciseStack(document, region: region, exact: exact, float32: float32)
        }
    }

    private func readPreciseStack(_ document: Document, region: IntRect, exact: Bool, float32: Bool)
        throws -> (region: IntRect, colors: [SIMD4<Float>]) {
        let plan = RenderLayer.plan(document)
        let styles = sampleStyleCache(float32: float32)
        _ = styles.prepare(plan, canvas: document.bounds, light: document.globalLight, scopeChanged: false)
        defer { styles.trim() }
        let step = Self.compositeChunk
        let texture = try context.makeCompositeTexture(
            IntSize(width: min(region.width, step), height: min(region.height, step)), storage: .shared, format: .rgba32Float)
        var colors = [SIMD4<Float>](repeating: .zero, count: region.width * region.height)
        try colors.withUnsafeMutableBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            let bytesPerRow = region.width * MemoryLayout<SIMD4<Float>>.stride
            try region.forEachChunk(width: step, height: step) { rect in
                try autoreleasepool {
                    let command = try makeCompositeCommand()
                    try encode(plan, styles: styles, into: CompositePlane(texture: texture, origin: rect.origin),
                               region: rect, command: command, outputMode: document.colorMode, exactOutput: exact,
                               float32Readback: float32)
                    try complete(command)
                    let offset = rect.origin - region.origin
                    let destination = UnsafeMutableRawPointer(base + offset.y * region.width + offset.x)
                    texture.getBytes(destination, bytesPerRow: bytesPerRow,
                                     from: MTLRegionMake2D(0, 0, rect.width, rect.height), mipmapLevel: 0)
                }
            }
        }
        return (region, colors)
    }

    /// Averages associated samples in Double, then unassociates the mean once.
    package func meanCompositeColor(_ document: Document, in region: IntRect) throws -> RGBA? {
        let colors = try samplePrecise(document, in: region).colors
        guard !colors.isEmpty else { return nil }
        let sum = colors.reduce(SIMD4<Double>.zero) { $0 + SIMD4<Double>($1) }
        guard sum.w > 0 else { return .clear }
        return RGBA(r: Float(sum.x / sum.w), g: Float(sum.y / sum.w), b: Float(sum.z / sum.w),
                    a: Float(sum.w / Double(colors.count)))
    }

    /// Makes a serial band source backed by a separate compositor on the shared Metal device.
    /// Create and consume the source on a file worker.
    public static func exportSource(for document: Document) throws -> any CompositeBandSource {
        // Drain Metal's Obj-C temporaries immediately. The source itself retains its live buffers.
        guard document.colorMode != .cmyk else { throw RenderError.commandFailure("CMYK export requires native ink bands.") }
        return try autoreleasepool {
            // Small exports can afford a bounded allocation and skip the staging and spill files.
            let (area, overflow) = document.size.width.multipliedReportingOverflow(by: document.size.height)
            let exact = document.pixelFormat != .rgba32f && document.exact16BitEditingUnavailableReason != nil
            if !exact, document.pixelFormat != .rgba32f, !document.size.isEmpty, !overflow, area <= 3_000_000 {
                // A small canvas fits a single compositor pass at 2048 px. Avoid four
                // submissions for a typical 1080p export.
                let pixels = try Compositor().readComposite(document, region: document.bounds, only: nil, chunkSize: 2048)
                return SmallExportComposite(pixels)
            }
            return try MetalCompositeBands(document, context: .shared, exactOutput: exact)
        }
    }

    /// Renders the visible composite in associated Float32, including for integer source documents.
    package static func exportFloatSource(for document: Document) throws -> any CompositeBandSource {
        guard document.colorMode != .cmyk else { throw RenderError.commandFailure("CMYK export requires native ink bands.") }
        return try autoreleasepool {
            try MetalCompositeBands(document, context: .shared, exactOutput: document.pixelFormat != .rgba32f)
        }
    }

    /// Resolves a visible stack or layer subset into native Float32 tiles.
    package func rasterizingFloat32(_ document: Document, only layers: Set<LayerID>? = nil,
                                    whiteMatte: Bool = false) throws -> RasterContent {
        guard document.pixelFormat == .rgba32f, document.colorMode != .cmyk else {
            throw RenderError.commandFailure("A Float32 composite requires a 32-bit RGB-backed document.")
        }
        let source = try autoreleasepool { try MetalCompositeBands(document, context: context, only: layers) }
        return try source.rasterizingTransfer(from: document.colorProfile, to: document.colorProfile,
                                             format: .rgba32f, settings: .init(), whiteMatte: whiteMatte)
    }

    /// Renders an area of the canvas in bounded bands, for a page that prints it. Create and consume it on one thread.
    package static func printSource(for document: Document, in region: IntRect) throws -> any CompositeBandSource {
        guard document.colorMode != .cmyk else { throw RenderError.commandFailure("CMYK printing requires native ink bands.") }
        return try autoreleasepool {
            try MetalCompositeBands(document, context: .shared, region: region,
                                    exactOutput: document.pixelFormat != .rgba32f && document.exact16BitEditingUnavailableReason != nil)
        }
    }

    /// Renders one top-level artboard, including its background, without compositing its canvas siblings.
    package static func exportArtboard(_ id: LayerID, in document: Document) throws -> any CompositeBandSource {
        guard document.colorMode != .cmyk else { throw RenderError.commandFailure("Artboards require an RGB-backed document.") }
        guard let layer = document.layers.first(where: { $0.id == id }), layer.isVisible, let board = layer.artboard else {
            throw RenderError.commandFailure("Select a visible artboard.")
        }
        let region = board.rect.intersection(document.bounds)
        guard !region.isEmpty else { throw RenderError.commandFailure("The artboard lies outside the canvas.") }
        var isolated = document
        isolated.layers = [layer]
        return try autoreleasepool {
            let exact = document.pixelFormat != .rgba32f && document.exact16BitEditingUnavailableReason != nil
            if !exact, isolated.pixelFormat != .rgba32f, region.area <= 3_000_000 {
                return SmallExportComposite(try Compositor().readComposite(isolated, region: region, only: nil, chunkSize: 2048))
            }
            return try MetalCompositeBands(isolated, context: .shared, region: region, exactOutput: exact)
        }
    }

    /// Use this throwing readback for edits that replace the layers after a successful render.
    package func readComposite(_ document: Document, region: IntRect, only layers: Set<LayerID>?) throws -> PixelBuffer {
        try readComposite(document, region: region, only: layers, chunkSize: Self.compositeChunk)
    }

    private func readComposite(_ document: Document, region: IntRect, only layers: Set<LayerID>?,
                               chunkSize: Int) throws -> PixelBuffer {
        try LayerTreeStack.run(ifNeeded: LayerTreeStack.needsWorker(document)) {
            try self.readStack(document, region: region, only: layers, chunkSize: chunkSize)
        }
    }

    private func readStack(_ document: Document, region: IntRect, only layers: Set<LayerID>?,
                           chunkSize: Int) throws -> PixelBuffer {
        guard !region.isEmpty else { return PixelBuffer(size: .zero) }
        if document.colorMode == .cmyk {
            guard layers == nil else { throw RenderError.commandFailure("Subsets require a native ink composite.") }
            return context.readback(try renderInks(document, target: CanvasTarget(rect: region, grid: .full), forCanvas: false))
        }
        let plan = RenderLayer.plan(document, only: layers)
        // Subset renders (merges) change which layers are styled; give them their own effect cache.
        let styles = layers == nil ? layerStyles : LayerStyleCache()
        _ = styles.prepare(plan, canvas: document.bounds, light: document.globalLight, scopeChanged: false)
        defer { styles.trim() }
        let step = chunkSize
        let texture = try context.makeCompositeTexture(
            IntSize(width: min(region.width, step), height: min(region.height, step)), storage: .shared)
        let (pixelCount, overflow) = region.width.multipliedReportingOverflow(by: region.height)
        guard !overflow, pixelCount <= Int.max / PixelBuffer.bytesPerPixel else {
            throw RenderError.textureAllocation(region.size)
        }
        let bytesPerRow = region.width * PixelBuffer.bytesPerPixel
        let pixels = try [Float16](unsafeUninitializedCapacity: pixelCount * 4) { buffer, initialized in
            guard let base = buffer.baseAddress else { throw RenderError.textureAllocation(region.size) }
            try region.forEachChunk(width: step, height: step) { rect in
                try autoreleasepool {
                    let command = try makeCompositeCommand()
                    try encode(plan, styles: styles, into: CompositePlane(texture: texture, origin: rect.origin),
                               region: rect, command: command, outputMode: document.colorMode)
                    try complete(command)
                    let offset = rect.origin - region.origin
                    let destination = UnsafeMutableRawPointer(base) + offset.y * bytesPerRow + offset.x * PixelBuffer.bytesPerPixel
                    texture.getBytes(destination, bytesPerRow: bytesPerRow,
                        from: MTLRegionMake2D(0, 0, rect.width, rect.height), mipmapLevel: 0)
                }
            }
            initialized = buffer.count
        }
        return PixelBuffer(width: region.width, height: region.height, data: pixels)
    }

    func makeCompositeCommand() throws -> any MTLCommandBuffer {
        guard let command = context.queue.makeCommandBuffer() else { throw RenderError.commandFailure(nil) }
        command.label = "Chroma layer composite"
        return command
    }

    func complete(_ command: any MTLCommandBuffer) throws {
        command.commit()
        command.waitUntilCompleted()
        guard command.status == .completed else { throw RenderError.commandFailure(command.error?.localizedDescription) }
    }

    /// Encodes `plan` for `region` in chunks. `styles` must already be prepared for this document
    /// (`LayerStyleCache.prepare`), so each chunk can load the extra source pixels its effects reach.
    func encode(_ plan: [RenderLayer], styles: LayerStyleCache, into output: CompositePlane, region: IntRect,
                command: any MTLCommandBuffer, mipLevels: [any MTLTexture] = [],
                mipDirty: IntRect = .zero, outputMode: ColorMode = .rgb, exactOutput: Bool = false,
                float32Readback: Bool = false) throws {
        // A fresh texture snapshot per chunk bounds temporary uploads and layer-mask crops.
        // Each styled source includes its halo, even when the chunk is at the canvas edge.
        try region.forEachChunk(width: 2048, height: 2048) { rect in
            let cache = LayerTextureCache()
            try cache.prepare(plan, region: rect, context: context, styleBounds: styles)
            let pass = try CompositePass(context: context, command: .legacy(command), cache: cache, styles: styles,
                                         exactOutput: exactOutput, float32Readback: float32Readback)
            defer { pass.finish() }
            try pass.encode(plan, into: output, region: rect, background: plan.first { $0.isExposed }, outputMode: outputMode)
        }
        try encodeMipmaps(mipLevels, dirty: mipDirty, command: .legacy(command))
    }

    func encodeMipmaps(_ levels: [any MTLTexture], dirty: IntRect, command: FrameCommand) throws {
        guard levels.count > 1 else { return }
        let pass = try CompositePass(context: context, command: command, cache: LayerTextureCache(),
                                     styles: LayerStyleCache())
        defer { pass.finish() }
        try pass.updateMipmaps(levels, dirty: dirty)
    }
}

extension IntRect {
    func forEachChunk(width: Int, height: Int, _ body: (IntRect) throws -> Void) rethrows {
        for y in stride(from: minY, to: maxY, by: height) {
            for x in stride(from: minX, to: maxX, by: width) {
                try body(IntRect(x: x, y: y, width: min(width, maxX - x), height: min(height, maxY - y)))
            }
        }
    }
}
