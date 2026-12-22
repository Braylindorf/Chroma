// The options bar under the title bar: the active tool's settings, bound to `session.options` (tool families
// own the option structs; this view only edits their fields).
import AppKit
import ChromaCore
import ChromaTools
import SwiftUI

struct OptionsBar: View {
    @Environment(AppModel.self) private var app
    @Environment(EditorSession.self) private var session

    var body: some View {
        let tool = app.activeToolID
        HStack(spacing: Theme.space3) {
            Label(tool.displayName, systemImage: tool.symbol)
                .labelStyle(.iconOnly)
                .font(.system(size: 14))
                .foregroundStyle(Theme.muted)
                .frame(width: OptionMetrics.height)
                .help(tool.displayName)
            OptionDivider()
            ScrollView(.horizontal) {
                HStack(spacing: Theme.space3) { controls(for: tool) }
                    .padding(.vertical, Theme.space1)
            }
            .scrollIndicators(.never)
        }
        .padding(.horizontal, Theme.space3)
        .frame(height: OptionMetrics.barHeight)
        .background(Theme.surface)
        // The Type tool's controls here change the text being edited, so pressing them keeps editing open.
        .keepsTextEditing()
    }

    private var cmykMaskSamplingReason: String? {
        session.menuFacts.colorMode == .cmyk && session.paintTarget == .mask ? "Samples the selected layer mask." : nil
    }

