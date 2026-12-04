// Properties panel: context-sensitive editor for the active layer (or the document).
import AppKit
import ChromaCore
import ChromaTools
import SwiftUI

public struct PropertiesPanel: View {
    @Environment(EditorSession.self) private var session
    @Environment(AppModel.self) private var app
    public init() {}

    public var body: some View {
        // AppKit (`PropertiesPanelAppKit.swift`): it follows the row model itself, so this body observes nothing.
        PropertiesPanelHost(session: session, app: app)
    }
}

/// The SwiftUI editors for layers whose properties are editable (shown by `KindEditor` inside the AppKit panel).
enum PropertiesEditors {
    @MainActor @ViewBuilder static func content(for layer: Layer) -> some View {
        switch layer.content {
        case .adjustment(let a):
            AdjustmentLayerProperties(layer: layer, adjustment: a).id(layer.id)
        case .text(let t, _):
            TextProperties(layerID: layer.id, text: t, boxLockReason: EditorSession.shapeLockReason(layer)).disabled(because: EditorSession.contentLockReason(layer))
        case .shape(let s, _):
            ShapeProperties(layerID: layer.id, shape: s, lockReason: EditorSession.shapeLockReason(layer))
                .disabled(because: EditorSession.contentLockReason(layer))
        case .solidColor(let c):
            SolidColorProperties(layerID: layer.id, color: c).disabled(because: EditorSession.contentLockReason(layer))
        case .gradientFill(let f):
            GradientFillProperties(layerID: layer.id, fill: f).disabled(because: EditorSession.contentLockReason(layer))
        case .group(let g):
            if let board = g.artboard {
                ArtboardProperties(layerID: layer.id, board: board, lockReason: EditorSession.artboardLockReason(layer))
            }
        case .patternFill(let f):
            PatternFillProperties(layerID: layer.id, fill: f).disabled(because: EditorSession.contentLockReason(layer))
        case .pixels, .inks:
            EmptyView()
        }
    }
}

// MARK: - Adjustment layer

private struct AdjustmentLayerProperties: View {
    var layer: Layer
    var adjustment: Adjustment
    @State private var source: AdjustmentSource
    @Environment(EditorSession.self) private var session

    init(layer: Layer, adjustment: Adjustment) {
        self.layer = layer
        self.adjustment = adjustment
        _source = State(initialValue: AdjustmentSource(.below(layer.id)))
    }

    var body: some View {
        PanelSection {
            HStack {
                Text(adjustment.kind.displayName)
                    .font(Theme.textHeading)
                    .foregroundStyle(Theme.fg)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: Theme.space2)
                AdjustmentClipButton(layerID: layer.id, session: session)
            }
            Drafting(source: adjustment) { v, commit in
                session.updateAdjustment(layer.id, v, commit: commit)
            } content: { b, commit in
                AdjustmentEditor(adjustment: b, source: source, onCommit: commit)
            }
            .disabled(because: EditorSession.contentLockReason(layer))
        }
        .task(id: adjustment.kind.showsHistogram ? CompositeRevision(session) : nil) {
            if adjustment.kind.showsHistogram { source.refresh(session) }
        }
    }
}

private struct AdjustmentClipButton: View {
    let layerID: LayerID
    let session: EditorSession

    var body: some View {
        let facts = session.menuFacts
        let clipped = facts.isClippingMask && facts.clippingMaskReason == nil
        let effect = clipped ? "Clipped to the layer below." : "Affects all layers below."
        Button {
            session.toggleClippingMask(layerID)
        } label: {
            Image(systemName: "arrow.turn.left.down")
        }
        .buttonStyle(ChromaIconButtonStyle(isSelected: clipped))
        .disabled(facts.clippingMaskReason != nil)
        .help(facts.clippingMaskReason ?? effect)
        .accessibilityLabel("Clip to layer below")
        .accessibilityValue(effect)
    }
}

// MARK: - Text layer

