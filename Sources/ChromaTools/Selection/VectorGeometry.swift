import ChromaCore
import CoreGraphics

enum VectorGeometry {
    static func translate(_ layer: inout Layer, by delta: IntPoint, colorSpace: CGColorSpace, format: PixelFormat,
                          linkedMasksOnly: Bool = false, renderCache: Bool = true) {
        guard delta != .zero else { return }
        VectorMaskGeometry.translate(&layer, by: delta, linkedOnly: linkedMasksOnly)
        layer.withPixels { $0.offset = $0.offset + delta }
        switch layer.content {
        case .text(var text, var rendered):
            text.origin = text.origin + delta.cgPoint
            if renderCache {
                if rendered.surface.format == .rgba16u { rendered.offset = rendered.offset + delta }
                else { rendered = TextRenderer.render(text, colorSpace: colorSpace, format: format == .rgba16u ? rendered.surface.format : format) }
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
                    else { rendered = ShapeRenderer.render(shape, colorSpace: colorSpace, format: format == .rgba16u ? rendered.surface.format : format) }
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
                if preserveCache, let mapped = rendered.permuting(ImageMapping(affine)) {
                    rendered = mapped
                } else if rendered.surface.format == .rgba16u {
                    rendered = resamplingExactCache(rendered, by: affine, interpolation: interpolation, area: false) ?? rendered
                } else {
                    rendered = TextRenderer.render(text, colorSpace: colorSpace, format: format == .rgba16u ? rendered.surface.format : format)
                }
            }
            layer.content = .text(text, rendered: rendered)
        case .shape(var shape, var rendered):
            shape.transform = shape.transform.concatenating(affine)
            if renderCache {
                if preserveCache, let mapped = rendered.permuting(ImageMapping(affine)) {
                    rendered = mapped
                } else if rendered.surface.format == .rgba16u, !shape.kind.isCubicPath {
                    rendered = resamplingExactCache(rendered, by: affine, interpolation: interpolation, area: false) ?? rendered
                } else {
                    let destination = format == .rgba16u && !shape.kind.isCubicPath ? rendered.surface.format : format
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
            let raster = resamplingExactCache(rendered, by: cacheTransform ?? documentScale, interpolation: interpolation, area: area)
                ?? TextRenderer.render(text, colorSpace: colorSpace, format: format == .rgba16u ? rendered.surface.format : format)
            layer.content = .text(text, rendered: raster)
        case .shape(var shape, let rendered):
            if shape.kind.isCubicPath {
                shape.transform = shape.transform.concatenating(documentScale)
                layer.content = .shape(shape, rendered: ShapeRenderer.render(shape, colorSpace: colorSpace, format: format))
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
            let raster = resamplingExactCache(rendered, by: cacheTransform ?? documentScale, interpolation: interpolation, area: area)
                ?? ShapeRenderer.render(shape, colorSpace: colorSpace, format: format == .rgba16u ? rendered.surface.format : format)
            layer.content = .shape(shape, rendered: raster)
        default:
            break
        }
    }

    private static func resamplingExactCache(_ raster: RasterContent, by affine: CGAffineTransform,
                                             interpolation: Interpolation, area: Bool) -> RasterContent? {
        guard raster.surface.format == .rgba16u else { return nil }
        let mapping = ImageMapping(affine)
        if let permuted = raster.permutingExact16(mapping) { return permuted }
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
