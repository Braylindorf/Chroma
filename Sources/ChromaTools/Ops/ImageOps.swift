// Image-menu operations on whole documents.
import ChromaCore
import CoreGraphics
import Foundation

public enum Anchor: String, Codable, Sendable, CaseIterable {
    case topLeft, top, topRight, left, center, right, bottomLeft, bottom, bottomRight

    var fraction: IntPoint {
        let x: Int = switch self {
        case .topLeft, .left, .bottomLeft: 0
        case .top, .center, .bottom: 1
        case .topRight, .right, .bottomRight: 2
        }
        let y: Int = switch self {
        case .topLeft, .top, .topRight: 0
        case .left, .center, .right: 1
        case .bottomLeft, .bottom, .bottomRight: 2
        }
        return IntPoint(x: x, y: y)
    }
}

public enum CanvasRotation: Sendable, Equatable {
    case clockwise90, counterClockwise90, half
    case arbitrary(degrees: Double)
}

public enum ImageOps {
    package static let maximumSide = 300_000

    /// A sparse canvas can be much larger than a new selection or layer mask. Check the
    /// final storage depth before sampling, queuing work or allocating its first buffer.
    package static func newMaskReason(_ size: IntSize, word: Bool = false) -> String? {
        guard !size.isEmpty, size.width <= GrayBuffer.maximumMaskBytes / (word ? 2 : 1) / size.height else {
            return word
                ? "This canvas is too large for a 16-bit layer mask. Reduce the canvas size first."
                : "This canvas is too large for a selection or layer mask. Reduce the canvas size first."
        }
        return nil
    }

    /// Selection coverage is dense, even on an empty canvas. Permit an existing large
    /// selection to shrink or turn in place, but cap growth like a byte layer mask.
    package static func fitsSelection(_ size: IntSize, in doc: Document) -> Bool {
        guard let selection = doc.selection else { return true }
        return !size.isEmpty && size.width <= max(selection.mask.data.count, GrayBuffer.maximumMaskBytes) / size.height
    }

    /// A resize may keep or shrink a side that was already over the limit when the file opened.
    package static func fitsCanvas(_ size: IntSize, from current: IntSize = .zero) -> Bool {
        size.width <= max(maximumSide, current.width) && size.height <= max(maximumSide, current.height)
    }

    struct CanvasSizeError: LocalizedError {
        var errorDescription: String? {
            "The document can be at most \(ImageOps.maximumSide.formatted()) pixels each way."
        }
    }

    /// Resamples every layer, its mask, and the selection to `size`.
    public static func resizeImage(_ doc: Document, to size: IntSize, interpolation: Interpolation, resolution: Double? = nil) -> Document {
        guard InkOperation.imageSize.reason(mode: doc.colorMode, depth: doc.bitDepth) == nil,
              !size.isEmpty, !doc.size.isEmpty else { return doc }
        let scale = CGSize(width: Double(size.width) / Double(doc.size.width),
                           height: Double(size.height) / Double(doc.size.height))
        let mapping = ImageMapping(CGAffineTransform(scaleX: scale.width, y: scale.height))
        guard var out = mapped(doc, to: size, mapping: mapping, interpolation: interpolation,
                               area: interpolation == .bicubic && (scale.width < 1 || scale.height < 1), scale: scale)
        else { return doc }
        if let resolution, resolution.isFinite, resolution > 0 { out.resolution = resolution }
        return out
    }

    /// Changes the canvas size, moving content by the anchor. Any fill is placed beneath existing pixels.
    public static func resizeCanvas(_ doc: Document, to size: IntSize, anchor: Anchor, fill: RGBA?) -> Document {
        if let format = doc.inkFormat {
            guard let fill, fill.a > 0, !size.isEmpty, size != doc.size,
                  size.width > doc.size.width || size.height > doc.size.height else {
                return resizeInkCanvas(doc, to: size, anchor: anchor, fill: nil)
            }
            guard let profile = doc.cmykProfile,
                  let ink = fill == .white ? CMYKSample.paper(format) : try? profile.separating(fill, from: .sRGB, format: format)
            else { return doc }
            return resizeInkCanvas(doc, to: size, anchor: anchor, fill: ink)
        }
        return resizeCanvas(doc, to: size, anchor: anchor, extending: fill.map { color in
            { additions, out in
                guard color.a > 0 else { return }
                extendRGBBackground(&out, additions: additions, fill: color)
            }
        })
    }

    /// Changes canvas dimensions using a native ink recipe for the added area.
    package static func resizeInkCanvas(_ doc: Document, to size: IntSize, anchor: Anchor, fill: CMYKSample?) -> Document {
        guard let format = doc.inkFormat else { return doc }
        return resizeCanvas(doc, to: size, anchor: anchor, extending: fill.map { sample in
            { additions, out in
                guard sample.alpha > 0 else { return }
                if let bottom = out.layers.first, bottom.inkRaster != nil, bottom.locks.contains(.position),
                   bottom.vectorMask?.affectsCoverage != true {
                    out.layers[0].withInks { raster in
                        for area in additions { raster.fillUnder(area, with: sample) }
                    }
                } else {
                    var raster = CMYKRaster(format: format)
                    for area in additions { raster.fill(area, with: sample) }
                    out.layers.insert(Layer(name: "Canvas Fill", content: .inks(raster)), at: 0)
                }
            }
        })
    }

