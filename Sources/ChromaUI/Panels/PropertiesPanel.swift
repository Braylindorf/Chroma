// Properties panel: context-sensitive editor for the active layer (or the document).
import AppKit
import ChromaCore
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
            AdjustmentLayerProperties(layer: layer, adjustment: a)
        case .text(let t, _):
            TextProperties(layerID: layer.id, text: t)
        case .shape(let s, _):
            ShapeProperties(layerID: layer.id, shape: s)
        case .solidColor(let c):
            SolidColorProperties(layerID: layer.id, color: c)
        case .pixels, .inks, .group:
            EmptyView()
        }
    }
}

// MARK: - Adjustment layer

private struct AdjustmentLayerProperties: View {
    var layer: Layer
    var adjustment: Adjustment
    @Environment(EditorSession.self) private var session

    var body: some View {
        let sampler = CompositeSampler.for(session)
        let rev = session.pixelRevision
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
                AdjustmentEditor(adjustment: b, histogram: sampler.histogram, onCommit: commit)
            }
            .id(layer.id)
        }
        .task(id: rev) { sampler.refresh(session) }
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
    @Environment(EditorSession.self) private var session

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.space4) {
            if let style = EditedTypeStyle.shared.style(of: layerID, in: session) {
                // Being edited on the canvas: the changes belong to that edit.
                TextEditorFields(text: Binding(get: { EditedTypeStyle.shared.style(of: layerID, in: session) ?? style },
                                               set: { session.restyleEditedText($0) }),
                                 onCommit: { session.finishRestylingEditedText() })
                    .onSubmit { session.focusEditedText() }
            } else {
                Drafting(source: text) { v, commit in
                    session.updateText(layerID, v, commit: commit ? "Edit Type" : nil)
                } content: { b, commit in
                    TextEditorFields(text: b, onCommit: commit)
                }
            }
        }
        .keepsTextEditing()
        .id(layerID)
    }
}

private struct TextEditorFields: View {
    @Binding var text: TextContent
    var onCommit: () -> Void

    var body: some View {
        let family = NSFont(name: text.fontName, size: Theme.NS.textBody.pointSize)?.familyName ?? text.fontName
        let members = (NSFontManager.shared.availableMembers(ofFontFamily: family) ?? [])
            .compactMap { m -> (ps: String, style: String)? in
                guard let ps = m.first as? String, let style = m[safe: 1] as? String else { return nil }
                return (ps, style)
            }
        PanelSection(title: "Character") {
            LabeledContent {
                FontFamilyPicker(fontName: Binding(get: { text.fontName }, set: { text.fontName = $0; onCommit() }))
            } label: {
                Text("Font").font(Theme.textLabel).foregroundStyle(Theme.muted)
            }
            ChromaMenuPicker(label: "Style", selection: Binding(get: { text.fontName }, set: { text.fontName = $0; onCommit() })) {
                ForEach(members, id: \.ps) { Text($0.style).tag($0.ps) }
                if !members.contains(where: { $0.ps == text.fontName }) { Text(text.fontName).tag(text.fontName) }
            }
            NumericSliderRow(label: "Size", value: $text.fontSize, range: 1...1296, precision: 1, unit: "px", scale: .power(2.5), onCommit: onCommit)
            ColorWellRow(label: "Color", color: $text.color, editsStoredColor: true, onCommit: onCommit)
            NumericSliderRow(label: "Tracking", value: $text.tracking, range: -1000...10000, unit: "‰", scale: .linear, onCommit: onCommit)
            NumericSliderRow(label: "Line spacing", value: $text.lineSpacing, range: 0.5...4, precision: 2, unit: "×", onCommit: onCommit)
        }
        PanelSection(title: "Paragraph") {
            ChromaSegmented("Alignment", selection: Binding(get: { text.alignment }, set: { text.alignment = $0; onCommit() }),
                            options: [(TextAlign.left, "Left"), (.center, "Center"), (.right, "Right"), (.justified, "Justify")])
            HStack(spacing: Theme.space4) {
                Toggle("Underline", isOn: Binding(get: { text.isUnderlined }, set: { text.isUnderlined = $0; onCommit() })).toggleStyle(.chroma)
                Toggle("Strikethrough", isOn: Binding(get: { text.isStrikethrough }, set: { text.isStrikethrough = $0; onCommit() })).toggleStyle(.chroma)
            }
            Toggle("Smooth edges", isOn: Binding(get: { text.antialiased }, set: { text.antialiased = $0; onCommit() })).toggleStyle(.chroma)
        }
    }
}

// MARK: - Shape layer

private struct ShapeProperties: View {
    var layerID: LayerID
    var shape: ShapeContent
    @Environment(EditorSession.self) private var session

    var body: some View {
        Drafting(source: shape) { v, commit in
            session.updateShape(layerID, v, commit: commit ? "Edit Shape" : nil)
        } content: { b, commit in
            ShapeEditorFields(shape: b, onCommit: commit)
        }
        .id(layerID)
    }
}

private struct ShapeEditorFields: View {
    @Binding var shape: ShapeContent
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
                ChromaSegmented("Stroke alignment", selection: Binding(get: { shape.strokeAlignment }, set: { shape.strokeAlignment = $0; onCommit() }),
                                options: [(StrokeAlignment.inside, "Inside"), (.center, "Center"), (.outside, "Outside")])
            }
            .disabled(because: shape.stroke == nil ? "Turn on Stroke first." : nil)
            Toggle("Smooth edges", isOn: Binding(get: { shape.antialiased }, set: { shape.antialiased = $0; onCommit() })).toggleStyle(.chroma)
        }
        PanelSection(title: "Geometry") {
            FactRow(label: "Size", value: "\(Int(abs(shape.rect.width).rounded())) × \(Int(abs(shape.rect.height).rounded())) px")
            FactRow(label: "Position", value: "\(Int(shape.rect.minX.rounded())), \(Int(shape.rect.minY.rounded()))")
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
            case .ellipse, .path:
                EmptyView()
            }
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
