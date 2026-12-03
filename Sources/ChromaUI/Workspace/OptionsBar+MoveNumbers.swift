import ChromaCore
import ChromaTools
import SwiftUI

/// The open transform as numbers: its reference point, where that is, and the size, angle and skew of the box.
struct TransformNumberControls: View {
    @Environment(EditorSession.self) private var session

    var body: some View {
        // The fields read the numbers themselves, so a drag on the canvas updates them and not the bar.
        if let readout = SelectionTools.transformReadout(session), let box = readout.box {
            Group {
                ReferencePointPicker(anchor: Binding(
                    get: { readout.anchor },
                    set: { if let anchor = $0 { SelectionTools.setTransformReference(anchor, box: box, in: session) } }
                ))
                field("X", .x, readout, box, range: Self.positions, unit: "px", help: "Where the reference point is across the canvas")
                field("Y", .y, readout, box, range: Self.positions, unit: "px", help: "Where the reference point is down the canvas")
                HStack(spacing: Theme.space1) {
                    field("W", .width, readout, box, range: Self.sizes, unit: "%",
                          help: "Width, as a part of the original. A negative number flips.")
                    linkButton
                    field("H", .height, readout, box, range: Self.sizes, unit: "%",
                          help: "Height, as a part of the original. A negative number flips.")
                }
                field("Angle", .angle, readout, box, range: -3600...3600, unit: "°", help: "Turn clockwise about the reference point")
                field("H skew", .horizontalSkew, readout, box, range: -90...90, unit: "°",
                      help: "Slant the sides. A positive number moves the bottom right.")
                field("V skew", .verticalSkew, readout, box, range: -90...90, unit: "°",
                      help: "Slant the top and bottom. A positive number moves the right side down.")
            }
            .id(box)
        }
    }

    private static let positions = -maxDocumentSide...maxDocumentSide
    /// Wide enough that what a layer can't be scaled to is refused with the reason, not cut short.
    private static let sizes = -1_000_000.0...1_000_000

    private func field(_ label: String, _ field: TransformField, _ readout: TransformReadout, _ box: UInt64,
                       range: ClosedRange<Double>, unit: String, help: String) -> some View {
        let session = session
        return ScrubField(label: label, value: Binding(
            get: { readout.numbers[field] },
            set: { SelectionTools.enterTransformNumber($0, for: field, box: box, in: session) }
        ), range: range, unit: unit, precision: TransformNumbers.precision, help: help, fieldWidth: 54, increment: 1,
                          onTyping: { SelectionTools.typeTransformNumber($0, for: field, box: box, in: session) })
    }

    private var linkButton: some View {
        let session = session, linked = session.options.selection.linksTransformSize
        return Button { session.options.selection.linksTransformSize.toggle() } label: {
            Image(systemName: "link").font(Theme.textLabel)
        }
        .buttonStyle(ChromaIconButtonStyle(isSelected: linked, size: OptionMetrics.height))
        .help(linked ? "Width and height keep their proportions. Click to set them apart." : "Keep the proportions of width and height")
        .accessibilityLabel("Link width and height")
        .accessibilityValue(linked ? "On" : "Off")
        .accessibilityAddTraits(linked ? .isSelected : [])
    }
}

/// Nine small squares, one for each corner, edge and the middle of the box. None is filled where the point was
/// dragged elsewhere.
private struct ReferencePointPicker: View {
    @Binding var anchor: CanvasAnchor?
    private static let side = OptionMetrics.height / 3

    var body: some View {
        Grid(horizontalSpacing: 0, verticalSpacing: 0) {
            ForEach(0..<3, id: \.self) { row in
                GridRow {
                    ForEach(0..<3, id: \.self) { column in cell(CanvasAnchor.allCases[row * 3 + column]) }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Reference point")
    }

    private func cell(_ cell: CanvasAnchor) -> some View {
        let isSelected = cell == anchor
        return Button { anchor = cell } label: {
            Rectangle()
                .fill(isSelected ? Theme.accent : Theme.stage)
                .overlay(Rectangle().strokeBorder(isSelected ? Theme.accent : Theme.muted, lineWidth: 1))
                .frame(width: 5, height: 5)
                .frame(width: Self.side, height: Self.side)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("\(cell.title) reference point: what the box is measured, turned and ⌥-scaled from. "
              + "Drag the cross on the canvas to put it elsewhere (with ⌥ from the middle or a handle).")
        .accessibilityLabel("\(cell.title) reference point")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
