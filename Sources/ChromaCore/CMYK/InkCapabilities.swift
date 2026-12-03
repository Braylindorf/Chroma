/// CMYK editing capabilities shared by command dispatchers, dialogs and menu validation.
public enum InkOperation: Sendable {
    package var supportsExact16Raster: Bool {
        switch self {
        case .filter: false // Filter availability is evaluated per kind.
        default: true
        }
    }

    /// Reads the merged image, which in a 16-bit document means the exact composite.
    package var readsComposite: Bool {
        switch self {
        case .colorSelection, .copyMerged, .merge: true
        default: false
        }
    }

    case adjustment(AdjustmentKind)
    case filter, transform, canvasSize, imageSize, rotate, freeTransform, clipboard, paste, copyMerged, layerEffects, adjustmentLayer
    case pattern, patternFill
    case colorSelection, merge, clipping, maskApplication, stroke

    public func reason(mode: ColorMode, depth: BitDepth) -> String? {
        guard mode == .cmyk else { return nil }
        guard [.eight, .sixteen].contains(depth) else { return "Native CMYK requires 8 or 16 bits per channel." }
        let feature: String
        switch self {
        case .adjustment(.invert), .adjustment(.posterize): return nil
        case .adjustment(let kind): feature = kind.displayName
        case .filter: feature = "Filters"
        case .transform, .imageSize, .rotate, .freeTransform: feature = "Resampling and transforms"
        case .canvasSize: feature = "Canvas Size"
        case .clipboard, .paste, .copyMerged: feature = "Clipboard image editing"
        case .layerEffects: feature = "Layer effects"
        case .adjustmentLayer: feature = "Adjustment and fill layers"
        case .pattern, .patternFill: feature = "Pattern editing"
        case .colorSelection: feature = "Color-based selection"
        case .merge: feature = "Merging layers"
        case .clipping: feature = "Clipping masks"
        case .maskApplication: feature = "Applying a layer mask"
        case .stroke: feature = "Stroking a selection"
        }
        let verb = switch self {
        case .filter, .transform, .imageSize, .rotate, .freeTransform, .layerEffects, .adjustmentLayer, .clipping: "are"
        default: "is"
        }
        return "\(feature) \(verb) unavailable for native CMYK plates."
    }
}

public extension CMYKRaster {
    /// Independent positive-ink quantization. Operates only on allocated tiles and preserves all
    /// coverage codes and hidden inks. The selection weights changes in the native integer range.
    mutating func apply(_ adjustment: Adjustment, bounds: IntRect, selection: Selection?) throws {
        let maxCode = Int(format.maximum)
        let levels: Int
        switch adjustment {
        case .invert: levels = 0
        case .posterize(let n): levels = clamp(n, 2, 255)
        default: throw CMYKDocumentError.unsupportedLayer(adjustment.kind.displayName)
        }
        let rect = bounds.intersection(selection?.bounds ?? bounds)
        let coords = Array(tiles.keys)
        for coord in coords {
            let area = TiledSurface.tileRect(coord).offset(by: offset).intersection(rect)
            guard !area.isEmpty else { continue }
            edit(area) { point, input in
                guard input.alpha > 0 else { return input }
                let weight = selection?.coverage(point.x, point.y) ?? 1
                guard weight > 0 else { return input }
                var result = input
                for c in 0..<4 {
                    let original = Int(input.ink[c])
                    let code: Int
                    if levels == 0 { code = maxCode - original }
                    else {
                        let bin = original * levels / (maxCode + 1)
                        code = (bin * maxCode + (levels - 1) / 2) / (levels - 1)
                    }
                    result.ink[c] = UInt16((Float(original) + Float(code - original) * weight).rounded())
                }
                return result
            }
        }
    }
}
