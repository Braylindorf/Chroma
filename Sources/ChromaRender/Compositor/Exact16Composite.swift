import ChromaCore
import Foundation
import Metal

extension Compositor {
    /// Composites in Float32 and returns straight device words. The optional white matte is applied
    /// after the stack is resolved, so it doesn't change the backdrop seen by blend modes.
    package func rasterizingExact16(_ document: Document, only layers: Set<LayerID>? = nil,
                                    whiteMatte: Bool = false, retaining baseline: RasterContent? = nil,
                                    selection: Selection? = nil, region: IntRect? = nil,
                                    canvas: IntRect? = nil, effectDomain: IntRect? = nil) throws -> RasterContent {
        if let reason = Document.exactCompositeReason(mode: document.colorMode, depth: document.bitDepth) {
            throw RenderError.commandFailure(reason)
        }
        guard !document.bounds.isEmpty else { throw RenderError.commandFailure("The canvas is empty.") }
        // Effects and fills measure themselves against the canvas, so a partial region keeps the document's.
        let canvas = canvas ?? document.bounds
        let region = region?.intersection(effectDomain ?? canvas) ?? document.bounds
        let bounds = selection.map { ($0.bounds ?? .zero).intersection(region) } ?? region
        guard !bounds.isEmpty else { throw RenderError.commandFailure("There are no selected pixels to copy.") }
        try Task.checkCancellation()
        let output = try LayerTreeStack.run(ifNeeded: LayerTreeStack.needsWorker(document)) {
            try self.rasterizeStack(document, only: layers, whiteMatte: whiteMatte, retaining: baseline,
                                    selection: selection, bounds: bounds, canvas: canvas, effectDomain: effectDomain)
        }
        try Task.checkCancellation()
        return output
    }

    private func rasterizeStack(_ document: Document, only layers: Set<LayerID>?, whiteMatte: Bool,
                                retaining baseline: RasterContent?, selection: Selection?, bounds: IntRect,
                                canvas: IntRect, effectDomain: IntRect?) throws -> RasterContent {
        let plan = RenderLayer.plan(document, only: layers)
        let styles = LayerStyleCache()
        _ = styles.prepare(plan, canvas: canvas, light: document.globalLight, scopeChanged: false, effectDomain: effectDomain)
        let step = Self.compositeChunk
        let styleBake = effectDomain != nil
        // Thin styled regions can use wider chunks at the same maximum pixel count.
        let width = styleBake && bounds.height <= step / 2 ? step * 2 : step
        let height = styleBake && bounds.width <= step / 2 ? step * 2 : step
        let size = IntSize(width: min(bounds.width, width), height: min(bounds.height, height))
        let texture = try context.makeCompositeTexture(size, storage: .private, format: .rgba32Float)
        guard let words = context.device.makeBuffer(length: size.area * MemoryLayout<SIMD4<UInt16>>.stride,
                                                    options: .storageModeShared) else {
            throw RenderError.textureAllocation(size)
        }
        precondition(baseline == nil || baseline?.surface.format == .rgba16u)
        var raster = baseline ?? RasterContent(format: .rgba16u, at: bounds.origin)
        raster.declaredExtent = bounds.offset(by: .zero - raster.offset)
        func render(_ rect: IntRect) throws {
            try Task.checkCancellation()
            try autoreleasepool {
                let command = try makeCompositeCommand()
                try encode(plan, styles: styles, into: CompositePlane(texture: texture, origin: rect.origin),
                           region: rect, command: command, outputMode: document.colorMode, exactOutput: true)
                let coverage: (any MTLBuffer)?
                if let selection {
                    coverage = selection.mask.cropped(to: rect).data.withUnsafeBytes {
                        $0.baseAddress.flatMap { context.device.makeBuffer(bytes: $0, length: rect.area, options: .storageModeShared) }
                    }
                    guard coverage != nil else { throw RenderError.textureAllocation(rect.size) }
                } else {
                    coverage = nil
                }
                let flags: UInt32 = (whiteMatte ? 1 : 0) | (coverage != nil ? 2 : 0)
                var args = SIMD2(UInt32(rect.width), flags)
                try context.encodeFilterGrid("chroma_encode_exact16_composite", on: command,
                                             width: rect.width, height: rect.height) {
                    $0.setTexture(texture, index: 0)
                    $0.setBuffer(words, offset: 0, index: 0)
                    $0.setBytes(&args, length: MemoryLayout.size(ofValue: args), index: 1)
                    $0.setBuffer(coverage ?? words, offset: 0, index: 2)
                }
                try complete(command)
                raster.writeExact16Words(in: rect, from: words.contents(), preservingHiddenColor: baseline != nil)
                styles.trim()
            }
        }
        if styleBake {
            try bounds.forEachStyleReadbackChunk(width: width, height: height, render)
        } else {
            try bounds.forEachChunk(width: width, height: height, render)
        }
        return raster
    }

    /// Whether this layer has editable pixels and active effects to bake.
    package static func exactStyleBakeReason(_ layer: Layer) -> String? {
        guard layer.style?.hasVisibleEffects == true, layer.raster?.surface.format == .rgba16u else {
            return "Select an exact pixel, type or shape layer with active effects."
        }
        if layer.locks.contains(.pixels) || layer.locks.contains(.transparency) { return "Unlock pixels and transparency first." }
        return nil
    }

    private struct OffCanvasPaint: LocalizedError {
        let name: String
        var errorDescription: String? {
            "Rasterizing “\(name)” would discard pixels outside the canvas. Enlarge the canvas first."
        }
    }