private struct TextProperties: View {
    var layerID: LayerID
    var text: TextContent
    /// Why a paragraph's box can't be resized (nil: it can).
    var boxLockReason: String?
    @Environment(EditorSession.self) private var session

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.space4) {
            if let edited = EditedTypeStyle.shared.style(of: layerID, in: session) {
                // Being edited on the canvas: the changes belong to that edit, character settings to its selection or caret.
                TextEditorFields(text: Binding(get: { EditedTypeStyle.shared.style(of: layerID, in: session)?.text ?? edited.text },
                                               set: { session.restyleEditedText($0) }),
                                 characters: edited.characters, boxLockReason: boxLockReason,
                                 target: { session.editedTypeTarget },
                                 setCharacters: { session.restyleEditedCharacter($0, of: $1) },
                                 onCommit: { session.finishRestylingEditedText() })
                    .onSubmit { session.focusEditedText() }
            } else {
                Drafting(source: text, begin: { before, edited in
                    guard case .text(let now, _)? = session.settleBeforeEditing(layerID) else { return nil }
                    return (now, edited.carried(from: before, onto: now))
                }) { v, commit in
                    session.updateText(layerID, v, commit: commit ? "Edit Type" : nil)
                } content: { b, commit in
                    TextEditorFields(text: b, characters: b.wrappedValue.characterSettings, boxLockReason: boxLockReason,
                                     setCharacters: { change, _ in b.wrappedValue = b.wrappedValue.settingCharacterStyle(change) },
                                     onCommit: commit)
                }
            }
        }
        .keepsTextEditing()
        .id(layerID)
    }
}

private struct TextEditorFields: View {
    @Binding var text: TextContent
    var characters: CharacterSettings
    var boxLockReason: String?
    /// The letters `characters` are of, while type is edited on the canvas.
    var target: () -> EditedTypeTarget? = { nil }
    /// Changes the letters, or with a target only while it is the current one.
    var setCharacters: (TextRunStyle, EditedTypeTarget?) -> Void
    var onCommit: () -> Void

    private func set<V>(_ attribute: WritableKeyPath<TextRunStyle, V?>, _ value: V, of target: EditedTypeTarget? = nil, commit: Bool = false) {
        var change = TextRunStyle()
        change[keyPath: attribute] = value
        setCharacters(change, target)
        if commit { onCommit() }
    }

    private func number(_ label: String, _ attribute: WritableKeyPath<TextRunStyle, Double?>, _ range: ClosedRange<Double>, precision: Int = 0,
                        unit: String, slider: SliderScale? = nil, help: String) -> CharacterNumberRow {
        CharacterNumberRow(label: label, value: characters.shared[keyPath: attribute], first: characters.first[keyPath: attribute] ?? 0,
                           range: range, precision: precision, unit: unit,
                           perPoint: slider == nil ? 1 : (range.upperBound - range.lowerBound) / 300, slider: slider, help: help,
                           set: { set(attribute, $0) }, onCommit: onCommit)
    }

    private func percent(_ label: String, _ attribute: WritableKeyPath<TextRunStyle, Double?>, help: String) -> CharacterNumberRow {
        let range = TextRunStyle.scaleRange
        return CharacterNumberRow(label: label, value: characters.shared[keyPath: attribute].map { $0 * 100 },
                                  first: (characters.first[keyPath: attribute] ?? 1) * 100, range: range.lowerBound * 100...range.upperBound * 100,
                                  precision: 1, unit: "%", perPoint: 1, help: help, set: { set(attribute, $0 / 100) }, onCommit: onCommit)
    }

    /// A number of the paragraph's, which is never mixed.
    private func length(_ label: String, _ value: Double, _ range: ClosedRange<Double>, help: String, set: @escaping (Double) -> Void) -> CharacterNumberRow {
        CharacterNumberRow(label: label, value: value, first: value, range: range, precision: 1, unit: "px", perPoint: 1, help: help,
                           set: set, onCommit: onCommit)
    }

    private func toggle(_ label: String, _ attribute: WritableKeyPath<TextRunStyle, Bool?>, help: String) -> CharacterToggle {
        CharacterToggle(label: label, isOn: characters.shared[keyPath: attribute], help: help) { set(attribute, $0, commit: true) }
    }