    private static func resizeCanvas(_ doc: Document, to size: IntSize, anchor: Anchor,
                                     extending: (([IntRect], inout Document) -> Void)?) -> Document {
        guard InkOperation.canvasSize.reason(mode: doc.colorMode, depth: doc.bitDepth) == nil,
              !size.isEmpty, size != doc.size, fitsCanvas(size, from: doc.size) else { return doc }
        let fraction = anchor.fraction
        let offset = IntPoint(x: anchoredDelta(size.width - doc.size.width, fraction.x),
                              y: anchoredDelta(size.height - doc.size.height, fraction.y))
        var out = cropFrame(doc, to: IntRect(origin: .zero - offset, size: size), deletePixels: false)
        guard out.size == size else { return doc }
        if let extending {
            let oldBounds = doc.bounds.offset(by: offset).intersection(out.bounds)
            let additions = [
                IntRect(x: 0, y: 0, width: size.width, height: oldBounds.minY),
                IntRect(x: 0, y: oldBounds.maxY, width: size.width, height: size.height - oldBounds.maxY),
                IntRect(x: 0, y: oldBounds.minY, width: oldBounds.minX, height: oldBounds.height),
                IntRect(x: oldBounds.maxX, y: oldBounds.minY, width: size.width - oldBounds.maxX, height: oldBounds.height)
            ].filter { !$0.isEmpty }
            if !additions.isEmpty { extending(additions, &out) }
        }
        return out
    }

    private static func extendRGBBackground(_ doc: inout Document, additions: [IntRect], fill: RGBA) {
        let format = doc.pixelFormat
        let constrained = doc.constrainColor(fill)
        if let bottom = doc.layers.first, bottom.kind == .pixels, bottom.locks.contains(.position),
           bottom.vectorMask?.affectsCoverage != true {
            doc.layers[0].withPixels {
                if $0.surface.format != .rgba16u, format != .rgba16u {
                    $0.surface = $0.surface.converted(to: format)
                }
                let color = $0.surface.format == .rgba16u ? constrained : fill
                fillAreas(additions, color: color, raster: &$0)
            }
        } else {
            var layer = Layer.pixels("Canvas Fill", format: format)
            layer.withPixels { fillAreas(additions, color: format == .rgba16u ? constrained : fill, raster: &$0) }
            doc.layers.insert(layer, at: 0)
        }
    }

    /// Rotates the canvas around its center and expands it to contain the rotated image.
    public static func rotateCanvas(_ doc: Document, _ rotation: CanvasRotation, interpolation: Interpolation = .bicubic) -> Document {
        (try? rotatingCanvas(doc, rotation, interpolation: interpolation)) ?? doc
    }

    /// Throws for an oversized canvas. Returns nil when a layer or mask is too large to turn.
    package static func rotatingCanvas(_ doc: Document, _ rotation: CanvasRotation,
                                       interpolation: Interpolation = .bicubic) throws -> Document? {
        guard InkOperation.rotate.reason(mode: doc.colorMode, depth: doc.bitDepth) == nil,
              let geometry = rotationGeometry(doc.size, rotation), !geometry.size.isEmpty else { return doc }
        guard !geometry.transform.isIdentity else { return doc }
        guard fitsCanvas(geometry.size) else { throw CanvasSizeError() }
        return mapped(doc, to: geometry.size, mapping: ImageMapping(geometry.transform), interpolation: interpolation,
                      boundedSolidFills: !geometry.isQuarterTurn)
    }

    /// Mirrors the image, including masks and selection, about the canvas center.
    public static func flipCanvas(_ doc: Document, horizontal: Bool) -> Document {
        flippingCanvas(doc, horizontal: horizontal) ?? doc
    }

    /// `flipCanvas`, or nil when part of the document can't be mirrored.
    package static func flippingCanvas(_ doc: Document, horizontal: Bool) -> Document? {
        mapped(doc, to: doc.size, mapping: ImageMapping(flip(doc.size, horizontal: horizontal)),
               interpolation: .nearestNeighbor)
    }

    /// Check before recording a history step or exporting a cropped copy. A refused crop returns the input.
    package static func cropSizeRefusal(_ size: IntSize) -> String? {
        if size.isEmpty { return "The crop frame is too small." }
        return fitsCanvas(size) ? nil : CanvasSizeError().localizedDescription
    }

    /// Crops in document coordinates. A nondestructive crop keeps off-canvas pixels via offsets.
    public static func crop(_ doc: Document, to rect: IntRect, deletePixels: Bool = true) -> Document {
        guard cropSizeRefusal(rect.size) == nil else { return doc }
        return cropFrame(doc, to: rect, deletePixels: deletePixels)
    }

