import ChromaCore

/// Something a person can edit in a document that a PSD made from it does not keep.
public enum PSDSaveLoss: Hashable, Sendable {
    /// Bitmap files hold a single merged image, without layers or anything a layer carries.
    case layers
    /// Text layers are written as pixels.
    case text
    /// Shape layers are written as pixels.
    case shapes
    /// Pattern Fill layers without a PSD descriptor are written as pixels.
    case patternFills
    /// Vector masks the format or the layer can't carry are rendered into the pixel mask.
    case vectorMasks
    /// The writer leaves out an adjustment layer it cannot encode.
    case adjustment(AdjustmentKind)
}

public extension DocumentIO {
    /// What `writePSD` would flatten or leave out, each kind once. Empty when the layers reopen as they are.
    static func psdSaveLosses(in document: Document) -> [PSDSaveLoss] {
        if document.colorMode == .bitmap {
            guard let layer = document.layers.first else { return [] }
            return document.layers.count == 1 && isPlainImage(layer, in: document.bounds) ? [] : [.layers]
        }
        var losses: [PSDSaveLoss] = []
        func add(_ loss: PSDSaveLoss) { if !losses.contains(loss) { losses.append(loss) } }
        for layer in document.allLayers {
            var keepsPattern = false
            switch layer.content {
            case .text: add(.text)
            case .shape: add(.shapes)
            case .patternFill(let fill):
                keepsPattern = PSDPatterns.Writer.keepsEditable(fill, mode: document.colorMode)
                if !keepsPattern { add(.patternFills) }
            case .adjustment(let adjustment):
                if let blocks = try? PSDAdjustments.write(adjustment), blocks.isEmpty {
                    add(.adjustment(adjustment.kind))
                    continue // The writer leaves out the whole layer.
                }
            default: break
            }
            if let vector = layer.vectorMask, !vector.path.isEmpty,
               PSDWriter.vectorMaskBlock(for: layer, keepsPattern: keepsPattern, size: document.size) == nil {
                add(.vectorMasks)
            }
        }
        return losses
    }

    /// Whether merging `layer` alone drops nothing but transparency, which a Bitmap file shows as white.
    private static func isPlainImage(_ layer: Layer, in canvas: IntRect) -> Bool {
        guard layer.kind == .pixels, layer.isVisible, layer.opacity == 1, layer.fillOpacity == 1, layer.blendMode == .normal,
              layer.mask == nil, layer.vectorMask == nil, layer.style?.isEmpty != false else { return false }
        guard let bounds = layer.raster.flatMap(PSDPixelRows.bounds) else { return true }
        return canvas.intersection(bounds) == bounds
    }
}
