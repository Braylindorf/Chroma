// CONTRACT. Fields listed here are a contract with the options bar.
import ChromaCore
import CoreGraphics

/// What the Pen, Freeform Pen and Curvature Pen draw.
public enum PenOutput: String, Codable, Sendable, CaseIterable { case path, shape }

public struct VectorOptions: Codable, Sendable, Equatable {
    // Type
    public var fontName = "HelveticaNeue"
    /// The size the user chose (document pixels). Setting it is choosing a size, so it turns `autoFontSize` off.
    public var fontSize: Double = 48 { didSet { autoFontSize = false } }
    /// New text gets a size proportional to the canvas (`TypeSizing.automaticSize`) until the user picks one.
    public var autoFontSize = true
    public var textAlignment: TextAlignment = .left
    public var textAntialiased = true
    // Shapes
    public var cornerRadius: Double = 0
    public var polygonSides: Int = 5
    /// Star indent as a fraction 0…0.99 of the radius (0 = regular polygon).
    public var starInset: Double = 0
    public var lineWeight: Double = 4
    public var fillEnabled = true
    /// nil = use the foreground color.
    public var fillColor: RGBA? = nil
    public var strokeEnabled = false
    public var strokeColor = RGBA.black
    public var strokeWidth: Double = 3
    public var strokeAlignment: StrokeAlignment = .center
    /// Line tool arrowheads.
    public var arrowStart = false
    public var arrowEnd = false
    /// Antialiasing for new shape layers.
    public var shapeAntialiased = true
    public var penOutput = PenOutput.path
    public init() {}

    private enum CodingKeys: String, CodingKey {
        case fontName, fontSize, autoFontSize, textAlignment, textAntialiased, cornerRadius, polygonSides, starInset, lineWeight
        case fillEnabled, fillColor, strokeEnabled, strokeColor, strokeWidth, strokeAlignment
        case arrowStart, arrowEnd, shapeAntialiased, penOutput
    }

    /// Tolerant decoding: missing keys (older saved options) keep their defaults.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func v<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T { (try? c.decodeIfPresent(T.self, forKey: key)) ?? fallback }
        let d = VectorOptions()
        fontName = v(.fontName, d.fontName)
        fontSize = v(.fontSize, d.fontSize)
        autoFontSize = v(.autoFontSize, d.autoFontSize)
        textAlignment = v(.textAlignment, d.textAlignment)
        textAntialiased = v(.textAntialiased, d.textAntialiased)
        cornerRadius = v(.cornerRadius, d.cornerRadius)
        polygonSides = v(.polygonSides, d.polygonSides)
        starInset = v(.starInset, d.starInset)
        lineWeight = v(.lineWeight, d.lineWeight)
        fillEnabled = v(.fillEnabled, d.fillEnabled)
        fillColor = (try? c.decodeIfPresent(RGBA.self, forKey: .fillColor)) ?? nil
        strokeEnabled = v(.strokeEnabled, d.strokeEnabled)
        strokeColor = v(.strokeColor, d.strokeColor)
        strokeWidth = v(.strokeWidth, d.strokeWidth)
        strokeAlignment = v(.strokeAlignment, d.strokeAlignment)
        arrowStart = v(.arrowStart, d.arrowStart)
        arrowEnd = v(.arrowEnd, d.arrowEnd)
        shapeAntialiased = v(.shapeAntialiased, d.shapeAntialiased)
        penOutput = v(.penOutput, d.penOutput)
    }
}

extension VectorOptions {
    func styledShape(_ kind: ShapeKind, rect: CGRect, document: Document, foreground: RGBA) -> ShapeContent {
        let fill = fillColor.map { document.grayCodeFromInterface($0) } ?? foreground
        var shape = ShapeContent(kind: kind, rect: rect, fill: fillEnabled ? fill : nil,
                                 stroke: strokeEnabled ? document.grayCodeFromInterface(strokeColor) : nil,
                                 strokeWidth: strokeEnabled ? strokeWidth : 0)
        shape.strokeAlignment = strokeAlignment
        shape.antialiased = shapeAntialiased
        return shape
    }
}
