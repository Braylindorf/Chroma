// The Paths panel's dialogs: Make Selection…, Make Work Path…, Fill Path… and Stroke Path….
// Each acts on the active path (or, for Make Work Path, the selection) and records one step.
import ChromaCore
import ChromaTools
import SwiftUI

struct PathDialog: View {
    var kind: PathDialogKind

    var body: some View {
        switch kind {
        case .makeSelection: MakeSelectionFromPathDialog()
        case .makeWorkPath: MakeWorkPathDialog()
        case .fill: FillPathDialog()
        case .stroke: StrokePathDialog()
        }
    }
}

// MARK: - Make Selection

struct MakeSelectionFromPathDialog: View {
    @Environment(EditorSession.self) private var session
    @Environment(\.closeDialog) private var close
    @State private var feather = 0.0
    @State private var antiAlias = true
    @State private var mode: SelectionMode = .replace

    var body: some View {
        let problem = session.pathAvailability.makeSelection
        let hasSelection = session.availability.needsSelection == nil
        DialogFrame(title: "Make Selection", okDisabledReason: problem, width: 360, onOK: ok, onCancel: { close() }) {
            VStack(alignment: .leading, spacing: Theme.space3) {
                if let problem { InlineError(text: problem) }
                Text("Rendering").font(Theme.textHeading).foregroundStyle(Theme.fg)
                LabeledNumberField(label: "Feather radius", value: $feather, range: 0...1000, precision: 1, unit: "px", width: 90)
                Toggle("Anti-aliased", isOn: $antiAlias).toggleStyle(.chroma)
                ChromaMenuPicker(label: "Operation", selection: $mode) {
                    Text("New Selection").tag(SelectionMode.replace)
                    if hasSelection {
                        Text("Add to Selection").tag(SelectionMode.add)
                        Text("Subtract from Selection").tag(SelectionMode.subtract)
                        Text("Intersect with Selection").tag(SelectionMode.intersect)
                    }
                }
                if !hasSelection {
                    Text("No selection: the path makes a new one.").font(Theme.textLabel).foregroundStyle(Theme.muted)
                }
            }
        }
    }

    private func ok() {
        session.loadActivePathAsSelection(mode: mode, feather: feather, antiAlias: antiAlias)
        close()
    }
}

// MARK: - Make Work Path

struct MakeWorkPathDialog: View {
    @Environment(EditorSession.self) private var session
    @Environment(\.closeDialog) private var close
    @State private var tolerance = 2.0