    var body: some View {
        let isMixedFont = characters.shared.fontName == nil
        // No font has this name, so the menus show it as it is.
        let fontName = characters.shared.fontName ?? "Mixed"
        let font = Binding(get: { fontName }, set: { set(\.fontName, $0, commit: true) })
        let family = NSFont(name: fontName, size: Theme.NS.textBody.pointSize)?.familyName ?? fontName
        let members = (NSFontManager.shared.availableMembers(ofFontFamily: family) ?? [])
            .compactMap { m -> (ps: String, style: String)? in
                guard let ps = m.first as? String, let style = m[safe: 1] as? String else { return nil }
                return (ps, style)
            }
        PanelSection(title: "Character") {
            LabeledContent {
                FontFamilyPicker(fontName: font)
            } label: {
                Text("Font").font(Theme.textLabel).foregroundStyle(Theme.muted)
            }
            ChromaMenuPicker(label: "Style", selection: font) {
                ForEach(members, id: \.ps) { Text($0.style).tag($0.ps) }
                if !members.contains(where: { $0.ps == fontName }) { Text(fontName).tag(fontName) }
            }
            .help("Font style")
            .disabled(because: isMixedFont ? "The type has more than one font. Choose a font first." : nil)
            number("Size", \.fontSize, 1...1296, precision: 1, unit: "px", slider: .power(2.5), help: "Size in document pixels")
            CharacterColorRow(color: characters.shared.color, first: characters.first.color ?? .black, target: target,
                              set: { set(\.color, $0, of: $1) }, onCommit: onCommit)
            number("Tracking", \.tracking, -1000...10000, unit: "‰", slider: .linear, help: "Space between letters, in thousandths of the size")
            number("Baseline", \.baselineShift, -1296...1296, precision: 1, unit: "px", help: "How far letters sit above the line. Below zero lowers them.")
            percent("Horizontal scale", \.horizontalScale, help: "Width of the letters. 100% is the font's own.")
            percent("Vertical scale", \.verticalScale, help: "Height of the letters. 100% is the font's own.")
            ChromaMenuPicker(label: "Caps", selection: Binding(get: { characters.shared.caps }, set: { if let caps = $0 { set(\.caps, caps, commit: true) } })) {
                Text("None").tag(TextCaps?.some(.normal))
                Text("All caps").tag(TextCaps?.some(.all))
                Text("Small caps").tag(TextCaps?.some(.small))
                if characters.shared.caps == nil { Text("Mixed").tag(TextCaps?.none) }
            }
            .help(characters.shared.caps == nil ? "Mixed. Choose how to show them all." : "Show letters as capitals. The text keeps what you typed.")
            NumericSliderRow(label: "Line spacing", value: $text.lineSpacing, range: 0.5...4, precision: 2, unit: "×", onCommit: onCommit)
        }
        PanelSection(title: "Paragraph") {
            ChromaSegmented("Alignment", selection: Binding(get: { text.alignment }, set: { text.alignment = $0; onCommit() }),
                            options: [(TextAlign.left, "Left"), (.center, "Center"), (.right, "Right"), (.justified, "Justify")])
            length("Space before", text.spaceBefore, 0...1296, help: "Space above each paragraph, except the first") { text.spaceBefore = $0 }
            length("Space after", text.spaceAfter, 0...1296, help: "Space below each paragraph, except the last") { text.spaceAfter = $0 }
            if let box = text.boxSize {
                Group {
                    length("Box width", box.width, 1...maxDocumentSide, help: boxLockReason ?? "Width of the text box. Lines wrap to it.") { text.boxSize?.width = $0 }
                    length("Box height", box.height, 1...maxDocumentSide, help: boxLockReason ?? "Height of the text box. Lines below it are hidden.") { text.boxSize?.height = $0 }
                }
                .disabled(because: boxLockReason)
            }
            HStack(spacing: Theme.space4) {
                toggle("Underline", \.isUnderlined, help: "Draw a line under the letters")
                toggle("Strikethrough", \.isStrikethrough, help: "Draw a line through the letters")
            }
            Toggle("Smooth edges", isOn: Binding(get: { text.antialiased }, set: { text.antialiased = $0; onCommit() })).toggleStyle(.chroma)
        }
    }
}

private extension TextContent {
    /// This edit of `before`, made to `now` instead: every field it left alone has the value in `now`.
    func carried(from before: TextContent, onto now: TextContent) -> TextContent {
        var result = now
        func carry<V: Equatable>(_ field: WritableKeyPath<TextContent, V>) {
            if self[keyPath: field] != before[keyPath: field] { result[keyPath: field] = self[keyPath: field] }
        }
        func changed<V: Equatable>(_ field: KeyPath<TextContent, V>,
                                   _ attribute: KeyPath<TextRunStyle, V?>) -> V? {
            let value = self[keyPath: field]
            if value != before[keyPath: field] { return value }
            // Selecting the existing base value can still clear overrides.
            if before.runs.contains(where: { $0.style[keyPath: attribute] != nil }),
               !runs.contains(where: { $0.style[keyPath: attribute] != nil }) { return value }
            return nil
        }
        let edited = characterSettings.shared, old = before.characterSettings.shared
        /// For the attributes the layer has no stored value for.
        func shared<V: Equatable>(_ attribute: KeyPath<TextRunStyle, V?>) -> V? {
            edited[keyPath: attribute] != old[keyPath: attribute] ? edited[keyPath: attribute] : nil
        }
        result = result.settingCharacterStyle(TextRunStyle(
            fontName: changed(\.fontName, \.fontName), fontSize: changed(\.fontSize, \.fontSize),
            color: changed(\.color, \.color), tracking: changed(\.tracking, \.tracking),
            isUnderlined: changed(\.isUnderlined, \.isUnderlined),
            isStrikethrough: changed(\.isStrikethrough, \.isStrikethrough),
            baselineShift: shared(\.baselineShift), caps: shared(\.caps),
            horizontalScale: shared(\.horizontalScale), verticalScale: shared(\.verticalScale)
        ))
        carry(\.alignment); carry(\.lineSpacing); carry(\.antialiased)
        carry(\.spaceBefore); carry(\.spaceAfter)
        carry(\.origin); carry(\.boxSize); carry(\.transform)
        return result
    }
}