    /// The caller checks the side limits. A sized crop can use a larger intermediate frame before resampling.
    static func cropFrame(_ doc: Document, to rect: IntRect, deletePixels: Bool,
                          shouldContinue: () -> Bool = { true }) -> Document {
        guard InkOperation.crop.reason(mode: doc.colorMode, depth: doc.bitDepth) == nil,
              !rect.isEmpty, fitsSelection(rect.size, in: doc) else { return doc }
        let delta = IntPoint(x: -rect.x, y: -rect.y)
        var out = doc
        out.size = rect.size
        if let selection = doc.selection {
            let cropped = Selection(mask: selection.mask.coverage(in: rect))
            out.selection = cropped.isEmpty ? nil : cropped
        }
        let colorSpace = doc.colorSpace
        let shift = CGAffineTransform(translationX: Double(delta.x), y: Double(delta.y))
        let bounds = out.bounds
        walk(&out.layers) { layer in
            guard shouldContinue() else { return }
            let oldGradientBounds = gradientBounds(layer, in: doc.bounds)
            if var board = layer.artboard {
                board.rect = board.rect.offset(by: delta)
                layer.artboard = board
            }
            VectorGeometry.translate(&layer, by: delta, colorSpace: colorSpace, format: doc.pixelFormat)
            if deletePixels {
                clipRaster(&layer, to: bounds, format: doc.pixelFormat)
                if var mask = layer.mask, !bounds.contains(mask.bounds.offset(by: mask.origin)) {
                    let kept = mask.bounds.offset(by: mask.origin).intersection(bounds)
                    let local = kept.offsetBy(dx: -mask.origin.x, dy: -mask.origin.y)
                    if let words = mask.wordBuffer {
                        mask.setWordBuffer(words.cropped(to: local, outside: UInt16(mask.defaultValue) * 257))
                    } else {
                        mask.buffer = mask.buffer.coverage(in: local, outside: mask.defaultValue)
                    }
                    mask.origin = kept.isEmpty ? .zero : kept.origin
                    mask.touch()
                    layer.mask = mask
                }
            }
            if layer.mask?.featherCanvas != nil { layer.mask?.featherCanvas = bounds.size }
            mapGradient(&layer, from: oldGradientBounds, newCanvas: bounds, by: shift)
        }
        guard shouldContinue() else { return doc }
        out.guides = mappedGuides(doc.guides, by: shift)
        out.mapAnnotations(by: shift)
        return out
    }

    /// Text and shapes keep their whole outline, so they keep all of its drawing too.
    static func clipRaster(_ layer: inout Layer, to bounds: IntRect, format: PixelFormat) {
        if layer.withInks({ $0.clip(to: bounds) }) != nil { return }
        guard layer.kind != .text, layer.kind != .shape else { return }
        layer.withRaster { raster in
            if raster.surface.format == format || raster.surface.format == .rgba16u || format == .rgba16u {
                raster = raster.clipping(to: bounds)
            } else {
                if let clipped = ImageResampler.raster(raster, source: bounds, mapping: ImageMapping(.identity),
                                                       interpolation: .nearestNeighbor, format: format) {
                    raster = clipped
                }
            }
        }
    }