    var body: some View {
        let problem = session.pathAvailability.makeWorkPath
        DialogFrame(title: "Make Work Path", okDisabledReason: problem, width: 320, onOK: ok, onCancel: { close() }) {
            VStack(alignment: .leading, spacing: Theme.space3) {
                if let problem { InlineError(text: problem) }
                LabeledNumberField(label: "Tolerance", value: $tolerance, range: 0.5...10, precision: 1, unit: "px", width: 90)
                Text("Lower values follow the selection's edge more closely with more anchor points.")
                    .font(Theme.textLabel).foregroundStyle(Theme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func ok() {
        session.makeWorkPathFromSelection(tolerance: tolerance)
        close()
    }
}

// MARK: - Fill Path

struct FillPathDialog: View {
    @Environment(EditorSession.self) private var session
    @Environment(AppModel.self) private var app
    @Environment(\.closeDialog) private var close
    @State private var contents: FillDialog.Contents = .foreground
    @State private var custom = RGBA(r: 0.5, g: 0.5, b: 0.5)
    @State private var mode: LayerBlendMode = .normal
    @State private var opacity = 100.0
    @State private var feather = 0.0
    @State private var antiAlias = true
    @State private var preserveTransparency = false

    var body: some View {
        let availability = session.pathAvailability
        let problem = availability.fill
        let paint = availability.paint
        let preserveReason = paint.preserveTransparencyUnavailable
        DialogFrame(title: "Fill Path", okDisabledReason: problem, width: 360, onOK: ok, onCancel: { close() }) {
            VStack(alignment: .leading, spacing: Theme.space3) {
                if let problem { InlineError(text: problem) }
                HStack {
                    ChromaMenuPicker(label: "Contents", selection: $contents) {
                        Text("Foreground color").tag(FillDialog.Contents.foreground)
                        Text("Background color").tag(FillDialog.Contents.background)
                        Text("Color…").tag(FillDialog.Contents.color)
                        Divider()
                        Text("Black").tag(FillDialog.Contents.black)
                        Text("50% gray").tag(FillDialog.Contents.gray)
                        Text("White").tag(FillDialog.Contents.white)
                    }
                    if contents == .color {
                        ColorWell(label: "Fill color", color: $custom)
                            .environment(\.documentColors, session.layerRows.document.profile.interface)
                    }
                }
                HStack {
                    Text("Mode").font(Theme.textLabel).foregroundStyle(Theme.muted)
                    BlendModePicker(mode: $mode)
                }
                NumericSliderRow(label: "Opacity", value: $opacity, range: 0...100, unit: "%")
                LabeledNumberField(label: "Feather radius", value: $feather, range: 0...1000, precision: 1, unit: "px", width: 90)
                    .help("Soften the fill’s edge by this radius.")
                Toggle("Anti-aliased", isOn: $antiAlias).toggleStyle(.chroma)
                    .help("Smooth the fill’s edge across pixels.")
                Toggle("Preserve transparency", isOn: Binding(
                    get: { paint.preservesTransparency || (preserveReason == nil && preserveTransparency) },
                    set: { preserveTransparency = $0 }
                )).toggleStyle(.chroma)
                    .help("Keep the layer's existing transparency.")
                    .disabled(because: preserveReason)
            }
        }
    }

    private func ok() {
        guard contents != .contentAware else { return }
        let color: RGBA = switch contents {
        case .foreground: app.foregroundColor
        case .background: app.backgroundColor
        case .color: custom
        case .black: .black
        case .gray: RGBA(white: 0.5)
        case .white: .white
        case .pattern, .contentAware: .clear
        }
        session.endPendingToolEdits()
        if let problem = session.pathAvailability.fill { session.showMessage(problem) }
        else {
            session.fillPath(color: session.document.grayCodeFromInterface(color), opacity: opacity / 100, blendMode: mode,
                             feather: feather, antiAlias: antiAlias,
                             preserveTransparency: preserveTransparency && session.pathAvailability.paint.preserveTransparencyUnavailable == nil)
        }
        close()
    }
}

// MARK: - Stroke Path

struct StrokePathDialog: View {
    @Environment(EditorSession.self) private var session
    @Environment(\.closeDialog) private var close
    @State private var tool: ToolID?
    @State private var simulatePressure = false

    var body: some View {
        let a = session.pathAvailability
        let choice = tool ?? session.pathStrokeTool
        let problem = a.strokeDialog ?? a.stroke(with: choice)
        let pressureReason = problem ?? PathOps.pressureUnavailableReason(for: choice, options: session.options.paint)
        DialogFrame(title: "Stroke Path", okDisabledReason: problem, width: 320, onOK: ok, onCancel: { close() }) {
            VStack(alignment: .leading, spacing: Theme.space3) {
                if let problem { InlineError(text: problem) }
                ChromaMenuPicker(label: "Tool", selection: Binding(get: { choice }, set: { tool = $0 })) {
                    ForEach(PathAvailability.strokeTools, id: \.self) { t in
                        Text(t.displayName).tag(t)
                    }
                }
                Toggle("Simulate pressure", isOn: Binding(
                    get: { pressureReason == nil && simulatePressure },
                    set: { simulatePressure = $0 }
                )).toggleStyle(.chroma)
                    .help("Taper the pressure at both ends of an open subpath.")
                    .disabled(because: pressureReason)
            }
        }
    }

    private func ok() {
        let choice = tool ?? session.pathStrokeTool
        let pressure = simulatePressure && PathOps.pressureUnavailableReason(for: choice, options: session.options.paint) == nil
        session.strokeActivePath(with: choice, simulatePressure: pressure)
        close()
    }
}
