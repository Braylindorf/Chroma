// CONTRACT. Fields listed here are a contract with the options bar.
import ChromaCore

public enum MarqueeStyle: String, Codable, Sendable, CaseIterable { case normal, fixedRatio, fixedSize }
public enum Interpolation: String, Codable, Sendable, CaseIterable {
    case nearestNeighbor, bilinear, bicubic
    public var displayName: String {
        switch self { case .nearestNeighbor: "Nearest Neighbor"; case .bilinear: "Bilinear"; case .bicubic: "Bicubic" }
    }
}
public enum CropRatio: Codable, Sendable, Equatable, Hashable {
    case free, original, square
    case ratio(Double, Double)
}

/// The Selection Brush offers the modes of the other selection tools, kept in its own setting.
public typealias SelectionBrushMode = SelectionMode
public enum ObjectSelectionShape: String, Codable, Sendable, CaseIterable { case rectangle, lasso }
/// What a Move-tool click picks with Auto-Select on: the topmost layer under the pointer, or the outermost group
/// that holds it (inside an artboard, the outermost group within the board).
public enum AutoSelectTarget: String, Codable, Sendable, CaseIterable { case layer, group }
/// What Align and Distribute measure against: the selected layers' (or the pixel selection's) bounds, or the canvas.
public enum AlignReference: String, Codable, Sendable, CaseIterable { case selection, canvas }

public struct SelectionOptions: Codable, Sendable, Equatable {
    public var mode: SelectionMode = .replace
    /// Feather radius in px applied to new marquee/lasso selections.
    public var feather: Double = 0
    public var antiAlias = true
    public var marqueeStyle: MarqueeStyle = .normal
    public var fixedWidth: Double = 1
    public var fixedHeight: Double = 1
    // Magnetic Lasso
    public var magneticWidth: Double = 10
    public var magneticContrast: Double = 0.1
    public var magneticFrequency: Double = 57
    // Magic Wand
    public var wandTolerance: Double = 32       // 0…255
    public var wandContiguous = true
    public var wandSampleAllLayers = false
    // Quick Selection
    public var quickSelectionDiameter: Double = 20
    public var quickSelectionSampleAllLayers = false
    // Selection Brush. Adds by default, whatever `mode` is: a selection is usually painted in several strokes.
    public var selectionBrushMode: SelectionBrushMode = .add
    public var selectionBrushDiameter: Double = 20
    public var selectionBrushHardness: Double = 1
    // Object Selection
    public var objectSelectionShape: ObjectSelectionShape = .rectangle
    public var objectSelectionSampleAllLayers = false
    // Move
    public var autoSelectLayer = false
    public var autoSelectTarget: AutoSelectTarget = .layer
    public var showTransformControls = false
    public var alignTo: AlignReference = .selection
    // Crop
    public var cropRatio: CropRatio = .free
    public var deleteCroppedPixels = true
    // Perspective Crop. Zero derives the dimension from the quadrilateral or keeps document resolution.
    public var perspectiveWidth: Double = 0
    public var perspectiveHeight: Double = 0
    public var perspectiveResolution: Double = 0
    public var perspectiveShowGrid = true
    // Free Transform
    public var interpolation: Interpolation = .bicubic
    public init() {}
}