    /// Rectifies a convex, canvas-bound quadrilateral. Preserves the layer stack and warps layer masks
    /// with the same inverse homography as pixels. Text and shape layers become pixel layers.
    static func perspectiveCrop(_ doc: Document, corners: [CGPoint], size: IntSize, resolution: Double,
                                interpolation: Interpolation, shouldContinue: () -> Bool) throws -> (Document, String?) {
        if let reason = ToolID.perspectiveCrop.unavailableReason(mode: doc.colorMode, depth: doc.bitDepth,
                                                                exact16Reason: doc.exact16BitEditingUnavailableReason) {
            throw PerspectiveCropError(reason: reason)
        }
        let output = IntRect(size: size)
        let docBounds = doc.bounds.cgRect
        guard !output.isEmpty, fitsCanvas(size),
              resolution.isFinite, resolution > 0,
              corners.allSatisfy({ $0.x >= 0 && $0.y >= 0 && $0.x <= docBounds.maxX && $0.y <= docBounds.maxY }),
              let mapping = ImageMapping(rectifying: corners, to: output) else {
            throw PerspectiveCropError(reason: "Draw a convex crop quadrilateral inside the canvas.")
        }
        let layers = doc.allLayers
        guard !layers.contains(where: { $0.inkRaster != nil }) else {
            throw PerspectiveCropError(reason: "Perspective Crop cannot resample native CMYK layers.")
        }
        var result = doc
        result.resolution = resolution
        if output == doc.bounds, mapping.integerTranslation == .zero { return (result, nil) }
        if doc.selection != nil, output.area > 67_108_864 {
            throw PerspectiveCropError(reason: "The crop output is too large to transform the selection.")
        }
        result.size = size
        let plane = closedPath(corners)
        let source = IntRect(enclosing: boundingRect(corners)).intersection(doc.bounds)
        var rasterized = false
        var bakedGradient = false
        var bakedPattern = false
        func rectify(_ layer: inout Layer) throws {
            guard shouldContinue() else { throw CancellationError() }
            if var board = layer.artboard {
                let rect = mapping.rectifiedBounds(of: board.rect, in: plane).intersection(output)
                // A board completely outside the crop remains editable but contributes no pixels.
                board.rect = rect.isEmpty
                    ? IntRect(x: -board.rect.width, y: -board.rect.height, width: board.rect.width, height: board.rect.height)
                    : rect
                layer.artboard = board
            }
            if layer.kind == .text || layer.kind == .shape, let raster = layer.raster {
                layer.content = .pixels(raster)
                rasterized = true
            }
            let fillFormat: PixelFormat?
            if case .gradientFill(let fill) = layer.content {
                layer.content = .pixels(fill.raster(in: source, referenceCanvas: doc.bounds, for: layer, format: .rgba32f))
                fillFormat = doc.pixelFormat == .rgba16u ? .rgba32f : doc.pixelFormat
                bakedGradient = true
            } else if case .patternFill(let fill) = layer.content {
                layer.content = .pixels(fill.raster(in: source, format: .rgba32f))
                fillFormat = doc.pixelFormat == .rgba16u ? .rgba32f : doc.pixelFormat
                bakedPattern = true
            } else {
                fillFormat = nil
            }
            try layer.withPixels { raster in
                guard let warped = ImageResampler.raster(raster, source: source, mapping: mapping, interpolation: interpolation,
                                                         clip: output, format: fillFormat, sourcePlane: plane,
                                                         shouldContinue: shouldContinue) else {
                    throw PerspectiveCropError(reason: "Couldn’t resample the crop at the requested size.")
                }
                raster = warped
                if fillFormat != nil, doc.pixelFormat == .rgba16u {
                    raster.surface = raster.surface.converted(to: .rgba16u)
                }
            }
            guard VectorMaskGeometry.apply(&layer, mapping: mapping) else {
                throw PerspectiveCropError(reason: "The perspective crop would send the vector mask outside the supported coordinates.")
            }
            if var mask = layer.mask {
                let stored = mask.bounds.offset(by: mask.origin)
                mask.adjustments = mask.adjustments.scaled(by: VectorMask.featherScale(of: mapping.forward, at: stored))
                let bounds = mapping.rectifiedBounds(of: stored, in: plane).intersection(output)
                guard bounds.area <= 67_108_864 else {
                    throw PerspectiveCropError(reason: "The crop output is too large to transform a layer mask.")
                }
                if let words = mask.wordBuffer {
                    mask.setWordBuffer(ImageResampler.gray16(words, origin: mask.origin, output: bounds, mapping: mapping,
                                                            interpolation: interpolation, outside: UInt16(mask.defaultValue) * 257))
                } else {
                    mask.buffer = ImageResampler.gray(mask.buffer, origin: mask.origin, output: bounds, mapping: mapping,
                                                      interpolation: interpolation, outside: mask.defaultValue, sourcePlane: plane)
                }
                if mask.featherCanvas != nil { mask.featherCanvas = size }
                mask.origin = bounds.isEmpty ? .zero : bounds.origin
                mask.touch()
                layer.mask = mask
            }
            try layer.withChildren { children in
                for i in children.indices { try rectify(&children[i]) }
            }
        }
        for i in result.layers.indices { try rectify(&result.layers[i]) }
        guard shouldContinue() else { throw CancellationError() }
        if let selection = doc.selection {
            let mask = ImageResampler.gray(selection.mask, origin: .zero, output: output, mapping: mapping,
                                           interpolation: interpolation, sourcePlane: plane)
            let warped = Selection(mask: mask)
            result.selection = warped.isEmpty ? nil : warped
        }
        result.guides = doc.guides.compactMap { guide in
            let horizontal = guide.orientation == .horizontal
            let p = mapping.point(CGPoint(x: horizontal ? 0 : guide.position, y: horizontal ? guide.position : 0))
            let q = mapping.point(CGPoint(x: horizontal ? Double(doc.size.width) : guide.position,
                                          y: horizontal ? guide.position : Double(doc.size.height)))
            var mapped = guide
            if abs(p.x - q.x) < 1e-6, (0...Double(size.width)).contains(p.x) {
                mapped.orientation = .vertical
                mapped.position = p.x
            } else if abs(p.y - q.y) < 1e-6, (0...Double(size.height)).contains(p.y) {
                mapped.orientation = .horizontal
                mapped.position = p.y
            } else { return nil }
            return mapped
        }
        result.colorSamplers = doc.colorSamplers.compactMap { sampler in
            guard plane.contains(sampler.location) else { return nil }
            let point = mapping.point(sampler.location)
            guard output.cgRect.contains(point) else { return nil }
            return ColorSampler(id: sampler.id, at: ColorSampler.snapped(point))
        }
        result.slices = doc.slices.compactMap { slice in
            let rect = mapping.rectifiedBounds(of: slice.rect, in: plane).intersection(output)
            return rect.isEmpty ? nil : Slice(id: slice.id, rect: rect, name: slice.name)
        }
        var notices: [String] = []
        if rasterized { notices.append("Rasterized text and shape layers.") }
        if bakedGradient { notices.append("Rasterized gradient fill layers.") }
        if bakedPattern { notices.append("Rasterized pattern fill layers.") }
        if result.guides.count < doc.guides.count { notices.append("Removed guides that no longer fit the canvas axes.") }
        if let transform = mapping.affine {
            result.paths = doc.paths.map { $0.applying(transform) }
            result.workPath = doc.workPath?.applying(transform)
        } else if !doc.paths.isEmpty || doc.workPath != nil {
            result.paths = []
            result.workPath = nil
            result.activePathID = nil
            notices.append("Cleared paths that cannot represent the perspective transform.")
        }
        return (result, notices.isEmpty ? nil : notices.joined(separator: " "))
    }