    /// With Transparency Shapes Layer off, even an empty source can paint the whole canvas.
    /// The canvas edge then ends the shape, so replacing an off-canvas source would discard its paint.
    private static func canvasStyleBakeRegion(_ layer: Layer, in document: Document) throws -> IntRect? {
        guard !layer.transparencyShapesLayer, let raster = layer.raster, let style = layer.style else { return nil }
        if let paint = raster.contentBounds(), !document.bounds.contains(paint) {
            throw OffCanvasPaint(name: layer.name)
        }
        let pad = LayerStyleParameters.extent(style)
        return document.bounds.insetBy(dx: -pad, dy: -pad)
    }

    private static func exactStyleBakeRegion(_ layer: Layer, style: LayerStyle, in document: Document) -> IntRect? {
        guard let raster = layer.raster, let plane = raster.planeBounds() else { return nil }
        let pad = LayerStyleParameters.extent(style)
        var content = raster.contentBounds()
        if let shape = layer.activeEffectShapeMask {
            let shapeBounds = shape.effectiveOutside == 0 ? shape.effectiveBounds : document.bounds
            content = content.map { $0.union(shapeBounds) } ?? shapeBounds
        }
        return plane.union(content?.insetBy(dx: -pad, dy: -pad) ?? .zero)
    }

    /// Bakes the styled source over transparency. The layer blend and clipping still apply in its stack.
    package func bakingExactStyle(for layer: Layer, in document: Document) throws -> RasterContent {
        if let reason = Self.exactStyleBakeReason(layer) { throw RenderError.commandFailure(reason) }
        guard let raster = layer.raster, let style = layer.style,
              let region = try Self.canvasStyleBakeRegion(layer, in: document) ?? Self.exactStyleBakeRegion(layer, style: style, in: document) else {
            throw RenderError.commandFailure("The styled layer has no samples to rasterize.")
        }
        return try rasterizingExact16(Self.isolatingStyle(layer, in: document), retaining: raster, region: region,
                                      effectDomain: region.union(document.bounds))
    }

    package static func canBakePatternStyle(_ layer: Layer) -> Bool {
        guard layer.style?.isEnabled == true, let effect = layer.style?.patternOverlay,
              effect.isEnabled, effect.isValid else { return false }
        return layer.raster != nil || [.solidColor, .gradientFill, .patternFill].contains(layer.kind)
    }

    package static func patternStyleBakeReason(_ layer: Layer, in document: Document) -> String? {
        if let reason = InkOperation.layerEffects.reason(mode: document.colorMode, depth: document.bitDepth) { return reason }
        guard canBakePatternStyle(layer) else { return "Select a layer with an active Pattern Overlay." }
        if layer.locks.contains(.pixels) || layer.locks.contains(.transparency) { return "Unlock pixels and transparency first." }
        if !layer.masksShapeEffects, layer.raster?.surface.isEmpty == true { return "“\(layer.name)” has no pixels to rasterize." }
        return nil
    }

    /// Bakes a Pattern Overlay style into the document storage format.
    package func bakingPatternStyle(for layer: Layer, in document: Document) throws -> RasterContent {
        if let reason = Self.patternStyleBakeReason(layer, in: document) { throw RenderError.commandFailure(reason) }
        if layer.raster?.surface.format == .rgba16u { return try bakingExactStyle(for: layer, in: document) }
        var content = layer.raster.flatMap { $0.surface.allocatedBounds?.offset(by: $0.offset) }
        if let shape = layer.activeEffectShapeMask {
            let shapeBounds = shape.effectiveOutside == 0 ? shape.effectiveBounds : document.bounds
            content = content.map { $0.union(shapeBounds) } ?? shapeBounds
        }
        let padded = content.map { bounds in
            let extent = layer.style.map(LayerStyleParameters.extent) ?? 0
            return bounds.insetBy(dx: -extent, dy: -extent)
        }
        let region = try Self.canvasStyleBakeRegion(layer, in: document) ?? padded ?? document.bounds
        let isolated = Self.isolatingStyle(layer, in: document)
        let source = try MetalCompositeBands(isolated, context: context, region: region,
                                             exactOutput: true,
                                             effectDomain: region.union(document.bounds))
        var raster = try source.rasterizingTransfer(from: document.colorProfile, to: document.colorProfile,
                                                    format: document.pixelFormat, settings: .init())
        raster.offset = region.origin
        return raster
    }

    private static func isolatingStyle(_ layer: Layer, in document: Document) -> Document {
        var isolated = document
        var visible = layer
        visible.isVisible = true
        visible.blendMode = .normal
        visible.isClippingMask = false
        isolated.layers = [visible]
        return isolated
    }
}

private extension IntRect {
    /// Align interior chunk edges to effect tiles so a tile's halo is built once.
    func forEachStyleReadbackChunk(width: Int, height: Int, _ body: (IntRect) throws -> Void) rethrows {
        func end(_ start: Int, _ limit: Int, _ span: Int) -> Int {
            let next = start + span
            return next >= limit ? limit : floorDiv(next, Tile.size) * Tile.size
        }

        var y = minY
        while y < maxY {
            let bottom = end(y, maxY, height)
            var x = minX
            while x < maxX {
                let right = end(x, maxX, width)
                try body(IntRect(x: x, y: y, width: right - x, height: bottom - y))
                x = right
            }
            y = bottom
        }
    }
}
