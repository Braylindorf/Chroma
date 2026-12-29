import ChromaCore
import CoreGraphics

enum VectorGeometry {
    static func translate(_ layer: inout Layer, by delta: IntPoint, colorSpace: CGColorSpace, format: PixelFormat,
                          linkedMasksOnly: Bool = false) {
        guard delta != .zero else { return }
        let shift = CGAffineTransform(translationX: Double(delta.x), y: Double(delta.y))
        _ = layer.mapPatternFill(by: shift, linkedOnly: linkedMasksOnly)
        _ = layer.mapPatternOverlay(by: shift, linkedOnly: linkedMasksOnly)
        VectorMaskGeometry.translate(&layer, by: delta, linkedOnly: linkedMasksOnly)
        translateContent(&layer, by: delta, colorSpace: colorSpace, format: format, renderCache: true)
        if var mask = layer.mask, !linkedMasksOnly || mask.isLinked {
            mask.origin = mask.origin + delta
            mask.touch()
            layer.mask = mask
        }
    }

    /// A compound crop moves editable content in stages but maps masks, pivots and patterns only once.
    static func translateContent(_ layer: inout Layer, by delta: IntPoint, colorSpace: CGColorSpace, format: PixelFormat,
                                 renderCache: Bool) {
        guard delta != .zero else { return }
        layer.withPixels { $0.offset = $0.offset + delta }
        layer.withInks { $0.offset = $0.offset + delta }
        switch layer.content {
        case .text(var text, var rendered):
            text.origin = text.origin + delta.cgPoint
            if renderCache {
                if rendered.surface.format == .rgba16u { rendered.offset = rendered.offset + delta }
                else { rendered = TextRenderer.render(text, colorSpace: colorSpace, format: drawingFormat(for: rendered, in: format)) }
            }
            layer.content = .text(text, rendered: rendered)
        case .shape(var shape, var rendered):
            let shift = CGAffineTransform(translationX: Double(delta.x), y: Double(delta.y))
            if shape.kind.isCubicPath {
                shape.transform = shape.transform.concatenating(shift)
                if renderCache { rendered.offset = rendered.offset + delta }
            } else {
                shape.rect.origin = shape.rect.origin + delta.cgPoint
                shape.transform = shift.inverted().concatenating(shape.transform).concatenating(shift)
                if case .path(let points, let closed) = shape.kind {
                    shape.kind = .path(points.map { $0 + delta.cgPoint }, closed: closed)
                }
                if renderCache {
                    if rendered.surface.format == .rgba16u { rendered.offset = rendered.offset + delta }
                    else { rendered = ShapeRenderer.render(shape, colorSpace: colorSpace, format: drawingFormat(for: rendered, in: format)) }
                }
            }
            layer.content = .shape(shape, rendered: rendered)
        default:
            break
        }
    }

    /// Only publish the new geometry together with its complete cache. A compound crop can
    /// defer the cache until its final scale, avoiding a second resampling of imported pixels.
    static func apply(_ layer: inout Layer, affine: CGAffineTransform, colorSpace: CGColorSpace, format: PixelFormat,
                      interpolation: Interpolation = .bicubic, renderCache: Bool = true, preserveCache: Bool = false) -> Bool {
        let content: LayerContent
        switch layer.content {
        case .text(var text, let rendered):
            text.transform = text.transform.concatenating(relative(affine, about: text.origin))
            content = .text(text, rendered: rendered)
        case .shape(var shape, let rendered):
            shape.transform = shape.transform.concatenating(affine)
            content = .shape(shape, rendered: rendered)
        default: return true
        }
        if renderCache {
            guard let mapped = mappedContent(content, by: affine, colorSpace: colorSpace, format: format,
                                             interpolation: interpolation, area: false, preservePermutation: preserveCache)
            else { return false }
            layer.content = mapped
        } else {
            layer.content = content
        }
        return true
    }