    /// Trims transparent (or top-left-colored) borders of the visible composite.
    public static func trim(_ doc: Document, transparent: Bool = true) -> Document {
        (try? trim(doc, transparent: transparent, renderedBounds: nil)) ?? doc
    }

    /// The app supplies the renderer for effects that the point-sampled composite can't draw.
    package static func trim(_ doc: Document, transparent: Bool = true,
                             renderedBounds: (@Sendable (Document, Bool) throws -> IntRect?)?) throws -> Document {
        guard InkOperation.trim.reason(mode: doc.colorMode, depth: doc.bitDepth) == nil,
              !doc.size.isEmpty else { return doc }
        let deep = try LayerTreeStack.needsWorker(doc)
        let needsRender = renderedBounds != nil && doc.inkFormat == nil && doc.layerTree.contains {
            $0.layer.isVisible && ($0.layer.style?.drawsEffects == true
                || (!$0.layer.transparencyShapesLayer && $0.layer.separatesClippedLayers))
        }
        let rendered = needsRender ? try renderedBounds?(doc, transparent) : nil
        // Both sampling and cropping recurse through the layer tree. Deep trees
        // must stay on the reserved stack, including per-pixel work.
        return try LayerTreeStack.run(ifNeeded: deep) {
            let bounds: IntRect?
            if needsRender {
                bounds = rendered
            } else if doc.inkFormat != nil {
                bounds = try doc.inkTrimBounds(transparent: transparent)
            } else {
                bounds = TrimComposite.bounds(doc, transparent: transparent, serial: deep)
            }
            // Unlike a user-entered crop, trim can only reduce the existing dimensions.
            guard let bounds, bounds != doc.bounds, doc.bounds.contains(bounds) else { return doc }
            // Fill can hide the source of a visible shadow. Preserve off-canvas sources and masks.
            return cropFrame(doc, to: bounds, deletePixels: !needsRender)
        }
    }

    /// Flips one layer's pixels about the canvas center, including a linked mask.
    public static func flipLayer(_ doc: Document, _ id: LayerID, horizontal: Bool) -> Document {
        flippingLayer(doc, id, horizontal: horizontal) ?? doc
    }

    static func flippingLayer(_ doc: Document, _ id: LayerID, horizontal: Bool) -> Document? {
        flippingLayers(doc, selected: [id], horizontal: horizontal)
    }

    static func flippingLayers(_ doc: Document, selected: Set<LayerID>? = nil, horizontal: Bool) -> Document? {
        guard let targets = try? TransformLayers(doc, target: .canvasFlip, selected: selected) else { return nil }
        let mapping = ImageMapping(flip(doc.size, horizontal: horizontal))
        for member in targets.members {
            if let mask = member.linkedMask, !mask.bounds.isEmpty,
               TransformContent.mappedMaskBounds(mask, mapping: mapping) == nil { return nil }
        }
        let ids = targets.members.map(\.id)
        return TransformWorker.finish(layerCount: ids.count) {
            let colorSpace = doc.colorSpace
            var out = doc
            for id in ids {
                var mapped = true
                out.updateLayer(id) {
                    let oldGradientBounds = gradientBounds($0, in: doc.bounds)
                    mapped = mapLayer(&$0, mapping: mapping, interpolation: .nearestNeighbor, area: false,
                                      colorSpace: colorSpace, format: doc.pixelFormat, linkedMasksOnly: true, movesStoredPixels: true)
                    mapGradient(&$0, from: oldGradientBounds, newCanvas: doc.bounds,
                                by: mapping.affine ?? .identity)
                }
                if !mapped { return nil }
            }
            return out
        }
    }

    /// Rotates one layer (and a group's children) by `degrees` clockwise on screen about the center of its
    /// content, with its masks and editable text and shape geometry. Native ink documents are returned unchanged:
    /// resampling has no native CMYK implementation.
    public static func rotateLayer(_ doc: Document, _ id: LayerID, degrees: Double, interpolation: Interpolation) -> Document {
        rotatingLayer(doc, id, degrees: degrees, interpolation: interpolation) ?? doc
    }