private extension ShapeContent {
    /// This edit of `before`, made to `now` instead: every field it left alone has the value in `now`.
    func carried(from before: ShapeContent, onto now: ShapeContent) -> ShapeContent {
        var result = now
        func carry<V: Equatable>(_ field: WritableKeyPath<ShapeContent, V>) {
            if self[keyPath: field] != before[keyPath: field] { result[keyPath: field] = self[keyPath: field] }
        }
        carry(\.kind); carry(\.rect); carry(\.fill); carry(\.stroke); carry(\.strokeWidth)
        carry(\.strokeAlignment); carry(\.transform); carry(\.antialiased)
        return result
    }
}

// MARK: - Shape layer

private struct ShapeProperties: View {
    var layerID: LayerID
    var shape: ShapeContent
    /// Why the shape can't be moved or resized (nil: it can).
    var lockReason: String?
    @Environment(EditorSession.self) private var session

    var body: some View {
        Drafting(source: shape, begin: { before, edited in
            guard case .shape(let now, _)? = session.settleBeforeEditing(layerID) else { return nil }
            return (now, edited.carried(from: before, onto: now))
        }) { v, commit in
            session.updateShape(layerID, v, commit: commit ? "Edit Shape" : nil)
        } content: { b, commit in
            ShapeEditorFields(layerID: layerID, shape: b, lockReason: lockReason, onCommit: commit)
        }
        .id(layerID)
    }
}

private struct ShapeEditorFields: View {
    var layerID: LayerID
    @Binding var shape: ShapeContent
    var lockReason: String?
    var onCommit: () -> Void

    var body: some View {
        PanelSection(title: "Appearance") {
            HStack {
                Toggle("Fill", isOn: Binding(get: { shape.fill != nil }, set: { shape.fill = $0 ? .black : nil; onCommit() })).toggleStyle(.chroma)
                Spacer()
                ColorWell(label: "Fill color", color: Binding(get: { shape.fill ?? .black }, set: { shape.fill = $0 }), showsAlpha: true, editsStoredColor: true, onCommit: onCommit)
                    .disabled(because: shape.fill == nil ? "Turn on Fill to choose its color." : nil)
            }
            HStack {
                Toggle("Stroke", isOn: Binding(get: { shape.stroke != nil }, set: {
                    shape.stroke = $0 ? .black : nil
                    if $0, shape.strokeWidth <= 0 { shape.strokeWidth = 2 }
                    onCommit()
                })).toggleStyle(.chroma)
                Spacer()
                ColorWell(label: "Stroke color", color: Binding(get: { shape.stroke ?? .black }, set: { shape.stroke = $0 }), showsAlpha: true, editsStoredColor: true, onCommit: onCommit)
                    .disabled(because: shape.stroke == nil ? "Turn on Stroke to choose its color." : nil)
            }
            Group {
                NumericSliderRow(label: "Stroke width", value: $shape.strokeWidth, range: 0...288, precision: 1, unit: "px", scale: .power(2), onCommit: onCommit)
                let openOutline = if case .cubicPath(let outline) = shape.kind {
                    !outline.usesBooleanGeometry && shape.initialPathFillBounds == nil
                        && !outline.subpaths.contains { $0.isClosed && $0.anchors.count > 1 }
                } else { false }
                ChromaSegmented("Stroke alignment",
                                selection: Binding(get: { openOutline ? .center : shape.strokeAlignment },
                                                   set: { shape.strokeAlignment = $0; onCommit() }),
                                options: [(StrokeAlignment.inside, "Inside"), (.center, "Center"), (.outside, "Outside")])
                    .help("Choose stroke alignment for closed contours")
                    .disabled(because: openOutline ? "Open contours use a centered stroke." : nil)
            }
            .disabled(because: shape.stroke == nil ? "Turn on Stroke first." : nil)
            Toggle("Smooth edges", isOn: Binding(get: { shape.antialiased }, set: { shape.antialiased = $0; onCommit() })).toggleStyle(.chroma)
        }
        PanelSection(title: "Geometry") {
            ShapeFrameFields(layerID: layerID, shape: $shape, onCommit: onCommit)
                .disabled(because: lockReason)
            switch shape.kind {
            case .rectangle(let r):
                let maxR = Double(min(abs(shape.rect.width), abs(shape.rect.height)) / 2)
                NumericSliderRow(label: "Corner radius", value: Binding(get: { r }, set: { shape.kind = .rectangle(cornerRadius: $0) }),
                                 range: 0...max(maxR, 1), precision: 1, unit: "px", onCommit: onCommit)
            case .polygon(let sides, let inset):
                NumericSliderRow(label: "Sides", int: Binding(get: { sides }, set: { shape.kind = .polygon(sides: $0, starInset: inset) }),
                                 range: 3...100, onCommit: onCommit)
                NumericSliderRow(label: "Star inset", value: Binding(get: { inset * 100 }, set: { shape.kind = .polygon(sides: sides, starInset: $0 / 100) }),
                                 range: 0...99, unit: "%", onCommit: onCommit)
            case .line(let a, let b):
                Toggle("Arrow at start", isOn: Binding(get: { a }, set: { shape.kind = .line(arrowStart: $0, arrowEnd: b); onCommit() })).toggleStyle(.chroma)
                Toggle("Arrow at end", isOn: Binding(get: { b }, set: { shape.kind = .line(arrowStart: a, arrowEnd: $0); onCommit() })).toggleStyle(.chroma)
            case .ellipse, .path, .cubicPath:
                EmptyView()
            }
        }
    }
}

