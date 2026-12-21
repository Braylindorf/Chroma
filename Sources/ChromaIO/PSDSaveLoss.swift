import ChromaCore

/// Something a person can edit in a document that a PSD made from it does not keep.
public enum PSDSaveLoss: Hashable, Sendable {
    /// Bitmap files hold a single merged image.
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
            let isSingleImage = document.layers.count <= 1 && document.layers.allSatisfy { $0.kind == .pixels }
            return isSingleImage ? [] : [.layers]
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
}
