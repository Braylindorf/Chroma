import ChromaTools
import SwiftUI

/// What bends the open box in Warp: a preset and its three numbers, or the grid on the canvas.
struct WarpControls: View {
    @Environment(EditorSession.self) private var session

    var body: some View {
        let session = session
        if let readout = SelectionTools.transformReadout(session), let box = readout.box {
            let reason = readout.warpStyle.isPreset ? nil : "Choose a preset to bend the box by numbers."
            Group {
                OptionMenu(label: "Warp", selection: Binding(
                    get: { readout.warpStyle },
                    set: { SelectionTools.setWarpStyle($0, box: box, in: session) }
                ), options: WarpStyle.allCases, title: \.title, sections: [[.flat, .custom], WarpStyle.presets],
                           help: "Bend the box with a preset, or drag the grid on the canvas for a custom bend")
                field("Bend", .bend, readout, box, help: "How far the preset bends. A negative number bends the other way.")
                    .disabled(because: reason)
                field("H distort", .horizontalDistortion, readout, box,
                      help: "Horizontal distortion. A positive number makes the right side taller and the left side shorter.")
                    .disabled(because: reason)
                field("V distort", .verticalDistortion, readout, box,
                      help: "Vertical distortion. A positive number makes the bottom wider and the top narrower.")
                    .disabled(because: reason)
            }
            .id(box)
            OptionDivider()
        }
    }

    private func field(_ label: String, _ field: TransformField, _ readout: TransformReadout, _ box: UInt64,
                       help: String) -> some View {
        let session = session
        return ScrubField(label: label, value: Binding(
            get: { readout.numbers[field] },
            set: { SelectionTools.enterTransformNumber($0, for: field, box: box, in: session) }
        ), range: -100...100, unit: "%", precision: TransformNumbers.precision, help: help, fieldWidth: 54, increment: 1,
                          onTyping: { SelectionTools.typeTransformNumber($0, for: field, box: box, in: session) })
    }
}
