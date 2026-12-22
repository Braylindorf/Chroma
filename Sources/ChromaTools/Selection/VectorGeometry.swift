import ChromaCore
import CoreGraphics

enum VectorGeometry {
    static func translate(_ layer: inout Layer, by delta: IntPoint, colorSpace: CGColorSpace, format: PixelFormat,
                          linkedMasksOnly: Bool = false, renderCache: Bool = true) {
        guard delta != .zero else { return }
        let shift = CGAffineTransform(translationX: Double(delta.x), y: Double(delta.y))
        _ = layer.mapPatternFill(by: shift, linkedOnly: linkedMasksOnly)
        _ = layer.mapPatternOverlay(by: shift, linkedOnly: linkedMasksOnly)
        VectorMaskGeometry.translate(&layer, by: delta, linkedOnly: linkedMasksOnly)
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
        if var mask = layer.mask, !linkedMasksOnly || mask.isLinked {
            mask.origin = mask.origin + delta
            mask.touch()
            layer.mask = mask
        }
    }

    static func apply(_ layer: inout Layer, affine: CGAffineTransform, colorSpace: CGColorSpace, format: PixelFormat,
                      interpolation: Interpolation = .bicubic, renderCache: Bool = true, preserveCache: Bool = false) {
        switch layer.content {
        case .text(var text, var rendered):
            text.transform = text.transform.concatenating(relative(affine, about: text.origin))
            if renderCache {
                if let mapped = mappedCache(rendered, by: affine, interpolation: interpolation, area: false,
                                            preservePermutation: preserveCache, keepSamples: { text.missingFontName != nil }) {
                    rendered = mapped
                } else {
                    rendered = TextRenderer.render(text, colorSpace: colorSpace, format: drawingFormat(for: rendered, in: format))
                }
            }
            layer.content = .text(text, rendered: rendered)
        case .shape(var shape, var rendered):
            shape.transform = shape.transform.concatenating(affine)
            if renderCache {
                if let mapped = mappedCache(rendered, by: affine, interpolation: interpolation, area: false,
                                            preservePermutation: preserveCache) {
                    rendered = mapped
                } else {
                    let destination = drawingFormat(for: rendered, in: format, cubic: shape.kind.isCubicPath)
                    rendered = ShapeRenderer.render(shape, colorSpace: colorSpace, format: destination)
                }
            }
            layer.content = .shape(shape, rendered: rendered)
        default:
            break
        }
    }

    static func resize(_ layer: inout Layer, by scale: CGSize, colorSpace: CGColorSpace, format: PixelFormat,
                       interpolation: Interpolation, area: Bool, cacheTransform: CGAffineTransform? = nil) {
        let sx = scale.width, sy = scale.height
        let scalar = (sx * sy).squareRoot()
        let documentScale = CGAffineTransform(scaleX: sx, y: sy)
        switch layer.content {
        case .text(var text, let rendered):
            text.origin = text.origin.applying(documentScale)
            text = text.scalingCharacterSizes(by: scalar)
            if let box = text.boxSize {
                text.boxSize = CGSize(width: box.width * scalar, height: box.height * scalar)
            }
            text.transform = CGAffineTransform(scaleX: 1 / scalar, y: 1 / scalar)
                .concatenating(text.transform).concatenating(documentScale)
            let raster = mappedCache(rendered, by: cacheTransform ?? documentScale, interpolation: interpolation,
                                     area: area, keepSamples: { text.missingFontName != nil })
                ?? TextRenderer.render(text, colorSpace: colorSpace, format: drawingFormat(for: rendered, in: format))
            layer.content = .text(text, rendered: raster)
        case .shape(var shape, let rendered):
            if shape.kind.isCubicPath {
                shape.transform = shape.transform.concatenating(documentScale)
                let raster = mappedCache(rendered, by: cacheTransform ?? documentScale, interpolation: interpolation, area: area)
                    ?? ShapeRenderer.render(shape, colorSpace: colorSpace, format: drawingFormat(for: rendered, in: format, cubic: true))
                layer.content = .shape(shape, rendered: raster)
                return
            }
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
            let raster = mappedCache(rendered, by: cacheTransform ?? documentScale, interpolation: interpolation, area: area)
                ?? ShapeRenderer.render(shape, colorSpace: colorSpace, format: drawingFormat(for: rendered, in: format))
            layer.content = .shape(shape, rendered: raster)
        default:
            break
        }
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

    private static func mappedCache(_ raster: RasterContent, by affine: CGAffineTransform,
                                    interpolation: Interpolation, area: Bool, preservePermutation: Bool = false,
                                    keepSamples: () -> Bool = { false }) -> RasterContent? {
        let mapping = ImageMapping(affine)
        let exact = raster.surface.format == .rgba16u
        if preservePermutation || exact, let permuted = raster.permuting(mapping) { return permuted }
        guard exact else { return nil }
        // The same rule as `redraws`, which decides what Free Transform previews.
        guard raster.declaredExtent != nil || keepSamples() else { return nil }
        guard let bounds = raster.planeBounds() else { return raster }
        return ImageResampler.raster(raster, source: bounds, mapping: mapping,
                                     interpolation: interpolation, area: area) ?? raster
    }

    private static func relative(_ affine: CGAffineTransform, about pivot: CGPoint) -> CGAffineTransform {
        CGAffineTransform(translationX: pivot.x, y: pivot.y)
            .concatenating(affine)
            .concatenating(CGAffineTransform(translationX: -pivot.x, y: -pivot.y))
    }
}