/// Where the shape's outline sits and how big it is, in the ruler unit. The link is the Canvas section's.
private struct ShapeFrameFields: View {
    var layerID: LayerID
    @Binding var shape: ShapeContent
    var onCommit: () -> Void
    @Environment(EditorSession.self) private var session
    @Environment(CanvasPreferences.self) private var prefs
    /// The shape this edit started from and what the edit has made of it. Every value is worked out from the start, so
    /// the digits on the way to a number don't wear down the proportions or the corners.
    @State private var edit: (start: ShapeContent, result: ShapeContent)?

    var body: some View {
        let linked = prefs.canvasAspectLocked
        HStack(spacing: Theme.space2) {
            VStack(spacing: Theme.space1) {
                field("X", .x, name: "X", help: "Left edge of the outline, without its stroke")
                field("Y", .y, name: "Y", help: "Top edge of the outline, without its stroke")
            }
            Spacer(minLength: 0)
            VStack(spacing: Theme.space1) {
                field("W", .width, name: "width", help: "Width of the outline, without its stroke")
                field("H", .height, name: "height", help: "Height of the outline, without its stroke")
            }
            Button { prefs.canvasAspectLocked.toggle() } label: { Image(systemName: "link") }
                .buttonStyle(ChromaIconButtonStyle(isSelected: linked))
                .help(linked ? "Width and height are linked. Click to unlink." : "Link width and height")
                .accessibilityLabel("Link shape width and height")
                .accessibilityValue(linked ? "On" : "Off")
        }
    }

    private func field(_ label: String, _ edge: ShapeFrameEdge, name: String, help: String) -> some View {
        let unit = prefs.rulerUnit
        return FrameField(label: label, name: name, owner: "Shape", help: help,
                          value: Binding(get: { shown(edge, of: shape) }, set: { set(edge, to: $0) }), range: range(edge),
                          perPoint: inUnit(1, edge), precision: precision, unit: unit, step: unit.fieldStep, onCommit: finish)
    }

    // MARK: Units

    /// Lines of an odd weight run through pixel centers, so pixels show their half.
    private var precision: Int { max(prefs.rulerUnit.fieldPrecision, 1) }

