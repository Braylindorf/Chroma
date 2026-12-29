import ChromaCore
import CoreGraphics
import Foundation

extension ImageOps {
    private static let cropMaskSampleLimit = 67_108_864

    /// Applies a Crop tool frame as one edit. A sized rotation maps native pixels directly
    /// from the source, while editable geometry follows the rotation, crop and resize stages.
    static func commitCrop(_ doc: Document, rotation: RotationGeometry, rect: IntRect, samplingRect: CGRect? = nil,
                           aspect: Double, output: CropOutput, deletePixels: Bool, interpolation: Interpolation)
    throws -> (Document, CGAffineTransform)? {
        let plan = try prepareCrop(doc, rotation: rotation, rect: rect, samplingRect: samplingRect,
                                   aspect: aspect, output: output, deletePixels: deletePixels, interpolation: interpolation)
        return try plan.map { (try $0.apply { true }, $0.transform) }
    }

    struct CropPlan: Sendable {
        let size: IntSize
        let transform: CGAffineTransform
        let apply: @Sendable (() -> Bool) throws -> Document
    }

    /// Resolve output dimensions and allocation limits before a tool submits expensive pixel work.
    static func prepareCrop(_ doc: Document, rotation: RotationGeometry, rect: IntRect, samplingRect: CGRect?,
                            aspect: Double, output: CropOutput, deletePixels: Bool, interpolation: Interpolation)
    throws -> CropPlan? {
        if let reason = InkOperation.crop.reason(mode: doc.colorMode, depth: doc.bitDepth) {
            throw CropError(reason: reason)
        }
        let rotates = !rotation.transform.isIdentity
        if rotates, let reason = InkOperation.rotate.reason(mode: doc.colorMode, depth: doc.bitDepth) {
            throw CropError(reason: reason)
        }
        if output != CropOutput() || samplingRect != nil, let reason = InkOperation.imageSize.reason(mode: doc.colorMode, depth: doc.bitDepth) {
            throw CropError(reason: reason)
        }
        guard !rect.isEmpty else { throw CropError(reason: "The crop frame is too small.") }
        var size = rect.size
        if output.width != 0 || output.height != 0 {
            guard let width = CropOutput.dimension(output.width == 0 ? output.height * aspect : output.width),
                  let height = CropOutput.dimension(output.height == 0 ? output.width / aspect : output.height) else {
                throw CropError(reason: "The output dimensions must be between 1 and \(maximumSide.formatted()) pixels.")
            }
            size = IntSize(width: width, height: height)
        }
        guard fitsCanvas(size) else { throw CanvasSizeError() }
        let resolution = output.resolution == 0 ? doc.resolution : output.resolution
        guard output.resolution == 0 || (resolution.isFinite && resolution > 0) else { throw CropError(reason: "Enter a positive resolution.") }
        let scaling = size != rect.size
        let cropping = rotates || rect != doc.bounds
        guard cropping || scaling || resolution != doc.resolution else { return nil }

        let plane = samplingRect ?? rect.cgRect
        let shift = CGAffineTransform(translationX: -plane.minX, y: -plane.minY)
        let scale = CGSize(width: Double(size.width) / plane.width, height: Double(size.height) / plane.height)
        let scaled = CGAffineTransform(scaleX: scale.width, y: scale.height)
        let transform = rotation.transform.concatenating(shift).concatenating(scaled)
        let invalidExtent = CropError(reason: "The crop exceeds the supported raster or mask dimensions.")
        guard fitsSelection(size, in: doc) else { throw invalidExtent }
        if scaling && doc.selection != nil && !fitsCropMask(IntRect(size: size)) { throw invalidExtent }
        if scaling && !rotates {
            let mapping = ImageMapping(transform)
            for layer in doc.allLayers {
                guard let mask = layer.mask, !mask.bounds.isEmpty else { continue }
                let stored = mask.bounds.offset(by: mask.origin)
                let kept = deletePixels ? stored.intersection(rect) : stored
                guard kept.isEmpty || mapping.bounds(of: kept).map({ fitsCropMask($0) }) == true else { throw invalidExtent }
            }
        }
        if !rotates, cropping, !fitsSelection(rect.size, in: doc) { throw invalidExtent }
        return CropPlan(size: size, transform: transform) { [size] shouldContinue in
            var result = doc
            if rotates && (scaling || samplingRect != nil) {
                guard let final = resizedRotatedCrop(doc, rotation: rotation, rect: rect, plane: plane, size: size, scale: scale,
                                                    shift: shift, transform: transform, deletePixels: deletePixels,
                                                    interpolation: interpolation) else { throw invalidExtent }
                result = final
            } else {
                if rotates {
                    guard let aligned = mapped(doc, to: rotation.size, mapping: ImageMapping(rotation.transform),
                                               interpolation: interpolation, boundedSolidFills: !rotation.isQuarterTurn)
                    else { throw invalidExtent }
                    result = aligned
                }
                if cropping {
                    guard fitsSelection(rect.size, in: result) else { throw invalidExtent }
                    result = cropFrame(result, to: rect, deletePixels: deletePixels, shouldContinue: shouldContinue)
                    guard shouldContinue() else { throw CancellationError() }
                }
                if scaling { result = resizeImage(result, to: size, interpolation: interpolation) }
                guard result.size == size else { throw invalidExtent }
            }
            result.resolution = resolution
            return result
        }
    }

