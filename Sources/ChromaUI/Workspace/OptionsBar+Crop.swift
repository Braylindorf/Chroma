import ChromaCore
import ChromaTools
import SwiftUI

struct CropControls: View {
    @Environment(EditorSession.self) private var session

    var body: some View {
        let tool = session.tool(for: .crop) as? CropTool
        let rotateReason = session.inkReason(.rotate)
        let sizeReason = session.inkReason(.imageSize)
        let ratioReason = session.options.selection.cropOutput.aspect != nil && sizeReason == nil
            ? "Width and height set the crop ratio." : nil
        CropRatioMenu(selection: bind(\.selection.cropRatio))
            .disabled(because: ratioReason)
        OptionToggle(title: "Delete Cropped Pixels", isOn: bind(\.selection.deleteCroppedPixels),
                     help: "Off keeps pixels outside the crop so you can move them back")
        OptionDivider()
        Button("Straighten") { tool?.toggleStraightening(session) }
            .buttonStyle(OptionButtonStyle(isSelected: tool?.controls.straightening == true))
            .help("Drag along an edge to make it horizontal or vertical")
            .accessibilityValue(tool?.controls.straightening == true ? "On" : "Off")
            .disabled(because: rotateReason)
        ScrubField(label: "Angle", value: Binding(get: { tool?.controls.angle ?? 0 },
                                                 set: { tool?.setAngle($0, session) }),
                   range: -180...180, unit: "°", precision: 1, help: "Set the crop frame angle")
            .disabled(because: rotateReason)
        OptionDivider()
        ScrubField(label: "W", value: bind(\.selection.cropOutput.width), range: 0...maxDocumentSide, unit: "px",
                   help: "Output width. Zero derives it from the crop.")
            .disabled(because: sizeReason)
        ScrubField(label: "H", value: bind(\.selection.cropOutput.height), range: 0...maxDocumentSide, unit: "px",
                   help: "Output height. Zero derives it from the crop.")
            .disabled(because: sizeReason)
        ScrubField(label: "Resolution", value: bind(\.selection.cropOutput.resolution), range: 0...9600, unit: "ppi",
                   help: "Output resolution. Zero keeps the document resolution.")
            .disabled(because: sizeReason)
        Button("Clear") { session.options.selection.cropOutput = CropOutput() }
            .buttonStyle(OptionButtonStyle())
            .help("Clear the output dimensions and resolution")
            .disabled(because: sizeReason)
        OptionMenu(label: "Overlay", selection: bind(\.selection.cropOverlay), options: CropOverlay.allCases,
                   title: \.displayName, help: "Show composition guides inside the crop", width: 130)
    }

    private func bind<T>(_ keyPath: WritableKeyPath<ToolOptions, T>) -> Binding<T> {
        let session = session
        return Binding(get: { session.options[keyPath: keyPath] }, set: { session.options[keyPath: keyPath] = $0 })
    }
}
