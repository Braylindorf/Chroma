import ChromaCore

/// Something a person can edit in a document that a PSD made from it does not keep.
public enum PSDSaveLoss: Hashable, Sendable {
    /// Other readers may open only the composite above 8,000 layers and groups.
    case layerCount
    /// Other readers may move layers out of groups nested more than ten levels deep.
    case groupDepth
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
    /// Enabled vector and pixel masks are combined into a single pixel mask.
    case mergedMasks
    /// A disabled pixel mask is replaced by the rasterized vector mask.
    case replacedPixelMasks
    /// A disabled or empty vector mask has no coverage and no encodable path.
    case omittedVectorMasks
    /// A cached fill can have a separate outline used only for drawing layer effects.
    case omittedEffectOutlines
    /// The writer leaves out an adjustment layer it cannot encode.
    case adjustment(AdjustmentKind)
    /// An adjustment uses an earlier formula, which the format can't state.
    case earlierFormulas
    /// A solid color's transparency becomes Opacity, and effects that depend on it are drawn as on an opaque shape.
    case translucentFills
    /// Document paths too far from the canvas for the format, by name. `writePSD` refuses them until
    /// `withoutDistantPSDPaths` takes them out.
    case omittedPaths([String])
}

public extension DocumentIO {
    /// What `writePSD` would flatten or leave out, each kind once. Empty when the layers reopen as they are.
    static func psdSaveLosses(in document: Document) -> [PSDSaveLoss] {
        psdSaveLosses(in: document, exporting: false)
    }

    /// Export asks only about limits on reopening the tree. It leaves the source untouched.
    package static func psdSaveLosses(in document: Document, exporting: Bool) -> [PSDSaveLoss] {
        let distant = exporting ? [] : PSDPathResources.distantPaths(in: document)
        var losses: [PSDSaveLoss] = distant.isEmpty ? [] : [.omittedPaths(distant.map(PSDPathResources.displayName))]
        if document.colorMode == .bitmap {
            guard !exporting, let layer = document.layers.first else { return losses }
            if document.layers.count != 1 || !isPlainImage(layer, in: document.bounds) { losses.append(.layers) }
            return losses
        }
        func add(_ loss: PSDSaveLoss) { if !losses.contains(loss) { losses.append(loss) } }
        // Count each group once, independent of the closing records in the file.
        var count = 0
        for (layer, depth) in document.layerTree {
            count += 1
            if count == 8_001 { add(.layerCount) }
            if depth == 10, layer.children != nil { add(.groupDepth) }
            if exporting { continue }
            if layer.effectShapeMask != nil { add(.omittedEffectOutlines) }
            var keepsPattern = false
            switch layer.content {
            case .text: add(.text)
            case .shape: add(.shapes)
            case .solidColor(let color) where color.a > 0 && color.a < 1 && layer.style?.followsShapeOpacity == true: add(.translucentFills)
            case .patternFill(let fill):
                keepsPattern = PSDPatterns.Writer.keepsEditable(fill, mode: document.colorMode)
                if !keepsPattern { add(.patternFills) }
            case .adjustment(let adjustment):
                if (try? PSDAdjustments.write(adjustment, mode: document.colorMode))?.isEmpty != false {
                    add(.adjustment(adjustment.kind))
                    continue // The writer leaves out the whole layer.
                }
                if adjustment.usesEarlierFormula, adjustment.dependsOnFormula { add(.earlierFormulas) }
            default: break
            }
            if let vector = layer.vectorMask,
               PSDWriter.vectorMaskBlock(for: layer, keepsPattern: keepsPattern, size: document.size) == nil {
                if !vector.affectsCoverage { add(.omittedVectorMasks) }
                else if let mask = layer.mask { add(mask.isEnabled ? .mergedMasks : .replacedPixelMasks) }
                else { add(.vectorMasks) }
            }
        }
        return losses
    }

    /// A copy of `document` for a PSD, without the paths `psdSaveLosses` lists as omitted.
    static func withoutDistantPSDPaths(_ document: Document) -> Document {
        let distant = Set(PSDPathResources.distantPaths(in: document).map(\.id))
        guard !distant.isEmpty else { return document }
        var copy = document
        if let path = copy.workPath, distant.contains(path.id) { copy.workPath = nil }
        copy.paths.removeAll { distant.contains($0.id) }
        if let active = copy.activePathID, distant.contains(active) { copy.activePathID = nil }
        return copy
    }

    /// Whether merging `layer` alone drops nothing but transparency, which a Bitmap file shows as white.
    private static func isPlainImage(_ layer: Layer, in canvas: IntRect) -> Bool {
        guard layer.kind == .pixels, layer.isVisible, layer.opacity == 1, layer.fillOpacity == 1, layer.blendMode == .normal, layer.knockout == .none,
              layer.mask == nil, layer.vectorMask == nil, layer.style?.isEmpty != false else { return false }
        guard let bounds = layer.raster.flatMap(PSDPixelRows.bounds) else { return true }
        return canvas.intersection(bounds) == bounds
    }
}