    @ViewBuilder
    private func controls(for tool: ToolID) -> some View {
        switch tool {
        case .brush:
            BrushControls(kp: \.paint.brush, showsAirbrush: true)
        case .pencil:
            BrushControls(kp: \.paint.pencil, showsHardness: false)
        case .eraser:
            OptionMenu(label: "Mode", selection: bind(\.paint.eraserMode), options: EraserMode.allCases,
                       title: { $0.rawValue.capitalized }, help: "Erase with a soft brush, a hard pencil or a square block", width: 80)
            BrushControls(kp: \.paint.eraser, showsHardness: EditorSession.hardnessKeyPath(for: tool, options: session.options) != nil,
                          showsBlend: false)
        case .cloneStamp:
            BrushControls(kp: \.paint.cloneStamp)
            OptionToggle(title: "Aligned", isOn: bind(\.paint.cloneAligned), help: "Keep the source offset between strokes")
            OptionToggle(title: "Sample All Layers", isOn: bind(\.paint.cloneSampleAllLayers), help: "Copy from the merged image instead of the active layer")
        case .spotHealing:
            BrushControls(kp: \.paint.healing, showsOpacity: false, showsBlend: false)
            OptionToggle(title: "Sample All Layers", isOn: bind(\.paint.healingSampleAllLayers), help: "Heal from the merged image")
        case .blur, .sharpen, .smudge:
            BrushControls(kp: \.paint.retouch, showsOpacity: false, showsFlow: false, showsBlend: false)
            ScrubField(label: "Strength", value: bind(\.paint.retouchStrength), range: 0...1, scale: 100, unit: "%", help: "How strongly each stroke applies")
            OptionToggle(title: "Sample All Layers", isOn: bind(\.paint.retouchSampleAllLayers), help: "Use the merged image as the source")
            if tool == .smudge {
                OptionToggle(title: "Finger Painting", isOn: bind(\.paint.smudgeFingerPainting), help: "Start each stroke with the foreground color")
            }
        case .dodge, .burn:
            BrushControls(kp: \.paint.toning, showsOpacity: false, showsFlow: false, showsBlend: false)
            OptionMenu(label: "Range", selection: bind(\.paint.toneRange), options: ToneRange.allCases,
                       title: { $0.rawValue.capitalized }, help: "Tones the stroke affects", width: 100)
            ScrubField(label: "Exposure", value: bind(\.paint.toningExposure), range: 0...1, scale: 100, unit: "%", help: "Strength of each stroke")
        case .sponge:
            BrushControls(kp: \.paint.toning, showsOpacity: false, showsFlow: false, showsBlend: false)
            OptionMenu(label: "Mode", selection: bind(\.paint.spongeMode), options: SpongeMode.allCases,
                       title: { $0.rawValue.capitalized }, help: "Add or remove saturation", width: 100)
            ScrubField(label: "Flow", value: bind(\.paint.toningExposure), range: 0...1, scale: 100, unit: "%", help: "Strength of each stroke")
        case .paintBucket:
            let reason = session.isPaintingInkPlates ? "Paint Bucket supports only Normal blend mode on CMYK plates." : nil
            BlendMenu(selection: reason == nil ? bind(\.paint.fillBlendMode) : .constant(.normal), disabledReason: reason)
            ScrubField(label: "Opacity", value: bind(\.paint.fillOpacity), range: 0...1, scale: 100, unit: "%", help: "Fill opacity")
            ScrubField(label: "Tolerance", value: bind(\.paint.fillTolerance), range: 0...255, help: "How different a color can be and still fill (0–255)")
            OptionToggle(title: "Anti-alias", isOn: bind(\.paint.fillAntiAlias), help: "Smooth the fill's edge")
            OptionToggle(title: "Contiguous", isOn: bind(\.paint.fillContiguous), help: "Fill only connected pixels")
            let samplingReason = cmykMaskSamplingReason
            OptionToggle(title: "All Layers",
                         isOn: samplingReason == nil ? bind(\.paint.fillSampleAllLayers) : .constant(false),
                         help: samplingReason ?? "Match colors in the merged image")
                .disabled(because: samplingReason)
        case .gradient:
            GradientControls()
        case .eyedropper:
            SampleSizeMenu()
            SampleAllLayersToggle(disabledReason: cmykMaskSamplingReason)
        case .rectangularMarquee, .ellipticalMarquee:
            SelectionModeControl()
            ScrubField(label: "Feather", value: bind(\.selection.feather), range: 0...1000, unit: "px", precision: 1, help: "Soften the new selection's edge")
            OptionToggle(title: "Anti-alias", isOn: bind(\.selection.antiAlias), help: "Smooth the selection's edge")
            OptionMenu(label: "Style", selection: bind(\.selection.marqueeStyle), options: MarqueeStyle.allCases,
                       title: { switch $0 { case .normal: "Normal"; case .fixedRatio: "Fixed Ratio"; case .fixedSize: "Fixed Size" } },
                       help: "Constrain the marquee's shape", width: 100)
            if Self.marqueeStyle(for: session) != .normal {
                let unit = Self.marqueeStyle(for: session) == .fixedSize ? "px" : ""
                ScrubField(label: "W", value: bind(\.selection.fixedWidth), range: 0.001...30000, unit: unit, precision: unit.isEmpty ? 2 : 0, help: "Width")
                ScrubField(label: "H", value: bind(\.selection.fixedHeight), range: 0.001...30000, unit: unit, precision: unit.isEmpty ? 2 : 0, help: "Height")
            }
            SelectAndMaskButton()
        case .lasso, .polygonalLasso:
            SelectionModeControl()
            ScrubField(label: "Feather", value: bind(\.selection.feather), range: 0...1000, unit: "px", precision: 1, help: "Soften the new selection's edge")
            OptionToggle(title: "Anti-alias", isOn: bind(\.selection.antiAlias), help: "Smooth the selection's edge")
            SelectAndMaskButton()
        case .magicWand:
            SelectionModeControl()
            ScrubField(label: "Tolerance", value: bind(\.selection.wandTolerance), range: 0...255, help: "How different a color can be and still be selected (0–255)")
            OptionToggle(title: "Anti-alias", isOn: bind(\.selection.antiAlias), help: "Smooth the selection's edge")
            OptionToggle(title: "Contiguous", isOn: bind(\.selection.wandContiguous), help: "Select only connected pixels")
            OptionToggle(title: "Sample All Layers", isOn: bind(\.selection.wandSampleAllLayers), help: "Match colors in the merged image")
            SelectAndMaskButton()
        case .quickSelection:
            SelectionModeControl()
            ScrubField(label: "Size", value: bind(\.selection.quickSelectionDiameter), range: SelectionOptions.quickSelectionDiameters,
                       unit: "px", help: "Brush diameter ([ and ] change it)")
            OptionToggle(title: "Sample All Layers", isOn: bind(\.selection.quickSelectionSampleAllLayers), help: "Find edges in the merged image")
            SelectAndMaskButton()
        case .move:
            MoveControls()
        case .crop:
            CropControls()
        case .text:
            TypeControls()
        case .rectangle, .ellipse, .polygon, .line:
            ShapeControls(tool: tool)
        case .rotateView:
            RotateViewControls()
            OptionDivider()
            ViewButtons()
        case .hand, .zoom:
            ViewButtons()
        // Newer tools keep their controls in one file per family (`OptionsBar+*.swift`).
        case .singleRowMarquee, .singleColumnMarquee, .selectionBrush, .magneticLasso, .objectSelection, .perspectiveCrop:
            SelectionFamilyControls(tool: tool)
        case .healingBrush, .redEye, .colorReplacement, .mixerBrush, .patternStamp, .backgroundEraser, .magicEraser:
            PaintFamilyControls(tool: tool)
        case .remove, .patch, .contentAwareMove:
            ContentAwareFamilyControls(tool: tool)
        case .colorSampler, .ruler, .slice, .sliceSelect:
            AnnotationFamilyControls(tool: tool)
        case .pen, .freeformPen, .curvaturePen, .addAnchorPoint, .deleteAnchorPoint, .convertPoint,
             .pathSelection, .directSelection:
            PathFamilyControls(tool: tool)
        case .artboard:
            ArtboardControls()
        }
    }

