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
    case crop, trim, selectAndMaskLayer

    public func reason(mode: ColorMode, depth: BitDepth) -> String? {
        guard mode == .cmyk else { return nil }
        guard [.eight, .sixteen].contains(depth) else { return "Native CMYK requires 8 or 16 bits per channel." }
        let feature: String
        switch self {
        case .adjustment(.invert), .adjustment(.posterize): return nil
        case .adjustment(let kind): feature = kind.displayName
        case .filter: feature = "Filters"
        case .freeTransform: feature = "Free Transform"
        case .transform, .imageSize, .rotate: feature = "Resampling and transforms"
        case .canvasSize, .crop, .trim: return nil
        case .clipboard, .paste, .copyMerged: return nil
        case .selectAndMaskLayer: feature = "New Layer output from Select and Mask"
        case .layerEffects: feature = "Layer effects"
        case .adjustmentLayer: feature = "Adjustment and fill layers"
        case .pattern, .patternFill: feature = "Pattern editing"
        case .colorSelection: feature = "Color-based selection"
        case .merge, .maskApplication: return nil
        case .clipping: feature = "Clipping masks"
        case .stroke: feature = "Stroking a selection"
        }
        let verb = switch self {
        case .filter, .transform, .imageSize, .rotate, .layerEffects, .adjustmentLayer, .clipping: "are"
        default: "is"
        }
        return "\(feature) \(verb) unavailable for native CMYK plates."
    }
}

public extension CMYKRaster {
    /// Independent positive-ink quantization. Operates only on allocated tiles and preserves all
    /// coverage codes and hidden inks. The selection weights changes in the native integer range.
    mutating func apply(_ adjustment: Adjustment, bounds: IntRect, selection: Selection?) throws {
        let top = Int(format.maximum)
        // Posterize's output code for each bin. Empty for Invert.
        let steps: [Int]
        switch adjustment {
        case .invert: steps = []
        case .posterize(let n):
            let levels = clamp(n, 2, 255)
            steps = (0..<levels).map { ($0 * top + (levels - 1) / 2) / (levels - 1) }
        default: throw CMYKDocumentError.unsupportedLayer(adjustment.kind.displayName)
        }
        let rect = bounds.intersection(selection?.bounds ?? bounds)
        guard let mask = selection?.mask else {
            editIndependentTiles(in: rect) { _, tileRect, tile in
                Self.adjust(&tile, tileRect, rect.intersection(tileRect), top, steps) { _, _ in 1 }
            }
            return
        }
        // The lanes share one pointer: retaining the selection for each pixel would make them wait for each other.
        mask.data.withUnsafeBufferPointer { data in
            nonisolated(unsafe) let coverage = data
            let width = mask.width, area = rect.intersection(mask.bounds)
            editIndependentTiles(in: area) { _, tileRect, tile in
                Self.adjust(&tile, tileRect, area.intersection(tileRect), top, steps) { Float(coverage[$1 * width + $0]) / 255 }
            }
        }
    }

    /// Adjusts one tile's pixels in `area`. An empty `steps` inverts.
    private static func adjust(_ tile: inout CMYKTile?, _ tileRect: IntRect, _ area: IntRect, _ top: Int, _ steps: [Int],
                               _ weight: (Int, Int) -> Float) -> Bool {
        guard var edited = tile else { return false }
        tile = nil
        defer { tile = edited }
        func planes<T: FixedWidthInteger & UnsignedInteger & SIMDScalar>(_ inks: UnsafeMutableRawBufferPointer,
                                                                         _ alphas: UnsafeMutableRawBufferPointer, _: T.Type) {
            let ink = inks.bindMemory(to: SIMD4<T>.self), alpha = alphas.bindMemory(to: T.self)
            steps.withUnsafeBufferPointer { steps in
                for y in area.minY..<area.maxY {
                    let row = (y - tileRect.y) * Tile.size - tileRect.x
                    for x in area.minX..<area.maxX where alpha[row + x] > 0 {
                        let weight = weight(x, y)
                        guard weight > 0 else { continue }
                        var result = ink[row + x]
                        for c in 0..<4 {
                            let original = Int(result[c])
                            let code = steps.isEmpty ? top - original : steps[original * steps.count / (top + 1)]
                            result[c] = weight == 1 ? T(code) : T((Float(original) + Float(code - original) * weight).rounded())
                        }
                        ink[row + x] = result
                    }
                }
            }
        }
        let format = edited.format
        edited.editPlanes { inks, alphas in
            switch format {
            case .cmyk8: planes(inks, alphas, UInt8.self)
            case .cmyk16: planes(inks, alphas, UInt16.self)
            }
        }
        return true
    }
}
