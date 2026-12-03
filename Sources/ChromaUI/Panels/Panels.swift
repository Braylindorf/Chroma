// CONTRACT. Panel registry. The type names, `init()` and `PanelKind` are a contract with the
// shell's dock. Each panel reads `@Environment(EditorSession.self)`; panel views live in their own files.
import ChromaCore
import SwiftUI

public enum PanelKind: String, CaseIterable, Identifiable, Sendable {
    case layers, paths, properties, adjustments, history, color, swatches, gradients, patterns, navigator, histogram, info
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .layers: "Layers"; case .paths: "Paths"; case .properties: "Properties"; case .adjustments: "Adjustments"
        case .history: "History"; case .color: "Color"; case .swatches: "Swatches"
        case .gradients: "Gradients"; case .patterns: "Patterns"
        case .navigator: "Navigator"; case .histogram: "Histogram"; case .info: "Info"
        }
    }
    public var symbol: String {
        switch self {
        case .layers: "square.3.layers.3d"; case .paths: "point.bottomleft.forward.to.point.topright.scurvepath"
        case .properties: "slider.horizontal.3"; case .adjustments: "circle.lefthalf.filled"
        case .history: "clock.arrow.circlepath"; case .color: "paintpalette"; case .swatches: "square.grid.3x3.fill"
        case .gradients: "square.bottomhalf.filled"; case .patterns: "checkerboard.rectangle"
        case .navigator: "map"; case .histogram: "chart.bar"; case .info: "info.circle"
        }
    }
    @MainActor @ViewBuilder public func makeView() -> some View {
        switch self {
        case .layers: LayersPanel()
        case .paths: PathsPanel()
        case .properties: PropertiesPanel()
        case .adjustments: AdjustmentsPanel()
        case .history: HistoryPanel()
        case .color: ColorPanel()
        case .swatches: SwatchesPanel()
        case .gradients: GradientsPanel()
        case .patterns: PatternsPanel()
        case .navigator: NavigatorPanel()
        case .histogram: HistogramPanel()
        case .info: InfoPanel()
        }
    }
}