    static func resize(_ layer: inout Layer, by scale: CGSize, colorSpace: CGColorSpace, format: PixelFormat,
                       interpolation: Interpolation, area: Bool, cacheTransform: CGAffineTransform? = nil) -> Bool {
        let sx = scale.width, sy = scale.height
        let scalar = (sx * sy).squareRoot()
        let documentScale = CGAffineTransform(scaleX: sx, y: sy)
        let content: LayerContent
        switch layer.content {
        case .text(var text, let rendered):
            text.origin = text.origin.applying(documentScale)
            text = text.scalingCharacterSizes(by: scalar)
            if let box = text.boxSize {
                text.boxSize = CGSize(width: box.width * scalar, height: box.height * scalar)
            }
            text.transform = CGAffineTransform(scaleX: 1 / scalar, y: 1 / scalar)
                .concatenating(text.transform).concatenating(documentScale)
            content = .text(text, rendered: rendered)
        case .shape(var shape, let rendered):
            if shape.kind.isCubicPath {
                shape.transform = shape.transform.concatenating(documentScale)
            } else {
                shape.rect = CGRect(x: shape.rect.origin.x * sx, y: shape.rect.origin.y * sy,
                                    width: shape.rect.size.width * sx, height: shape.rect.size.height * sy)
                shape.strokeWidth *= scalar
                switch shape.kind {
                case .path(let points, let closed):
                    shape.kind = .path(points.map { $0.applying(documentScale) }, closed: closed)
                case .rectangle(let radius):
                    shape.kind = .rectangle(cornerRadius: radius * scalar)
                default:
                    break
                }
                shape.transform = documentScale.inverted().concatenating(shape.transform).concatenating(documentScale)
            }
            content = .shape(shape, rendered: rendered)
        default: return true
        }
        guard let mapped = mappedContent(content, by: cacheTransform ?? documentScale, colorSpace: colorSpace, format: format,
                                         interpolation: interpolation, area: area) else { return false }
        layer.content = mapped
        return true
    }

    private static func drawingFormat(for raster: RasterContent, in format: PixelFormat, cubic: Bool = false) -> PixelFormat {
        let stored = raster.surface.format
        return stored == .rgba16u || (format == .rgba16u && !cubic) ? stored : format
    }

    /// Whether scaling or turning the layer redraws it from its geometry. Otherwise its stored pixels are resampled:
    /// an imported 16-bit plane can carry pixels that the geometry cannot reconstruct, and a missing font has no glyphs.
    static func redraws(_ content: LayerContent) -> Bool {
        switch content {
        case .text(let text, let raster):
            raster.surface.format != .rgba16u || (raster.declaredExtent == nil && text.missingFontName == nil)
        case .shape(_, let raster):
            raster.surface.format != .rgba16u || raster.declaredExtent == nil
        default: false
        }
    }

    private static func mappedContent(_ content: LayerContent, by affine: CGAffineTransform, colorSpace: CGColorSpace,
                                      format: PixelFormat, interpolation: Interpolation, area: Bool,
                                      preservePermutation: Bool = false) -> LayerContent? {
        let mapping = ImageMapping(affine)
        func cache(_ raster: RasterContent, redraw: () -> RasterContent?) -> RasterContent? {
            if mapping.isPixelPermutation && (preservePermutation || raster.surface.format == .rgba16u) {
                return raster.permuting(mapping)
            }
            if redraws(content) { return redraw() }
            guard let bounds = raster.planeBounds() else { return raster }
            return ImageResampler.raster(raster, source: bounds, mapping: mapping,
                                         interpolation: interpolation, area: area)
        }
        switch content {
        case .text(let text, let raster):
            let destination = drawingFormat(for: raster, in: format)
            let result = cache(raster) { TextRenderer.checkedRender(text, colorSpace: colorSpace, format: destination) }
            return result.map { .text(text, rendered: $0) }
        case .shape(let shape, let raster):
            let destination = drawingFormat(for: raster, in: format, cubic: shape.kind.isCubicPath)
            let result = cache(raster) { ShapeRenderer.checkedRender(shape, colorSpace: colorSpace, format: destination) }
            return result.map { .shape(shape, rendered: $0) }
        default: return content
        }
    }

    private static func relative(_ affine: CGAffineTransform, about pivot: CGPoint) -> CGAffineTransform {
        CGAffineTransform(translationX: pivot.x, y: pivot.y)
            .concatenating(affine)
            .concatenating(CGAffineTransform(translationX: -pivot.x, y: -pivot.y))
    }
}