    static func marqueeStyle(for session: EditorSession) -> MarqueeStyle { session.options.selection.marqueeStyle }

    private func bind<T>(_ kp: WritableKeyPath<ToolOptions, T>) -> Binding<T> {
        let session = session
        return Binding(get: { session.options[keyPath: kp] }, set: { session.options[keyPath: kp] = $0 })
    }
}

// MARK: - Families

private extension EditorSession {
    var isPaintingInkPlates: Bool { menuFacts.colorMode == .cmyk && paintTarget == .pixels }
}

struct BrushControls: View {
    let kp: WritableKeyPath<ToolOptions, BrushSettings>
    var showsHardness = true
    var showsOpacity = true
    var showsFlow = true
    var showsBlend = true
    var showsAirbrush = false
    @Environment(EditorSession.self) private var session

    private func b<T>(_ field: WritableKeyPath<BrushSettings, T>) -> Binding<T> {
        let session = session, kp = kp
        return Binding(get: { session.options[keyPath: kp][keyPath: field] },
                       set: { session.options[keyPath: kp][keyPath: field] = $0 })
    }

    var body: some View {
        BrushTipButton(kp: kp, showsHardness: showsHardness)
        ScrubField(label: "Size", value: b(\.diameter), range: 1...5000, unit: "px", help: "Brush diameter ([ and ] change it)")
        if showsHardness {
            ScrubField(label: "Hardness", value: b(\.hardness), range: 0...1, scale: 100, unit: "%", help: "Edge softness (⇧[ and ⇧] change it)")
        }
        if showsBlend {
            let reason = session.isPaintingInkPlates ? "Brush strokes support only Normal blend mode on CMYK plates." : nil
            BlendMenu(selection: reason == nil ? b(\.blendMode) : .constant(.normal), disabledReason: reason)
        }
        if showsOpacity {
            ScrubField(label: "Opacity", value: b(\.opacity), range: 0.01...1, scale: 100, unit: "%", help: "Stroke opacity (number keys set it: 1 = 10%, 0 = 100%)")
            OptionIconToggle(symbol: "hand.point.up.braille", title: "Pressure for opacity", isOn: b(\.pressureControlsOpacity),
                             help: "Pen pressure controls opacity")
        }
        if showsFlow {
            ScrubField(label: "Flow", value: b(\.flow), range: 0.01...1, scale: 100, unit: "%",
                       help: showsOpacity ? "Paint per dab (⇧ + number keys set it)" : "Paint per dab (number keys set it: 1 = 10%, 0 = 100%)")
        }
        if showsAirbrush {
            let reason = session.isPaintingInkPlates ? "Airbrush is unavailable on CMYK plates." : nil
            OptionIconToggle(symbol: "aqi.low", title: "Airbrush", isOn: reason == nil ? b(\.airbrush) : .constant(false),
                             help: reason ?? "Keep painting while the pointer rests")
                .disabled(because: reason)
        }
        ScrubField(label: "Smoothing", value: b(\.smoothing), range: 0...1, scale: 100, unit: "%", help: "Steadies the stroke by trailing the pointer")
        OptionIconToggle(symbol: "circle.circle", title: "Pressure for size", isOn: b(\.pressureControlsSize),
                         help: "Pen pressure controls size")
    }
}