    private func reference(_ edge: ShapeFrameEdge) -> Double {
        let size = session.layerRows.document.size
        return Double(edge == .x || edge == .width ? size.width : size.height)
    }
    private func inUnit(_ pixels: Double, _ edge: ShapeFrameEdge) -> Double {
        prefs.rulerUnit.fromPixels(pixels, resolution: session.layerRows.document.resolution, reference: reference(edge))
    }
    private func shown(_ edge: ShapeFrameEdge, of shape: ShapeContent) -> Double {
        let frame = shape.frame
        let pixels = switch edge {
        case .x: frame.minX
        case .y: frame.minY
        case .width: frame.width
        case .height: frame.height
        }
        return NumberText.quantize(inUnit(pixels, edge), precision: precision)
    }
    private func range(_ edge: ShapeFrameEdge) -> ClosedRange<Double> {
        if edge == .x || edge == .y {
            let limit = inUnit(maxDocumentSide, edge)
            return -limit...limit
        }
        let shortest = shape.shortestSide(edge, keepingAspect: prefs.canvasAspectLocked)
        return NumberText.quantize(inUnit(shortest, edge), precision: precision)...inUnit(ShapeContent.maxFrameSide, edge)
    }

    // MARK: Editing

    private func set(_ edge: ShapeFrameEdge, to value: Double) {
        guard value != shown(edge, of: shape) else { return }
        if edit?.result != shape {
            // A transform or a drag still open on the canvas ends first, and may have moved the shape.
            session.endPendingToolEdits()
            var start = shape
            if case .shape(let current, _)? = session.document.layer(layerID)?.content { start = current }
            edit = (start, start)
        }
        guard let start = edit?.start else { return }
        var result = start
        if value != shown(edge, of: start) {
            let pixels = prefs.rulerUnit.toPixels(value, resolution: session.layerRows.document.resolution, reference: reference(edge))
            result = start.settingFrame(edge, to: pixels, keepingAspect: prefs.canvasAspectLocked)
        }
        edit = (start, result)
        shape = result
    }

    private func finish() {
        edit = nil
        onCommit()
    }
}

/// One number of a layer's frame: a letter to drag and the field, in the ruler unit.
struct FrameField: View {
    var label: String
    /// What the letter stands for, and what it belongs to.
    var name: String
    var owner: String
    var help: String
    @Binding var value: Double
    var range: ClosedRange<Double>
    /// A pixel, in the unit.
    var perPoint: Double
    var precision: Int
    var unit: LengthUnit
    var step: Double
    var snap: ((Double) -> Double)? = nil
    var onCommit: () -> Void

    var body: some View {
        HStack(spacing: Theme.space1) {
            ScrubLabel(title: label, name: name, value: $value, range: range, perPoint: perPoint, precision: precision, onCommit: onCommit)
                .frame(width: Theme.space3, alignment: .leading)
            NumericField(value: $value, range: range, precision: precision, unit: unit.suffix, step: step, width: 74,
                         snap: snap, accessibilityName: "\(owner) \(name)", onCommit: onCommit)
                .help(help)
        }
    }
}

// MARK: - Solid color layer

private struct SolidColorProperties: View {
    var layerID: LayerID
    var color: RGBA
    @Environment(EditorSession.self) private var session
    var body: some View {
        PanelSection(title: "Color Fill") {
            Drafting(source: color) { v, commit in
                session.updateSolidColor(layerID, v, commit: commit)
            } content: { b, commit in
                StoredColorPicker(color: b) { value in
                    VStack(alignment: .leading, spacing: Theme.space2) {
                        HSBPicker(color: value, showsAlpha: false, squareHeight: 120, onCommit: commit)
                        ColorFields(color: value, onCommit: commit)
                    }
                }
            }
            .id(layerID)
        }
    }
}

// MARK: - Gradient fill layer

private struct GradientFillProperties: View {
    var layerID: LayerID
    var fill: GradientFill
    @Environment(EditorSession.self) private var session
    @Environment(AppModel.self) private var app

    private static let labelWidth: CGFloat = 44

