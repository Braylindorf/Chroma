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
        guard document.bitDepth == .sixteen, document.colorMode == .rgb || document.colorMode == .grayscale,
              !document.bounds.isEmpty else {
            throw RenderError.commandFailure("The exact composite requires a 16-bit RGB or Grayscale document.")
        }
        // Effects and fills measure themselves against the canvas, so a partial region keeps the document's.
        let canvas = canvas ?? document.bounds
        let region = region?.intersection(effectDomain ?? canvas) ?? document.bounds
        let bounds = selection.map { ($0.bounds ?? .zero).intersection(region) } ?? region
        guard !bounds.isEmpty else { throw RenderError.commandFailure("There are no selected pixels to copy.") }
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

    private static func exactStyleBakeRegion(_ layer: Layer, style: LayerStyle) -> IntRect? {
        guard let raster = layer.raster, let plane = raster.planeBounds() else { return nil }
        let pad = LayerStyleParameters.extent(style)
        return plane.union(raster.contentBounds()?.insetBy(dx: -pad, dy: -pad) ?? .zero)
    }

    /// Bakes the styled source over transparency. The layer blend and clipping still apply in its stack.
    package func bakingExactStyle(for layer: Layer, in document: Document) throws -> RasterContent {
        if let reason = Self.exactStyleBakeReason(layer) { throw RenderError.commandFailure(reason) }
        guard let raster = layer.raster, let style = layer.style,
              let region = Self.exactStyleBakeRegion(layer, style: style) else {
            throw RenderError.commandFailure("The styled layer has no samples to rasterize.")
        }
        var isolated = document
        var visible = layer
        visible.isVisible = true
        visible.blendMode = .normal
        visible.isClippingMask = false
        isolated.layers = [visible]
        return try rasterizingExact16(isolated, retaining: raster, region: region,
                                      effectDomain: region.union(document.bounds))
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