/// Opens Select and Mask (⌥⌘R).
struct SelectAndMaskButton: View {
    @Environment(EditorSession.self) private var session
    var body: some View {
        let reason = session.snapshot.selection == nil ? "Make a selection first." : nil
        OptionDivider()
        Button("Select and Mask…") { session.activeDialog = .selectAndMask }
            .buttonStyle(OptionButtonStyle())
            .disabled(because: reason)
            .help(reason ?? "Refine the selection's edge and choose where it goes (⌥⌘R)")
    }
}

struct BlendMenu: View {
    @Binding var selection: ChromaCore.BlendMode
    var disabledReason: String? = nil
    var body: some View {
        OptionMenu(label: "Mode", selection: $selection, options: ChromaCore.BlendMode.menuSections.flatMap { $0 },
                   title: \.displayName, sections: ChromaCore.BlendMode.menuSections,
                   help: disabledReason ?? "How paint blends with the pixels below", width: 120)
            .disabled(because: disabledReason)
    }
}

/// New, Add, Subtract and Intersect for `setting`: the mode the selection tools share, or a tool's own.
struct SelectionModeControl: View {
    var setting: WritableKeyPath<ToolOptions, SelectionMode> = \.selection.mode
    /// The keys that add, as the Add button names them.
    var addKeys = "⇧"
    @Environment(EditorSession.self) private var session
    static func mode(for session: EditorSession,
                     setting: WritableKeyPath<ToolOptions, SelectionMode> = \.selection.mode) -> Binding<SelectionMode> {
        Binding(get: { session.options[keyPath: setting] }, set: { session.options[keyPath: setting] = $0 })
    }
    var body: some View {
        OptionSegments(selection: Self.mode(for: session, setting: setting),
                       options: SelectionMode.allCases,
                       symbol: { m in
                           switch m {
                           case .replace: "square"
                           case .add: "plus.square"
                           case .subtract: "minus.square"
                           case .intersect: "square.on.square.intersection.dashed"
                           }
                       },
                       title: { m in
                           switch m {
                           case .replace: "New selection"
                           case .add: "Add to selection (hold \(addKeys))"
                           case .subtract: "Subtract from selection (hold ⌥)"
                           case .intersect: "Intersect with selection (hold ⇧⌥)"
                           }
                       },
                       help: "Selection mode")
    }
}

