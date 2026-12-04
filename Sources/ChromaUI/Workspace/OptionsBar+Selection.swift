// Options-bar controls for the newer selection-family tools, bound to `session.options`.
import ChromaCore
import ChromaTools
import SwiftUI

struct SelectionFamilyControls: View {
    let tool: ToolID
    @Environment(EditorSession.self) private var session

    var body: some View {
        switch tool {
        case .singleRowMarquee, .singleColumnMarquee:
            SelectionModeControl()
            ScrubField(label: "Feather", value: bind(\.selection.feather), range: 0...1000, unit: "px", precision: 1,
                       help: "Soften the new selection's edge")
            SelectAndMaskButton()
        case .selectionBrush:
            SelectionModeControl(setting: \.selection.selectionBrushMode, addKeys: "⇧, or ⌥ in Subtract")
            ScrubField(label: "Size", value: bind(\.selection.selectionBrushDiameter), range: 1...5000, unit: "px",
                       help: "Brush diameter ([ and ] change it)")
            ScrubField(label: "Hardness", value: percentage(\.selection.selectionBrushHardness), range: 0...100, unit: "%",
                       help: "Control how soft the selection is at the edge of the brush")
            SelectAndMaskButton()
        case .magneticLasso:
            SelectionModeControl()
            ScrubField(label: "Feather", value: bind(\.selection.feather), range: 0...1000, unit: "px", precision: 1,
                       help: "Soften the new selection’s edge")
            OptionToggle(title: "Anti-alias", isOn: bind(\.selection.antiAlias), help: "Smooth the selection boundary")
            MagneticTracingControls(width: bind(\.selection.magneticWidth), contrast: bind(\.selection.magneticContrast),
                                    frequency: bind(\.selection.magneticFrequency))
            SelectAndMaskButton()
        case .perspectiveCrop:
            perspectiveControls
        case .objectSelection:
            SelectionModeControl()
            OptionMenu(label: "Mode", selection: bind(\.selection.objectSelectionShape), options: ObjectSelectionShape.allCases,
                       title: { $0 == .rectangle ? "Rectangle" : "Lasso" }, help: "Shape to draw around the object")
            OptionToggle(title: "Sample All Layers", isOn: bind(\.selection.objectSelectionSampleAllLayers),
                         help: "Find foreground objects in the merged image")
            SelectAndMaskButton()
        default: EmptyView()
        }
    }

    @ViewBuilder
    private var perspectiveControls: some View {
        ScrubField(label: "W", value: bind(\.selection.perspectiveWidth), range: 0...maxDocumentSide, unit: "px",
                   help: "Output width. Zero uses the width of the crop plane.")
        ScrubField(label: "H", value: bind(\.selection.perspectiveHeight), range: 0...maxDocumentSide, unit: "px",
                   help: "Output height. Zero uses the height of the crop plane.")
        ScrubField(label: "Resolution", value: bind(\.selection.perspectiveResolution), range: 0...9600, unit: "ppi",
                   help: "Output resolution. Zero keeps the document resolution.")
        OptionMenu(label: "Interpolation", selection: bind(\.selection.interpolation), options: Interpolation.allCases,
                   title: \.displayName, help: "How the crop samples pixels between source positions", width: 130)
        Button("Front Image") {
            let document = session.layerRows.document
            session.options.selection.perspectiveWidth = Double(document.size.width)
            session.options.selection.perspectiveHeight = Double(document.size.height)
            session.options.selection.perspectiveResolution = document.resolution
        }
        .help("Use the active document’s dimensions and resolution")
        Button("Clear") {
            session.options.selection.perspectiveWidth = 0
            session.options.selection.perspectiveHeight = 0
            session.options.selection.perspectiveResolution = 0
            session.activeTool.cancelPending(session)
        }
        .help("Clear the crop frame and output dimensions")
        OptionToggle(title: "Show Grid", isOn: bind(\.selection.perspectiveShowGrid), help: "Show perspective guides inside the crop")
    }

    private func bind<T>(_ kp: WritableKeyPath<ToolOptions, T>) -> Binding<T> {
        let session = session
        return Binding(get: { session.options[keyPath: kp] }, set: { session.options[keyPath: kp] = $0 })
    }

    private func percentage(_ kp: WritableKeyPath<ToolOptions, Double>) -> Binding<Double> {
        let value = bind(kp)
        return Binding(get: { value.wrappedValue * 100 }, set: { value.wrappedValue = $0 / 100 })
    }
}

/// Edge-tracing controls use the same units and ranges for the Lasso and the Freeform Pen.
struct MagneticTracingControls: View {
    @Binding var width: Double
    @Binding var contrast: Double
    @Binding var frequency: Double

    var body: some View {
        ScrubField(label: "Width", value: $width, range: 1...256, unit: "px",
                   help: "How far from the pointer to look for an edge")
        ScrubField(label: "Contrast", value: $contrast, range: 0...1, scale: 100, unit: "%",
                   help: "Minimum strength of an edge to follow")
        ScrubField(label: "Frequency", value: $frequency, range: 0...100,
                   help: "How often to add fastening points")
    }
}