    var body: some View {
        PanelSection(title: "Gradient Fill") {
            Drafting(source: fill) { v, commit in
                session.updateGradientFill(layerID, v, commit: commit)
            } content: { b, commit in
                VStack(alignment: .leading, spacing: Theme.space3) {
                    // The stops show the colors the document keeps, not the ones that were picked.
                    GradientEditor(gradient: Binding(get: { b.wrappedValue.gradient }, set: {
                        b.wrappedValue.gradient = $0.mappingColors(session.document.constrainColor)
                    }), editsStoredColors: true, presets: app.gradientStore.presets.map(\.gradient), onCommit: commit)
                    HStack(spacing: Theme.space3) {
                        Text("Style").font(Theme.textLabel).foregroundStyle(Theme.muted)
                            .frame(width: Self.labelWidth, alignment: .leading)
                        GradientStylePicker("Style", selection: b.style.committing(commit))
                            .help("How the colors spread from the center")
                    }
                    AngleRow(angle: b.angle.whole(shows: normalizedAngle), labelWidth: Self.labelWidth,
                             help: "The direction the gradient runs", onCommit: commit)
                    NumericSliderRow(label: "Scale", value: Binding(get: { b.wrappedValue.scale * 100 }, set: { b.wrappedValue.scale = max($0, 1) / 100 }).whole(),
                                     range: scaleRange, unit: "%", scale: .power(3), help: "The gradient's length against the layer", onCommit: commit)
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(spacing: Theme.space4) {
                            Toggle("Reverse", isOn: b.reverse.committing(commit)).help("Run the colors the other way")
                            Toggle("Dither", isOn: b.dither.committing(commit)).help("Add fine noise that hides banding")
                        }
                        Toggle("Align with layer", isOn: b.alignWithLayer.committing(commit))
                            .help("Fit the gradient to the layer's mask. Off, it fits the canvas.")
                    }
                    .toggleStyle(.chroma)
                    Button("Reset position") {
                        b.wrappedValue.offset = .zero
                        commit()
                    }
                    .buttonStyle(ChromaButtonStyle())
                    .help("Center the gradient on the layer")
                    .disabled(because: b.wrappedValue.offset == .zero ? "The gradient is centered." : nil)
                }
            }
            .id(layerID)
        }
    }

    /// 1–1000 %, and as far as the fill already goes.
    private var scaleRange: ClosedRange<Double> {
        let shown = (fill.scale * 100).rounded()
        return min(1, shown)...max(1000, shown)
    }
}

private extension Binding {
    func committing(_ commit: @escaping () -> Void) -> Binding {
        Binding(get: { wrappedValue }, set: { wrappedValue = $0; commit() })
    }
}

private extension Binding<Double> {
    /// A number the controls show whole. Entering the one they show leaves the fraction behind it alone.
    func whole(shows: @escaping (Double) -> Double = { $0 }) -> Binding<Double> {
        Binding(get: { shows(wrappedValue.rounded()) }, set: { if $0 != shows(wrappedValue.rounded()) { wrappedValue = $0 } })
    }
}

// MARK: - Pattern fill layer

private struct PatternFillProperties: View {
    var layerID: LayerID
    var fill: PatternFill
    @Environment(EditorSession.self) private var session

    private static let labelWidth: CGFloat = 44

    var body: some View {
        PanelSection(title: "Pattern Fill") {
            Drafting(source: fill, begin: { before, edited in
                // A drag on the canvas moves the fill before the panel hears of it.
                session.endPendingToolEdits()
                guard case .patternFill(let now)? = session.document.layer(layerID)?.content, now != before else { return nil }
                return (now, edited.carried(from: before, onto: now))
            }) { v, commit in
                session.updatePatternFill(layerID, v, commit: commit)
            } content: { b, commit in
                VStack(alignment: .leading, spacing: Theme.space3) {
                    HStack(spacing: Theme.space3) {
                        Text("Pattern").font(Theme.textLabel).foregroundStyle(Theme.muted)
                            .frame(width: Self.labelWidth, alignment: .leading)
                        picker(b, commit)
                    }
                    AngleRow(angle: b.angle.whole(shows: normalizedAngle), labelWidth: Self.labelWidth,
                             help: "Turn the pattern", onCommit: commit)
                    NumericSliderRow(label: "Scale", value: Binding(get: { b.wrappedValue.scale * 100 }, set: { b.wrappedValue.scale = $0 / 100 }).whole(),
                                     range: 1...1000, unit: "%", scale: .power(3), help: "The pattern's size against its original", onCommit: commit)
                    HStack(spacing: Theme.space4) {
                        offset("X", b.offset.x, help: "How far the pattern starts from the left edge of the canvas", commit)
                        offset("Y", b.offset.y, help: "How far the pattern starts from the top edge of the canvas", commit)
                    }
                    Toggle("Link with layer", isOn: b.linkWithLayer.committing(commit))
                        .toggleStyle(.chroma)
                        .help("Move and transform the pattern with the layer")
                    Button("Snap to origin") {
                        b.wrappedValue.offset = .zero
                        commit()
                    }
                    .buttonStyle(ChromaButtonStyle())
                    .help("Start the pattern at the top left corner of the canvas")
                    .disabled(because: b.wrappedValue.offset == .zero ? "The pattern starts at the top left corner of the canvas." : nil)
                }
            }
            .id(layerID)
        }
    }

