import ChromaCore
import SwiftUI

struct NewGuideDialog: View {
    @Environment(EditorSession.self) private var session
    @Environment(\.closeDialog) private var close
    @State private var orientation = Guide.Orientation.horizontal
    @State private var position = "0"

    var body: some View {
        let unit = session.canvasPreferences.rulerUnit
        let pixels = pixelPosition(unit: unit)
        let reason = session.newGuideUnavailableReason ?? (pixels == nil ? "Enter a valid position." : nil)
        DialogFrame(title: "New Guide", okDisabledReason: reason, width: 340,
                    onOK: { addGuide(unit: unit) }, onCancel: { close() }) {
            VStack(alignment: .leading, spacing: Theme.space3) {
                ChromaSegmented("Orientation", selection: $orientation, options: [(.horizontal, "Horizontal"), (.vertical, "Vertical")])
                    .help("Choose whether the guide runs horizontally or vertically.")
                HStack(spacing: Theme.space2) {
                    Text("Position").font(Theme.textLabel).foregroundStyle(Theme.fg)
                        .accessibilityHidden(true)
                    TextField("Position", text: $position)
                        .font(Theme.textData)
                        .accessibilityLabel("Position")
                        .help("Enter the guide position in \(unit.label.lowercased()).")
                    Text(unit.suffix).font(Theme.textLabel).foregroundStyle(Theme.muted)
                }
            }
        }
    }

    private func pixelPosition(unit: LengthUnit) -> Double? {
        let doc = session.layerRows.document
        return GuidePosition.pixels(position, orientation: orientation, unit: unit, size: doc.size, resolution: doc.resolution)
    }

    private func addGuide(unit: LengthUnit) {
        guard session.newGuideUnavailableReason == nil, let pixels = pixelPosition(unit: unit) else { return }
        session.addGuide(orientation, at: pixels)
        close()
    }
}

enum GuidePosition {
    /// Converts a signed ruler position. Ruler drags also allow guides beyond the document edge.
    static func pixels(_ text: String, orientation: Guide.Orientation, unit: LengthUnit, size: IntSize, resolution: Double) -> Double? {
        let number = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "−", with: "-")
            .replacingOccurrences(of: ",", with: ".")
        guard let value = Double(number), value.isFinite else { return nil }
        let reference = orientation == .vertical ? size.width : size.height
        let position = unit.toPixels(value, resolution: resolution, reference: Double(reference))
        return position.isFinite ? position : nil
    }
}