private struct GradientControls: View {
    @Environment(EditorSession.self) private var session
    @Environment(AppModel.self) private var app
    private func bind<T>(_ kp: WritableKeyPath<ToolOptions, T>) -> Binding<T> {
        let session = session
        return Binding(get: { session.options[keyPath: kp] }, set: { session.options[keyPath: kp] = $0 })
    }
    var body: some View {
        let activeGradient = GradientPresetStore.currentToolGradient(for: app)
        GradientPreview(gradient: activeGradient)
            .environment(\.documentColors, session.layerRows.document.profile.interface)
            .frame(width: 48, height: OptionMetrics.height - 6)
            .help("Active gradient: \(activeGradient.name)")
        OptionMenu(label: "Gradient colors", showsLabel: false, selection: bind(\.paint.gradientPreset), options: GradientPreset.allCases,
                   title: { p in
                       switch p {
                       case .foregroundToBackground: "Foreground to Background"
                       case .foregroundToTransparent: "Foreground to Transparent"
                       case .blackToWhite: "Black, White"
                       case .custom: session.options.paint.customGradient.name
                       }
                   }, help: "Gradient colors", width: 180)
        OptionSegments(selection: bind(\.paint.gradientStyle), options: GradientStyle.allCases,
                       symbol: { s in
                           switch s {
                           case .linear: "square.bottomhalf.filled"
                           case .radial: "circle.circle"
                           case .angle: "circle.dashed"
                           case .reflected: "square.split.1x2"
                           case .diamond: "diamond"
                           }
                       },
                       title: { $0.displayName + " gradient" }, help: "Gradient style")
        BlendMenu(selection: bind(\.paint.gradientBlendMode))
        ScrubField(label: "Opacity", value: bind(\.paint.gradientOpacity), range: 0.01...1, scale: 100, unit: "%", help: "Gradient opacity")
        OptionToggle(title: "Reverse", isOn: bind(\.paint.gradientReverse), help: "Swap the gradient's ends")
        OptionToggle(title: "Dither", isOn: bind(\.paint.gradientDither), help: "Add fine noise to prevent banding")
    }
}

struct CropRatioMenu: View {
    @Binding var selection: CropRatio
    private static let options: [CropRatio] = [.free, .original, .square, .ratio(4, 3), .ratio(3, 2), .ratio(16, 9), .ratio(5, 4), .ratio(3, 4), .ratio(2, 3), .ratio(9, 16)]
    var body: some View {
        OptionMenu(label: "Ratio", selection: $selection, options: Self.options,
                   title: { r in
                       switch r {
                       case .free: "Free"
                       case .original: "Original Ratio"
                       case .square: "1 : 1 (Square)"
                       case .ratio(let w, let h): "\(w.formatted()) : \(h.formatted())"
                       }
                   }, help: "Constrain the crop box", width: 130)
    }
}

private struct TypeControls: View {
    @Environment(AppModel.self) private var app
    @Environment(EditorSession.self) private var session

    private func bind<T>(_ kp: WritableKeyPath<ToolOptions, T>) -> Binding<T> {
        let session = session
        return Binding(get: { session.options[keyPath: kp] }, set: { session.options[keyPath: kp] = $0 })
    }

    var body: some View {
        let name = session.options.vector.fontName
        let family = NSFont(name: name, size: Theme.NS.textBody.pointSize)?.familyName ?? name
        let members = NSFontManager.shared.availableMembers(ofFontFamily: family) ?? []
        let styles: [(ps: String, style: String)] = members.compactMap { m in
            guard m.count >= 2, let ps = m[0] as? String, let st = m[1] as? String else { return nil }
            return (ps, st)
        }
        FontFamilyPicker(fontName: bind(\.vector.fontName), width: 160)
            .controlSize(.small)
        OptionMenu(label: "", selection: bind(\.vector.fontName), options: styles.map(\.ps),
                   title: { ps in styles.first { $0.ps == ps }?.style ?? ps }, help: "Font style", width: 110)
        TypeSizeControls()
        OptionSegments(selection: bind(\.vector.textAlignment), options: TextAlignment.allCases,
                       symbol: { a in
                           switch a {
                           case .left: "text.alignleft"
                           case .center: "text.aligncenter"
                           case .right: "text.alignright"
                           case .justified: "text.justify"
                           }
                       },
                       title: { $0.rawValue.capitalized + " align" }, help: "Paragraph alignment")
        OptionToggle(title: "Anti-alias", isOn: bind(\.vector.textAntialiased), help: "Smooth type edges")
        ColorChipButton(color: app.foregroundColor, colors: session.layerRows.document.profile.interface,
                        label: "Text color") { session.activeDialog = .colorPicker(.foreground) }
            .help("Text color (the foreground color)")
        OptionDivider()
        ConvertTextButton()
    }
}

/// Type size for new text, in document pixels, with an Auto mode sized to the canvas (see `TypeSizing`).
private struct TypeSizeControls: View {
    @Environment(EditorSession.self) private var session

