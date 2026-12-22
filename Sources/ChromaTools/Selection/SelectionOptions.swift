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
    // Optional storage lets options encoded without these settings decode with the same defaults.
    private var storedCropOutput: CropOutput?
    private var storedCropOverlay: CropOverlay?
    public var cropOutput: CropOutput {
        get { storedCropOutput ?? CropOutput() }
        set { storedCropOutput = newValue == CropOutput() ? nil : newValue }
    }
    public var cropOverlay: CropOverlay {
        get { storedCropOverlay ?? .ruleOfThirds }
        set { storedCropOverlay = newValue == .ruleOfThirds ? nil : newValue }
    }
    // Perspective Crop. Zero derives the dimension from the quadrilateral or keeps document resolution.
    public var perspectiveWidth: Double = 0
    public var perspectiveHeight: Double = 0
    public var perspectiveResolution: Double = 0
    public var perspectiveShowGrid = true
    // Free Transform
    public var interpolation: Interpolation = .bicubic
    private var storedTransformSizesApart: Bool?
    /// Whether width and height keep their proportions when one is entered, as a corner handle keeps them.
    public var linksTransformSize: Bool {
        get { storedTransformSizesApart != true }
        set { storedTransformSizesApart = newValue ? nil : true }
    }
    public init() {}
}

/// Composition guides drawn inside the pending crop.
public enum CropOverlay: String, Codable, Sendable, CaseIterable {
    case none, ruleOfThirds, grid, diagonal, goldenRatio

    public var displayName: String {
        switch self {
        case .none: "None"
        case .ruleOfThirds: "Rule of Thirds"
        case .grid: "Grid"
        case .diagonal: "Diagonal"
        case .goldenRatio: "Golden Ratio"
        }
    }
}

/// Zero derives a dimension from the crop frame or keeps the document resolution.
public struct CropOutput: Codable, Sendable, Equatable {
    public var width: Double = 0
    public var height: Double = 0
    public var resolution: Double = 0

    public init() {}

    package var aspect: Double? {
        guard let w = Self.dimension(width), let h = Self.dimension(height) else { return nil }
        return Double(w) / Double(h)
    }

    static func dimension(_ value: Double) -> Int? {
        guard value.isFinite, value > 0, value <= Double(ImageOps.maximumSide) else { return nil }
        return max(1, Int(value.rounded()))
    }
}