    private func picker(_ b: Binding<PatternFill>, _ commit: @escaping () -> Void) -> some View {
        let store = session.patternStore, colors = session.layerRows.document.profile.interface.stored
        return PatternPicker(store: store, name: b.wrappedValue.pattern.name, thumbnail: store.thumbnail(for: b.wrappedValue, colors: colors),
                             colors: colors, help: "Choose the pattern that fills the layer", problem: EditorSession.fillLayerReason) { preset in
            // The panel shows the pixels the document keeps, not the preset's.
            let chosen = session.document.constrainPatternFill(PatternFill(pattern: preset))
            guard chosen.isValid else { session.showMessage(EditorSession.unusableFillPattern(preset)); return }
            b.wrappedValue = PatternFill(storage: chosen.storage, placement: b.wrappedValue.placement)
            commit()
        }
    }

    private func offset(_ label: String, _ value: Binding<Double>, help: String, _ commit: @escaping () -> Void) -> some View {
        // As far as the pattern already goes: moves and resizing can take it past the canvas sizes.
        let shown = value.wrappedValue.rounded()
        return FrameField(label: label, name: label, owner: "Pattern", help: help, value: value.whole(),
                          range: min(-maxDocumentSide, shown)...max(maxDocumentSide, shown), perPoint: 1, precision: 0, unit: .pixels, step: 1, onCommit: commit)
    }
}

private extension PatternFill {
    /// This edit of `before`, made to `now` instead: every setting it left alone has the value in `now`.
    func carried(from before: PatternFill, onto now: PatternFill) -> PatternFill {
        var result = storage == before.storage ? now : PatternFill(storage: storage, placement: now.placement)
        func carry<V: Equatable>(_ setting: WritableKeyPath<PatternFill, V>) {
            if self[keyPath: setting] != before[keyPath: setting] { result[keyPath: setting] = self[keyPath: setting] }
        }
        carry(\.scale); carry(\.angle); carry(\.offset.x); carry(\.offset.y); carry(\.linkWithLayer)
        return result
    }
}

/// Content bounds of pixel layers, measured off the main thread and cached by tile versions.
@MainActor
enum LayerBounds {
    struct Key: Hashable, Sendable {
        var layer: LayerID
        var version: UInt64
        var tileCount: Int
        var offset: IntPoint
        /// From a thumbnail key of the same raster (same version, tile count and offset; no tile walk).
        init(_ t: ThumbnailKey) {
            layer = t.layer
            version = t.version
            tileCount = t.tileCount
            offset = t.offset
        }
        init(_ layer: LayerID, _ r: RasterContent) {
            self.layer = layer
            version = r.surface.maxVersion
            tileCount = r.surface.tiles.count
            offset = r.offset
        }
    }
    /// Wraps an optional result so "empty layer" (nil bounds) can be cached.
    struct Result: Sendable { var bounds: IntRect? }

    private static var cache: [Key: IntRect?] = [:]

    static func cached(_ key: Key) -> IntRect?? { cache[key] }

    /// Measures on a utility task; returns nil if cancelled first.
    static func measure(_ raster: RasterContent, key: Key) async -> Result? {
        let work = Task.detached(priority: .utility) { () -> Result? in
            let signposter = PerfSignpost.panels
            let state = signposter.beginInterval("layerBounds", id: signposter.makeSignpostID())
            defer { signposter.endInterval("layerBounds", state) }
            guard !Task.isCancelled else { return nil }
            return Result(bounds: raster.contentBounds())
        }
        let result = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
        if let result {
            if cache.count > 256 { cache.removeAll() }
            cache[key] = result.bounds
        }
        return result
    }
}

// MARK: - Background fill color (Canvas section)

/// The Canvas section's custom fill picker (a popover on the fill swatch). Each finished drag or field edit
/// fills the Background layer as one undo step.
struct FillColorPopover: View {
    @State private var color: RGBA
    var onCommit: (RGBA) -> Void

    init(initial: RGBA, onCommit: @escaping (RGBA) -> Void) {
        _color = State(initialValue: initial)
        self.onCommit = onCommit
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.space3) {
            Text("Background Fill").font(Theme.textHeading).foregroundStyle(Theme.fg)
            StoredColorPicker(color: $color) { value in
                HSBPicker(color: value, showsAlpha: false, squareHeight: 150) { onCommit(color) }
                ColorFields(color: value, showsHSB: false) { onCommit(color) }
            }
        }
        .padding(Theme.space3)
        .frame(width: 236)
    }
}
