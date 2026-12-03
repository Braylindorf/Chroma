// The Artboard section in Properties: where the active board is, how big it is and what it is filled with.
import ChromaCore
import ChromaTools
import Observation
import SwiftUI

struct ArtboardProperties: View {
    var layerID: LayerID
    var board: Artboard
    /// Why the board can't be moved or resized (nil: it can).
    var lockReason: String?
    @Environment(EditorSession.self) private var session

    var body: some View {
        let profile = session.layerRows.document.profile
        let unavailable = ToolID.artboard.unavailableReason(mode: profile.mode, depth: profile.depth)
        let size = board.rect.size
        let isSquare = size.width == size.height
        PanelSection(title: "Artboard") {
            ArtboardFrameFields(layerID: layerID, rect: board.rect)
                .disabled(because: unavailable ?? lockReason)
            Grid(alignment: .leading, horizontalSpacing: Theme.space2, verticalSpacing: Theme.space1) {
                row("Size", session.artboardPreset(of: size, on: layerID), ArtboardPreset.allCases, help: ArtboardHelp.size,
                    reason: unavailable ?? lockReason)
                row("Orientation", session.artboardOrientation(of: size, on: layerID), ArtboardOrientation.allCases, help: ArtboardHelp.orientation,
                    reason: unavailable ?? lockReason ?? (isSquare ? "The artboard is square: change its width or height first." : nil))
                ArtboardBackgroundEditor(board: layerID, background: board.background) { well, fill in
                    row("Background", fill, ArtboardFill.allCases, help: ArtboardHelp.background, reason: unavailable) {
                        well.disabled(because: unavailable)
                    }
                }
            }
        }
        .id(layerID)
    }

    /// A menu beside its name, in line with the others, and what stands after it.
    private func row<Value: Hashable & RawRepresentable<String>>(_ label: String, _ selection: Binding<Value>, _ options: [Value], help: String,
                                                                 reason: String?, @ViewBuilder trailing: () -> some View = { EmptyView() }) -> some View {
        GridRow {
            Text(label).font(Theme.textLabel).foregroundStyle(Theme.muted).accessibilityHidden(true)
            HStack(spacing: Theme.space1) {
                Picker(label, selection: selection) {
                    ForEach(options, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .labelsHidden().pickerStyle(.menu).buttonSizing(.flexible).frame(maxWidth: .infinity)
                .help(help)
                .disabled(because: reason)
                trailing()
            }
        }
    }
}

/// X, Y, W and H in the ruler unit. A board sits on whole pixels, so a number in another unit becomes the nearest one.
private struct ArtboardFrameFields: View {
    var layerID: LayerID
    var rect: IntRect
    @Environment(EditorSession.self) private var session
    @Environment(CanvasPreferences.self) private var prefs
    @State private var edit = ArtboardFrameEdit()

    var body: some View {
        HStack(spacing: Theme.space2) {
            VStack(spacing: Theme.space1) {
                field("X", .x, name: "X", help: "Left edge of the artboard. Its layers move with it.")
                field("Y", .y, name: "Y", help: "Top edge of the artboard. Its layers move with it.")
            }
            Spacer(minLength: 0)
            VStack(spacing: Theme.space1) {
                field("W", .width, name: "width", help: "Width of the artboard. Its layers stay in place.")
                field("H", .height, name: "height", help: "Height of the artboard. Its layers stay in place.")
            }
        }
        // A change from elsewhere replaces a number that isn't finished.
        .onChange(of: rect) { _, _ in edit.pending = nil }
        // Another layer became active before the field was left. The number is still for this board, unless the change
        // came from undo or another step.
        .onDisappear {
            if edit.historyRevision == session.historyRevision { finish() } else { edit.pending = nil }
        }
    }

    private func field(_ label: String, _ edge: ShapeFrameEdge, name: String, help: String) -> some View {
        let unit = prefs.rulerUnit, limits = limits(edge), pixel = inUnit(1, edge)
        return FrameField(label: label, name: name, owner: "Artboard", help: help,
                          value: Binding(get: { shown(pixels(edge), edge) }, set: { set(edge, to: $0) }),
                          range: inUnit(limits.lowerBound, edge)...inUnit(limits.upperBound, edge),
                          perPoint: pixel, precision: unit.fieldPrecision, unit: unit, step: max(unit.fieldStep, pixel),
                          snap: { shown(nearestPixel($0, edge), edge) }, onCommit: finish)
    }

    // MARK: Units

    private func reference(_ edge: ShapeFrameEdge) -> Double {
        let size = session.layerRows.document.size
        return Double(edge == .x || edge == .width ? size.width : size.height)
    }
    private func inUnit(_ pixels: Int, _ edge: ShapeFrameEdge) -> Double {
        prefs.rulerUnit.fromPixels(Double(pixels), resolution: session.layerRows.document.resolution, reference: reference(edge))
    }
    private func shown(_ pixels: Int, _ edge: ShapeFrameEdge) -> Double {
        NumberText.quantize(inUnit(pixels, edge), precision: prefs.rulerUnit.fieldPrecision)
    }
    private func nearestPixel(_ value: Double, _ edge: ShapeFrameEdge) -> Int {
        let pixels = prefs.rulerUnit.toPixels(value, resolution: session.layerRows.document.resolution, reference: reference(edge))
        let limits = limits(edge)
        return Int(clamp(pixels.rounded(), Double(limits.lowerBound), Double(limits.upperBound)))
    }
    private func limits(_ edge: ShapeFrameEdge) -> ClosedRange<Int> {
        let canvas = IntRect(size: session.layerRows.document.size), positions = ArtboardTools.positions(for: rect, in: canvas)
        return switch edge {
        case .x: positions.x
        case .y: positions.y
        case .width: 1...max(1, canvas.width)
        case .height: 1...max(1, canvas.height)
        }
    }

    // MARK: Editing

    private func pixels(_ edge: ShapeFrameEdge) -> Int {
        if let pending = edit.pending, pending.edge == edge { return pending.pixels }
        return switch edge {
        case .x: rect.x
        case .y: rect.y
        case .width: rect.width
        case .height: rect.height
        }
    }

    private func set(_ edge: ShapeFrameEdge, to value: Double) {
        guard value != shown(pixels(edge), edge) else { return }
        edit.pending = (edge, nearestPixel(value, edge))
        edit.historyRevision = session.historyRevision
    }

    private func finish() {
        guard let (edge, pixels) = edit.pending else { return }
        edit.pending = nil
        switch edge {
        case .x: session.moveArtboard(layerID, x: pixels)
        case .y: session.moveArtboard(layerID, y: pixels)
        case .width: session.resizeArtboard(layerID, width: pixels)
        case .height: session.resizeArtboard(layerID, height: pixels)
        }
    }
}

/// The number being typed or dragged. The board takes it when it is finished, as with the options bar's fields. An object,
/// so a field that has just gone and a key press still waiting to be recorded see the same one.
@Observable @MainActor
private final class ArtboardFrameEdit {
    var pending: (edge: ShapeFrameEdge, pixels: Int)?
    @ObservationIgnored var historyRevision = 0
}