    package static func rotatingLayer(_ doc: Document, _ id: LayerID, degrees: Double, interpolation: Interpolation) -> Document? {
        guard InkOperation.rotate.reason(mode: doc.colorMode, depth: doc.bitDepth) == nil,
              degrees.isFinite, degrees.truncatingRemainder(dividingBy: 360) != 0, let target = doc.layer(id) else { return nil }
        var content: CGRect?
        func collect(_ layer: Layer) {
            if let raster = layer.raster,
               let b = raster.contentBounds() ?? (raster.surface.format == .rgba16u ? raster.planeBounds() : nil) {
                content = content.map { $0.union(b.cgRect) } ?? b.cgRect
            }
            for child in layer.children ?? [] { collect(child) }
        }
        collect(target)
        let pivot = content.map { CGPoint(x: $0.midX, y: $0.midY) } ?? CGPoint(x: Double(doc.size.width) / 2, y: Double(doc.size.height) / 2)
        let affine = CGAffineTransform(translationX: -pivot.x, y: -pivot.y)
            .concatenating(CGAffineTransform(rotationAngle: degrees * .pi / 180))
            .concatenating(CGAffineTransform(translationX: pivot.x, y: pivot.y))
        let mapping = ImageMapping(affine)
        var out = doc
        var mappedAll = true
        out.updateLayer(id) { layer in
            let oldGradientBounds = gradientBounds(layer, in: doc.bounds)
            mappedAll = mapLayer(&layer, mapping: mapping, interpolation: interpolation, area: false,
                                 colorSpace: doc.colorSpace, format: doc.pixelFormat, linkedPatternOnly: true)
            mapGradient(&layer, from: oldGradientBounds, newCanvas: doc.bounds, by: affine)
            layer.withChildren { children in
                walk(&children) {
                    if mappedAll {
                        let oldGradientBounds = gradientBounds($0, in: doc.bounds)
                        mappedAll = mapLayer(&$0, mapping: mapping, interpolation: interpolation, area: false,
                                             colorSpace: doc.colorSpace, format: doc.pixelFormat, linkedPatternOnly: true)
                        mapGradient(&$0, from: oldGradientBounds, newCanvas: doc.bounds, by: affine)
                    }
                }
            }
        }
        return mappedAll ? out : nil
    }

    /// Applies a transform to pixels in `sourceRect`. The destination quad is ordered TL, TR, BR, BL.
    public static func transform(_ raster: RasterContent, sourceRect: IntRect, to quad: [CGPoint], interpolation: Interpolation) -> RasterContent {
        transform(raster, sourceRect: sourceRect, to: quad, interpolation: interpolation, format: raster.surface.format)
    }

    static func transform(_ raster: RasterContent, sourceRect: IntRect, to quad: [CGPoint],
                          interpolation: Interpolation, format: PixelFormat) -> RasterContent {
        guard let mapping = ImageMapping(source: sourceRect, quad: quad) else { return raster }
        return ImageResampler.raster(raster, source: sourceRect, mapping: mapping,
                                     interpolation: interpolation, format: format) ?? raster
    }

    typealias RotationGeometry = (transform: CGAffineTransform, size: IntSize, isQuarterTurn: Bool)