    var body: some View {
        let session = session
        // Document size and resolution only (not the whole document), so commits don't re-render it.
        let doc = session.layerRows.document
        let options = session.options.vector
        let automatic = TypeSizing.automaticSize(for: doc.size)
        let size = TypeSizing.newTextSize(options, canvas: doc.size)
        let points = TypeSizing.points(fromPixels: size, resolution: doc.resolution)
        let ppi = NumberText.format(doc.resolution, precision: 0)
        ScrubField(label: "Size", value: Binding(get: { size }, set: { session.options.vector.fontSize = $0 }),
                   range: 1...2000, unit: "px", precision: 0,
                   help: "Size of new type in document pixels (\(points.formatted(.number.precision(.fractionLength(0...1)))) pt at \(ppi) ppi)")
        OptionToggle(title: "Auto", isOn: Binding(get: { session.options.vector.autoFontSize }, set: { on in
            // Turning Auto off keeps the size it was showing.
            if on { session.options.vector.autoFontSize = true } else { session.options.vector.fontSize = automatic }
        }), help: "Size new type to the canvas: about 1/24 of its shorter side, \(Int(automatic)) px here. Typing a size turns this off.")
    }
}

/// Type ▸ Convert to Paragraph / Point Text, for the text layer being edited or the active one.
private struct ConvertTextButton: View {
    @Environment(EditorSession.self) private var session

    var body: some View {
        let target = session.convertibleTextLayer
        let reason = session.convertTextUnavailableReason
        let toPoint = target?.isParagraph == true
        Button { session.toggleParagraphText() } label: {
            // Both titles share one cell so the button keeps its width when the title changes.
            ZStack {
                Text("Convert to Paragraph Text").opacity(toPoint ? 0 : 1)
                Text("Convert to Point Text").opacity(toPoint ? 1 : 0)
            }
        }
        .buttonStyle(OptionButtonStyle())
        .disabled(reason != nil)
        .help(reason ?? (toPoint ? "Turn the box's line wraps into line breaks and remove the box"
                                 : "Put the text in a box that wraps lines; drag its handles to resize it"))
        .accessibilityLabel(toPoint ? "Convert to Point Text" : "Convert to Paragraph Text")
    }
}

private struct ShapeControls: View {
    let tool: ToolID
    @Environment(EditorSession.self) private var session

    private func bind<T>(_ kp: WritableKeyPath<ToolOptions, T>) -> Binding<T> {
        let session = session
        return Binding(get: { session.options[keyPath: kp] }, set: { session.options[keyPath: kp] = $0 })
    }

    var body: some View {
        ShapePaintControls(isLine: tool == .line)
        OptionDivider()
        switch tool {
        case .rectangle:
            ScrubField(label: "Radius", value: bind(\.vector.cornerRadius), range: 0...5000, unit: "px", help: "Corner radius")
        case .polygon:
            IntScrubField(label: "Sides", value: bind(\.vector.polygonSides), range: 3...100, help: "Number of sides")
            ScrubField(label: "Star", value: bind(\.vector.starInset), range: 0...1, scale: 100, unit: "%", help: "Indent sides to make a star (0% = polygon)")
        case .line:
            ScrubField(label: "Weight", value: bind(\.vector.lineWeight), range: 0.5...1000, unit: "px", precision: 1, help: "Line thickness")
            OptionToggle(title: "Arrow at start", isOn: bind(\.vector.arrowStart), help: "Put an arrowhead where the line starts")
            OptionToggle(title: "Arrow at end", isOn: bind(\.vector.arrowEnd), help: "Put an arrowhead where the line ends")
        default:
            EmptyView()
        }
        OptionToggle(title: "Smooth edges", isOn: bind(\.vector.shapeAntialiased), help: "Soften the shape's edges (off gives hard pixels)")
    }
}

/// Fill, stroke, stroke width and alignment for new shapes (the shape tools, and the Pen tools drawing shapes).
struct ShapePaintControls: View {
    var isLine = false
    var strokeWidthLabel = "Width"
    @Environment(EditorSession.self) private var session
    @Environment(AppModel.self) private var app

    private func bind<T>(_ kp: WritableKeyPath<ToolOptions, T>) -> Binding<T> {
        let session = session
        return Binding(get: { session.options[keyPath: kp] }, set: { session.options[keyPath: kp] = $0 })
    }

