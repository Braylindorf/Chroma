// Options-bar controls for the Pen and path selection tools, bound to `session.options`.
import ChromaCore
import ChromaTools
import SwiftUI

struct PathFamilyControls: View {
    let tool: ToolID
    @Environment(EditorSession.self) private var session
    @State private var showsSelection = false

    var body: some View {
        if session.isFreeTransforming {
            FreeTransformToggle()
            OpenTransformControls()
        } else {
            toolControls
        }
    }

    @ViewBuilder private var toolControls: some View {
        switch tool {
        case .pen, .freeformPen, .curvaturePen:
            let session = session
            let output = session.options.vector.penOutput
            let magnetic = tool == .freeformPen && session.options.path.magnetic
            OptionTextSegments(selection: Binding(get: { session.options.vector.penOutput }, set: { session.setPenOutput($0) }),
                               options: PenOutput.allCases,
                               title: { $0 == .path ? "Path" : "Shape" },
                               choiceHelp: { $0 == .path ? "Draw an editable document path"
                                                         : "Draw shape layers. Each new contour makes its own layer." },
                               reason: { $0 == .shape ? session.penShapeReason : nil },
                               help: "What the Pen draws")
            OptionDivider()
            if output == .path {
                makeControls
            } else {
                ShapePaintControls(strokeWidthLabel: magnetic ? "Stroke width" : "Width")
            }
            if tool == .pen {
                OptionToggle(title: "Auto Add/Delete", isOn: bind(\.path.autoAddDelete),
                             help: "Click an existing segment to add an anchor or an existing anchor to delete it")
            }
            if tool == .freeformPen {
                ScrubField(label: "Curve Fit", value: bind(\.path.curveFit), range: 0.2...10, unit: "px", precision: 1,
                           help: "Maximum deviation between the trace and the fitted curve")
                OptionToggle(title: "Magnetic", isOn: Binding(get: { session.options.path.magnetic }, set: { enabled in
                    session.endPendingToolEdits()
                    session.options.path.magnetic = enabled
                }), help: "Follow edges in the visible image")
                if magnetic {
                    MagneticTracingControls(width: bind(\.path.magneticWidth), contrast: bind(\.path.magneticContrast),
                                            frequency: bind(\.path.magneticFrequency))
                }
            }
        case .pathSelection:
            ContourOperationControls()
            OptionDivider()
            makeControls
        case .addAnchorPoint, .deleteAnchorPoint, .convertPoint, .directSelection:
            makeControls
        default:
            EmptyView()
        }
    }

    private var makeControls: some View {
        let path = session.snapshot.activePath
        return Group {
            Text("Make").font(Theme.textLabel).foregroundStyle(Theme.muted)
            Button("Selection…") { showsSelection = true }
                .buttonStyle(OptionButtonStyle())
                .disabled(because: path == nil || path?.isEmpty == true ? "Draw or select a path first." : nil)
                .popover(isPresented: $showsSelection) {
                    if let path {
                        MakePathSelectionControls(path: path) { showsSelection = false }
                    }
                }
            Button("Mask") {
                session.addVectorMaskFromPath()
                CanvasFocus.restore()
            }
            .buttonStyle(OptionButtonStyle())
            .accessibilityLabel("Make vector mask")
            .help("Mask the active layer with the active path")
            .disabled(because: session.menuFacts.vectorMask.addFromPathReason)
            Button("Shape") {
                session.makeShapeFromActivePath()
                CanvasFocus.restore()
            }
            .buttonStyle(OptionButtonStyle())
            .accessibilityLabel("Make shape")
            .help("Create a shape layer from the active path")
            .disabled(because: session.makePathShapeReason)
        }
    }

    private func bind<T>(_ kp: WritableKeyPath<ToolOptions, T>) -> Binding<T> {
        let session = session
        return Binding(get: { session.options[keyPath: kp] }, set: { session.options[keyPath: kp] = $0 })
    }
}

/// How Path Selection's contours combine with the ones before them, and Merge.
private struct ContourOperationControls: View {
    @Environment(EditorSession.self) private var session

    var body: some View {
        let session = session
        OptionSegments(selection: Binding<PathOperation?>(get: { session.contourOperation }, set: { operation in
            if let operation { session.setContourOperation(operation) }
            CanvasFocus.restore()
        }), options: PathOperation.choices, symbol: { $0?.symbol ?? "" }, title: { $0?.title ?? "" },
                       choiceHelp: { $0.map(session.contourOperationHelp) ?? "" }, help: "Selected contours")
            .disabled(because: session.contourOperationReason)
        Button("Merge") {
            session.mergeContours()
            CanvasFocus.restore()
        }
        .buttonStyle(OptionButtonStyle())
        .accessibilityLabel("Merge contours")
        .help("Replace all contours with the outline of the area they fill")
        .disabled(because: session.mergeContoursReason)
    }
}

private extension PathOperation {
    var symbol: String {
        switch self {
        case .combine: "plus.square"
        case .subtract: "minus.square"
        case .intersect: "square.on.square.intersection.dashed"
        case .exclude: "xmark.square"
        }
    }
}

private struct MakePathSelectionControls: View {
    let path: VectorPath
    let dismiss: () -> Void
    @Environment(EditorSession.self) private var session
    @State private var feather = 0.0
    @State private var antiAlias = true
    @State private var mode = SelectionMode.replace

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.space2) {
            Text("Make Selection").font(Theme.textLabel)
            ScrubField(label: "Feather", value: $feather, range: 0...250, unit: "px", precision: 1,
                       help: "Soften the selection edge")
            OptionToggle(title: "Anti-alias", isOn: $antiAlias, help: "Smooth the selection boundary")
            OptionMenu(label: "Operation", selection: $mode, options: SelectionMode.allCases,
                       title: { $0.rawValue.capitalized }, help: "Combine the path with the current selection", width: 118)
            HStack(spacing: Theme.space2) {
                Button("Cancel", action: dismiss)
                    .keyboardShortcut(.cancelAction)
                Button("OK") {
                    session.makeSelection(fromPath: path.id, feather: feather, antiAlias: antiAlias, mode: mode)
                    dismiss()
                    CanvasFocus.restore()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(Theme.space3)
    }
}
