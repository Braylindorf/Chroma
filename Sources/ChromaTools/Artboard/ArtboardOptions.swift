import ChromaCore

/// Defaults for new artboards in the options bar.
public struct ArtboardOptions: Equatable, Sendable {
    public var size = IntSize(width: 1920, height: 1080)
    public var background: Artboard.Background = .white
    public init() {}
}

/// Common document sizes in pixels. Letter and A4 use 300 pixels per inch.
public enum ArtboardPreset: String, CaseIterable, Sendable {
    case iPhone = "iPhone"
    case iPad = "iPad"
    case web = "Web 1920 × 1080"
    case letter = "Letter"
    case a4 = "A4"
    case custom = "Custom"

    public var size: IntSize? {
        switch self {
        case .iPhone: IntSize(width: 1170, height: 2532)
        case .iPad: IntSize(width: 1640, height: 2360)
        case .web: IntSize(width: 1920, height: 1080)
        case .letter: IntSize(width: 2550, height: 3300)
        case .a4: IntSize(width: 2480, height: 3508)
        case .custom: nil
        }
    }
}