    static func rotationGeometry(_ size: IntSize, _ rotation: CanvasRotation) -> RotationGeometry? {
        let degrees: Double = switch rotation {
        case .clockwise90: 90
        case .counterClockwise90: -90
        case .half: 180
        case .arbitrary(let degrees): degrees
        }
        guard degrees.isFinite else { return nil }
        let turn = degrees.truncatingRemainder(dividingBy: 360)
        let w = Double(size.width), h = Double(size.height)
        switch turn {
        case 0:
            return (.identity, size, true)
        case 90, -270:
            return (CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: h, ty: 0),
                    IntSize(width: size.height, height: size.width), true)
        case -90, 270:
            return (CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: w),
                    IntSize(width: size.height, height: size.width), true)
        case 180, -180:
            return (CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: w, ty: h), size, true)
        default:
            let radians = turn * .pi / 180
            let width = ceil(abs(w * cos(radians)) + abs(h * sin(radians)))
            let height = ceil(abs(w * sin(radians)) + abs(h * cos(radians)))
            let transform = CGAffineTransform(translationX: -w / 2, y: -h / 2)
                .concatenating(CGAffineTransform(rotationAngle: radians))
                .concatenating(CGAffineTransform(translationX: width / 2, y: height / 2))
            return (transform, IntSize(width: Int(width), height: Int(height)), false)
        }
    }

    static func mapMask(_ mask: inout LayerMask, mapping: ImageMapping, interpolation: Interpolation, area: Bool = false) {
        if let delta = mapping.integerTranslation {
            mask.origin = mask.origin + delta
        } else if canMapMask(mask, mapping: mapping),
                  let output = mapping.bounds(of: mask.bounds.offset(by: mask.origin)) {
            let scale = VectorMask.featherScale(of: mapping.forward, at: mask.bounds.offset(by: mask.origin))
            let settings = mask.adjustments.scaled(by: scale)
            if let words = mask.wordBuffer {
                let resampled = ImageResampler.gray16(words, origin: mask.origin, output: output, mapping: mapping,
                                                     interpolation: interpolation, area: area,
                                                     outside: UInt16(mask.defaultValue) * 257)
                guard output.origin != mask.origin || resampled != words || settings != mask.adjustments else { return }
                mask.setWordBuffer(resampled)
            } else {
                mask.buffer = ImageResampler.gray(mask.buffer, origin: mask.origin, output: output, mapping: mapping,
                                                   interpolation: interpolation, area: area, outside: mask.defaultValue)
            }
            mask.origin = output.origin
            mask.adjustments = settings
        } else {
            return
        }
        mask.touch()
    }

    static func mapped(_ doc: Document, to size: IntSize, mapping: ImageMapping, interpolation: Interpolation,
                               area: Bool = false, scale: CGSize? = nil, boundedSolidFills: Bool = false) -> Document? {
        if size == doc.size, mapping.integerTranslation == .zero { return doc }
        // Plates aren't resampled, so nothing else may move without them.
        guard doc.inkFormat == nil, fitsSelection(size, in: doc) else { return nil }
        // Pixels may not move without their mask either.
        if mapping.integerTranslation == nil,
           !doc.allLayers.allSatisfy({ canMapMask($0.mask, mapping: mapping) }) { return nil }
        var out = doc
        out.size = size
        let bounds = out.bounds
        let colorSpace = doc.colorSpace
        var mappedAll = true
        walk(&out.layers) { layer in
            guard mappedAll else { return }
            let oldGradientBounds = gradientBounds(layer, in: doc.bounds)
            let rasterizingExactFill = boundedSolidFills && boundCanvasFill(&layer, to: doc)
            if var board = layer.artboard, let affine = mapping.affine {
                board.rect = IntRect(enclosing: board.rect.cgRect.applying(affine))
                layer.artboard = board
            }
            mappedAll = mapLayer(&layer, mapping: mapping, interpolation: interpolation, area: area,
                                 colorSpace: colorSpace, format: doc.pixelFormat, scale: scale)
            if let affine = mapping.affine {
                mapGradient(&layer, from: oldGradientBounds, newCanvas: bounds, by: affine)
            }
            if layer.mask?.featherCanvas != nil { layer.mask?.featherCanvas = size }
            if rasterizingExactFill { layer.withPixels { $0.surface = $0.surface.converted(to: .rgba16u) } }
        }
        guard mappedAll else { return nil }
        if let selection = doc.selection {
            let mask = ImageResampler.gray(selection.mask, origin: .zero, output: out.bounds, mapping: mapping,
                                           interpolation: interpolation, area: area)
            let result = Selection(mask: mask)
            out.selection = result.isEmpty ? nil : result
        }
        if let affine = mapping.affine { mapCanvasAnnotations(&out, by: affine) }
        return out
    }

    /// Makes a canvas-spanning fill finite before rotating it onto transparent corners.
    static func boundCanvasFill(_ layer: inout Layer, to doc: Document) -> Bool {
        if case .patternFill(let fill) = layer.content {
            layer.content = .patternFill(fill.bounded(to: doc.bounds))
            return false
        }
        if case .gradientFill(let fill) = layer.content {
            layer.content = .pixels(fill.raster(in: doc.bounds, for: layer, format: .rgba32f))
            return doc.pixelFormat == .rgba16u
        }
        guard case .solidColor(let color) = layer.content else { return false }
        let exact = doc.pixelFormat == .rgba16u
        if doc.pixelFormat == .rgba32f || exact {
            var raster = RasterContent(format: .rgba32f)
            raster.surface.fill(premultiplied: color.premultiplied, in: doc.bounds)
            layer.content = .pixels(raster)
        } else {
            layer.content = .pixels(doc.makeRaster(PixelBuffer(width: doc.size.width, height: doc.size.height, fill: color)))
        }
        return exact
    }

    static func gradientBounds(_ layer: Layer, in canvas: IntRect) -> IntRect? {
        guard case .gradientFill(let fill) = layer.content else { return nil }
        return fill.bounds(in: canvas, for: layer)
    }

    static func mapGradient(_ layer: inout Layer, from oldBounds: IntRect?, newCanvas: IntRect,
                            by transform: CGAffineTransform) {
        guard let oldBounds, case .gradientFill(let fill) = layer.content else { return }
        let newBounds = fill.bounds(in: newCanvas, for: layer)
        layer.content = .gradientFill(fill.applying(transform, from: oldBounds, to: newBounds))
    }

    /// Whether `mapMask` can move the mask. Flips and quarter turns keep its size, so they always fit. Resampling
    /// writes one buffer: at most 67,108,864 word samples or 1 GiB of bytes.
    static func canMapMask(_ mask: LayerMask?, mapping: ImageMapping) -> Bool {
        guard let mask, !mask.bounds.isEmpty, mapping.integerTranslation == nil else { return true }
        guard let output = mapping.bounds(of: mask.bounds.offset(by: mask.origin)) else { return false }
        return mapping.isPixelPermutation
            || Double(output.width) * Double(output.height) <= (mask.is16Bit ? 67_108_864 : 1_073_741_824)
    }

    /// `movesStoredPixels`: a mapping onto whole pixels moves their bytes, color under zero alpha included. Otherwise only
    /// exact 16-bit pixels move that way. Pixels that also change format are always sampled.
    @discardableResult
    private static func mapLayer(_ layer: inout Layer, mapping: ImageMapping, interpolation: Interpolation, area: Bool,
                                 colorSpace: CGColorSpace, format: PixelFormat, scale: CGSize? = nil,
                                 linkedMasksOnly: Bool = false, linkedPatternOnly: Bool = false,
                                 movesStoredPixels: Bool = false) -> Bool {
        if !linkedMasksOnly || layer.mask?.isLinked == true, !canMapMask(layer.mask, mapping: mapping) { return false }
        var mappedRaster = true
        layer.withPixels { raster in
            if raster.surface.format == .rgba16u {
                if let mapped = raster.permuting(mapping) {
                    raster = mapped
                } else if let source = raster.planeBounds() {
                    if let mapped = ImageResampler.raster(raster, source: source, mapping: mapping,
                                                          interpolation: interpolation, area: area) { raster = mapped }
                    else { mappedRaster = false }
                }
                return
            }
            let format = format == .rgba16u ? raster.surface.format : format
            guard let source = raster.surface.allocatedBounds?.offset(by: raster.offset) else { return }
            if movesStoredPixels, raster.surface.format == format, let moved = raster.permuting(mapping) {
                raster = moved
                return
            }
            guard let result = ImageResampler.raster(raster, source: source, mapping: mapping,
                                                     interpolation: interpolation, area: area, format: format)
            else { mappedRaster = false; return }
            raster = result
        }
        if let affine = mapping.affine {
            let linkedOnly = linkedMasksOnly || linkedPatternOnly
            guard layer.mapPatternFill(by: affine, linkedOnly: linkedOnly),
                  layer.mapPatternOverlay(by: affine, linkedOnly: linkedOnly) else { return false }
        }
        guard mappedRaster, VectorMaskGeometry.apply(&layer, mapping: mapping, linkedOnly: linkedMasksOnly) else { return false }
        if let scale {
            guard VectorGeometry.resize(&layer, by: scale, colorSpace: colorSpace, format: format,
                                        interpolation: interpolation, area: area) else { return false }
        } else if let affine = mapping.affine {
            guard VectorGeometry.apply(&layer, affine: affine, colorSpace: colorSpace, format: format,
                                       interpolation: interpolation) else { return false }
        }
        if var mask = layer.mask, !linkedMasksOnly || mask.isLinked {
            mapMask(&mask, mapping: mapping, interpolation: interpolation, area: area)
            layer.mask = mask
        }
        return true
    }

    static func walk(_ layers: inout [Layer], _ edit: (inout Layer) -> Void) {
        for i in layers.indices { layers[i].editTree(edit) }
    }

    static func mapCanvasAnnotations(_ doc: inout Document, by transform: CGAffineTransform) {
        doc.guides = mappedGuides(doc.guides, by: transform)
        doc.mapAnnotations(by: transform)
    }

    private static func mappedGuides(_ guides: [Guide], by transform: CGAffineTransform) -> [Guide] {
        guides.compactMap { guide in
            let horizontal = guide.orientation == .horizontal
            let p = CGPoint(x: horizontal ? 0 : guide.position, y: horizontal ? guide.position : 0).applying(transform)
            let q = CGPoint(x: horizontal ? 1 : guide.position, y: horizontal ? guide.position : 1).applying(transform)
            var out = guide
            if abs(p.x - q.x) < 1e-10 { out.orientation = .vertical; out.position = p.x }
            else if abs(p.y - q.y) < 1e-10 { out.orientation = .horizontal; out.position = p.y }
            else { return nil } // Oblique guides aren't representable by the model.
            return out
        }
    }

    private static func flip(_ size: IntSize, horizontal: Bool) -> CGAffineTransform {
        horizontal ? CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: Double(size.width), ty: 0)
                   : CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: Double(size.height))
    }

    private static func anchoredDelta(_ delta: Int, _ fraction: Int) -> Int {
        fraction == 2 ? delta : fraction == 1 ? floorDiv(delta, 2) : 0
    }

    private static func fillAreas(_ areas: [IntRect], color: RGBA, raster: inout RasterContent) {
        if raster.surface.format == .rgba16u {
            let alpha = clamp(color.a, 0, 1)
            let rgb = SIMD3(color.r, color.g, color.b)
            let fill = SIMD4(Exact16.quantize(rgb.x), Exact16.quantize(rgb.y), Exact16.quantize(rgb.z), Exact16.quantize(alpha))
            for area in areas {
                raster.editExact16(in: area) { _, original in
                    if original.w == 0 { return fill.w == 0 ? original : fill }
                    guard original.w != .max else { return original }
                    let above = Float(original.w) / 65535
                    let below = alpha * (1 - above)
                    let coverage = above + below
                    let word = Exact16.quantize(coverage)
                    guard word > 0 else { return original }
                    let base = SIMD3<Float>(Float(original.x), Float(original.y), Float(original.z)) / 65535
                    let result = (base * above + rgb * below) / coverage
                    return SIMD4(Exact16.quantize(result.x), Exact16.quantize(result.y), Exact16.quantize(result.z), word)
                }
            }
            return
        }
        for area in areas {
            for tile in TiledSurface.tileCoords(covering: area) {
                let block = area.intersection(TiledSurface.tileRect(tile))
                var pixels = PixelBuffer(width: block.width, height: block.height, fill: color)
                pixels.composite(raster.read(documentRect: block), at: .zero)
                raster.write(pixels, atDocument: block.origin)
            }
        }
    }
}