    private static func resizedRotatedCrop(_ doc: Document, rotation: RotationGeometry, rect: IntRect, plane: CGRect,
                                           size: IntSize, scale: CGSize, shift: CGAffineTransform, transform: CGAffineTransform,
                                           deletePixels: Bool, interpolation: Interpolation) -> Document? {
        let mapping = ImageMapping(transform)
        let rotationMap = ImageMapping(rotation.transform)
        let scaled = CGAffineTransform(scaleX: scale.width, y: scale.height)
        let cropScale = shift.concatenating(scaled)
        let bounds = IntRect(size: size)
        let clip = deletePixels ? bounds : nil
        let colorSpace = doc.colorSpace
        let format = doc.pixelFormat
        var result = doc
        var success = true
        walk(&result.layers) { layer in
            guard success else { return }
            let oldGradientBounds = gradientBounds(layer, in: doc.bounds)
            let exactFill = !rotation.isQuarterTurn && boundCanvasFill(&layer, to: doc)
            if var board = layer.artboard {
                let aligned = IntRect(enclosing: board.rect.cgRect.applying(rotation.transform))
                let shifted = aligned.cgRect.applying(shift)
                board.rect = IntRect(enclosing: shifted.applying(scaled))
                layer.artboard = board
            }
            // Update the vector before rendering. An authoritative cache uses the combined mapping
            // so it is sampled only once.
            let originalMask = layer.mask
            let originalVectorMask = layer.vectorMask
            layer.mask = nil
            layer.vectorMask = nil
            if layer.kind == .text || layer.kind == .shape {
                if plane == rect.cgRect {
                    _ = VectorGeometry.apply(&layer, affine: rotation.transform, colorSpace: colorSpace,
                                             format: format, renderCache: false)
                    VectorGeometry.translate(&layer, by: .zero - rect.origin, colorSpace: colorSpace, format: format, renderCache: false)
                } else {
                    _ = VectorGeometry.apply(&layer, affine: rotation.transform.concatenating(shift),
                                             colorSpace: colorSpace, format: format, renderCache: false)
                }
                guard VectorGeometry.resize(&layer, by: scale, colorSpace: colorSpace, format: format,
                                            interpolation: interpolation, area: false, cacheTransform: transform)
                else { success = false; return }
            } else {
                layer.withPixels { raster in
                    let source = raster.surface.format == .rgba16u ? raster.planeBounds()
                        : raster.surface.allocatedBounds?.offset(by: raster.offset)
                    guard let source else { return }
                    let sampledFormat = format == .rgba16u ? raster.surface.format : format
                    guard let sampled = ImageResampler.raster(raster, source: source, mapping: mapping,
                                                              interpolation: interpolation, clip: clip, format: sampledFormat)
                    else { success = false; return }
                    raster = sampled
                    if exactFill { raster.surface = raster.surface.converted(to: .rgba16u) }
                }
            }
            layer.vectorMask = originalVectorMask
            guard VectorMaskGeometry.apply(&layer, mapping: mapping) else { success = false; return }
            if var mask = originalMask {
                let source = mask.bounds.offset(by: mask.origin)
                // Match the intermediate mask extent, including the crop's clipping rule.
                guard let stored = rotationMap.bounds(of: source) else { success = false; return }
                let output: IntRect
                if plane == rect.cgRect {
                    let kept = deletePixels ? stored.intersection(rect) : stored
                    guard let mapped = ImageMapping(cropScale).bounds(of: kept) else { success = false; return }
                    output = mapped
                } else {
                    let kept = deletePixels ? stored.cgRect.intersection(plane) : stored.cgRect
                    output = kept.isEmpty ? .zero : IntRect(enclosing: kept.applying(cropScale))
                }
                guard fitsCropMask(output) else {
                    success = false
                    return
                }
                if let words = mask.wordBuffer {
                    mask.setWordBuffer(ImageResampler.gray16(words, origin: mask.origin, output: output, mapping: mapping,
                                                            interpolation: interpolation, outside: UInt16(mask.defaultValue) * 257))
                } else {
                    mask.buffer = ImageResampler.gray(mask.buffer, origin: mask.origin, output: output, mapping: mapping,
                                                      interpolation: interpolation, outside: mask.defaultValue)
                }
                mask.origin = output.isEmpty ? .zero : output.origin
                mask.touch()
                layer.mask = mask
            }
            if !layer.mapPatternFill(by: transform) || !layer.mapPatternOverlay(by: transform) { success = false }
            mapGradient(&layer, from: oldGradientBounds, newCanvas: bounds, by: transform)
        }
        guard success else { return nil }
        if let selection = doc.selection {
            guard fitsCropMask(bounds) else { return nil }
            let mask = ImageResampler.gray(selection.mask, origin: .zero, output: bounds, mapping: mapping,
                                           interpolation: interpolation)
            let selection = Selection(mask: mask)
            result.selection = selection.isEmpty ? nil : selection
        }
        // Samplers snap and slices clip at each stage, so preserve those intermediate boundaries.
        result.size = rotation.size
        mapCanvasAnnotations(&result, by: rotation.transform)
        result.size = rect.size
        mapCanvasAnnotations(&result, by: shift)
        result.size = size
        mapCanvasAnnotations(&result, by: scaled)
        return result
    }

    private static func fitsCropMask(_ bounds: IntRect) -> Bool {
        Double(bounds.width) * Double(bounds.height) <= Double(cropMaskSampleLimit)
    }
}

private struct CropError: LocalizedError {
    let reason: String
    var errorDescription: String? { reason }
}