    var body: some View {
        let app = app
        let session = session
        // Paint colors like the foreground: numbers in the working profile (sRGB colors that become gray codes in
        // Grayscale), picked and shown through the document's profile.
        let colors = session.layerRows.document.profile.interface
        // A line is one stroke: Weight wide, in the stroke color with Stroke on and the fill color with it off.
        let strokeOn = session.options.vector.strokeEnabled
        if !isLine { OptionToggle(title: "Fill", isOn: bind(\.vector.fillEnabled), help: "Fill the shape") }
        ColorWell(label: isLine ? "Line color" : "Fill color", color: Binding(
            get: { session.options.vector.fillColor ?? app.foregroundColor },
            set: { session.options.vector.fillColor = $0 }), showsAlpha: true)
            .environment(\.documentColors, colors)
            .disabled(because: isLine ? (strokeOn ? "The line uses the stroke color. Turn off Stroke to use this one." : nil)
                      : session.options.vector.fillEnabled ? nil : "Turn on Fill to choose its color")
        OptionDivider()
        OptionToggle(title: "Stroke", isOn: bind(\.vector.strokeEnabled),
                     help: isLine ? "Draw the line in the stroke color" : "Outline the shape")
        ColorWell(label: "Stroke color", color: bind(\.vector.strokeColor), showsAlpha: true)
            .environment(\.documentColors, colors)
            .disabled(because: strokeOn ? nil : "Turn on Stroke to choose its color")
        if !isLine {
            ScrubField(label: strokeWidthLabel, value: bind(\.vector.strokeWidth), range: 0...1000, unit: "px", precision: 1,
                       help: strokeOn ? "Stroke width" : "Turn on Stroke to set its width")
                .disabled(!strokeOn)
            OptionMenu(label: "Stroke alignment", showsLabel: false, selection: bind(\.vector.strokeAlignment), options: StrokeAlignment.allCases,
                       title: { $0.rawValue.capitalized }, help: strokeOn ? "Where the stroke sits on the outline" : "Turn on Stroke to align it", width: 80)
                .disabled(!strokeOn)
        }
    }
}

private struct RotateViewControls: View {
    @Environment(EditorSession.self) private var session

    var body: some View {
        ScrubField(label: "Angle",
                   value: Binding(get: { session.viewRotationDegrees }, set: { session.setViewRotation($0) }),
                   range: -180...180, unit: "°", precision: 1, help: "View angle in degrees. Drag the label to adjust.",
                   fieldWidth: OptionMetrics.fieldWidth + Theme.space3)
    }
}

private struct ViewButtons: View {
    @Environment(EditorSession.self) private var session
    var body: some View {
        Button("100%") { session.actualPixels() }.buttonStyle(OptionButtonStyle()).help("Zoom to actual pixels (⌘1)")
        Button("Fit Screen") { session.fitOnScreen() }.buttonStyle(OptionButtonStyle()).help("Fit the whole image in the window (⌘0)")
        Button("Reset Rotation") { session.resetViewRotation() }
            .buttonStyle(OptionButtonStyle())
            .help("Straighten the view (⌥⌘Esc)")
            .disabled(because: session.resetViewRotationReason)
    }
}

// MARK: - Color helpers

/// A square swatch that opens a color picker.
struct ColorChipButton: View {
    let color: RGBA
    /// How `color` is shown: as the canvas of the document it belongs to shows it.
    var colors: InterfaceColors = .sRGB
    let label: String
    var size: CGFloat = OptionMetrics.height - 4
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            RoundedRectangle(cornerRadius: Theme.radiusSmall)
                .fill(colors.preview(color))
                .overlay(RoundedRectangle(cornerRadius: Theme.radiusSmall).strokeBorder(Theme.lineStrong, lineWidth: 1))
                .frame(width: size, height: size)
        }
        .buttonStyle(ChromaIconButtonStyle(size: size + 4))
        .accessibilityLabel(label)
        .accessibilityValue("#" + color.hex)
    }
}
