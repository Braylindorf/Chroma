// Gradient preview and stop editor.
import ChromaCore
import SwiftUI

/// Draws a gradient left to right over a checkerboard, using the document's interpolation and presentation.
struct GradientPreview: View {
    var gradient: ColorGradient
    @Environment(\.documentColors) private var colors
    var body: some View {
        let enteringGray: Bool = if case .gray = colors { true } else { false }
        let samples = enteringGray ? gradient.mappingColors(colors.grayCode) : gradient
        let display = enteringGray ? colors.stored : colors
        ZStack {
            Checkerboard(cell: 5)
            LinearGradient(stops: samples.lut(count: 32).enumerated().map { i, c in
                .init(color: display.preview(c), location: CGFloat(i) / 31)
            }, startPoint: .leading, endPoint: .trailing)
        }
        .clipShape(RoundedRectangle(cornerRadius: Theme.radiusSmall))
        .overlay(RoundedRectangle(cornerRadius: Theme.radiusSmall).strokeBorder(Theme.lineStrong, lineWidth: 1))
        .accessibilityHidden(true)
    }
}

/// Click below the bar to add a stop, drag stops to move them, drag a stop down off the lane
/// (or press Delete) to remove it. Keyboard: ←/→ move the selected stop, [ and ] select stops.
struct GradientEditor: View {
    @Binding var gradient: ColorGradient
    var editsStoredColors = false
    var onCommit: () -> Void

    @Environment(\.documentColors) private var colors

    @State private var selected: Int? = 0
    @State private var dragging: Int?
    @State private var keyCommit: Task<Void, Never>?
    @FocusState private var focused: Bool

    static let presets: [ColorGradient] = [
        .blackWhite,
        .twoColor(.white, .black, name: "White, Black"),
        .twoColor(.black, RGBA.black.withAlpha(0), name: "Black to Transparent"),
        ColorGradient(name: "Spectrum", stops: stride(from: 0, through: 6, by: 1).map {
            .init(location: Float($0) / 6, color: RGBA(h: Float($0) * 60, s: 1, b: 1))
        }),
        ColorGradient(name: "Pastel Spectrum", stops: stride(from: 0, through: 6, by: 1).map {
            .init(location: Float($0) / 6, color: RGBA(h: Float($0) * 60, s: 0.45, b: 0.98))
        }),
        ColorGradient(name: "Sunset", stops: [
            .init(location: 0, color: RGBA(r: 0.18, g: 0.11, b: 0.36)),
            .init(location: 0.45, color: RGBA(r: 0.85, g: 0.31, b: 0.38)),
            .init(location: 0.8, color: RGBA(r: 0.98, g: 0.67, b: 0.30)),
            .init(location: 1, color: RGBA(r: 1.0, g: 0.92, b: 0.68)),
        ]),
        ColorGradient(name: "Ocean", stops: [
            .init(location: 0, color: RGBA(r: 0.04, g: 0.14, b: 0.32)),
            .init(location: 0.5, color: RGBA(r: 0.10, g: 0.49, b: 0.64)),
            .init(location: 1, color: RGBA(r: 0.67, g: 0.90, b: 0.96)),
        ]),
        ColorGradient(name: "Forest", stops: [
            .init(location: 0, color: RGBA(r: 0.08, g: 0.21, b: 0.14)),
            .init(location: 0.55, color: RGBA(r: 0.26, g: 0.52, b: 0.31)),
            .init(location: 1, color: RGBA(r: 0.77, g: 0.88, b: 0.70)),
        ]),
        ColorGradient(name: "Sepia", stops: [
            .init(location: 0, color: RGBA(r: 0.17, g: 0.1, b: 0.05)),
            .init(location: 0.55, color: RGBA(r: 0.66, g: 0.49, b: 0.32)),
            .init(location: 1, color: RGBA(r: 1, g: 0.96, b: 0.86)),
        ]),
        .twoColor(RGBA(r: 0.05, g: 0.1, b: 0.4), RGBA(r: 1, g: 0.75, b: 0.2), name: "Blue, Gold"),
        ColorGradient(name: "Copper", stops: [
            .init(location: 0, color: RGBA(r: 0.29, g: 0.13, b: 0.07)),
            .init(location: 0.35, color: RGBA(r: 0.74, g: 0.41, b: 0.23)),
            .init(location: 0.6, color: RGBA(r: 0.98, g: 0.85, b: 0.70)),
            .init(location: 1, color: RGBA(r: 0.35, g: 0.16, b: 0.09)),
        ]),
        ColorGradient(name: "Chrome", stops: [
            .init(location: 0, color: RGBA(r: 0.20, g: 0.24, b: 0.30)),
            .init(location: 0.42, color: RGBA(r: 0.92, g: 0.95, b: 0.98)),
            .init(location: 0.5, color: RGBA(r: 0.30, g: 0.26, b: 0.24)),
            .init(location: 0.75, color: RGBA(r: 0.80, g: 0.82, b: 0.85)),
            .init(location: 1, color: RGBA(r: 0.96, g: 0.97, b: 0.98)),
        ]),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.space2) {
            HStack {
                Text(gradient.name).font(Theme.textLabel).foregroundStyle(Theme.muted)
                Spacer()
                Menu("Presets") {
                    ForEach(Self.presets, id: \.name) { g in
                        Button(g.name) {
                            gradient = editsStoredColors ? g.mappingColors(colors.grayCode) : g
                            selected = 0
                            onCommit()
                        }
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
            GradientPreview(gradient: gradient).frame(height: 24)
            lane
            stopControls
        }
    }

    private var sortedIndices: [Int] { gradient.stops.indices.sorted { gradient.stops[$0].location < gradient.stops[$1].location } }

    private var lane: some View {
        GeometryReader { geo in
            let w = geo.size.width
            ZStack(alignment: .topLeading) {
                Rectangle().fill(Color.clear)
                ForEach(Array(gradient.stops.enumerated()), id: \.offset) { i, stop in
                    StopMarker(color: stop.color, isSelected: i == selected)
                        .offset(x: CGFloat(stop.location) * w - 6)
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { g in
                    focused = true
                    if dragging == nil {
                        let x = g.startLocation.x
                        if let hit = gradient.stops.indices.min(by: { abs(CGFloat(gradient.stops[$0].location) * w - x) < abs(CGFloat(gradient.stops[$1].location) * w - x) }),
                           abs(CGFloat(gradient.stops[hit].location) * w - x) < 9 {
                            dragging = hit
                        } else {
                            let loc = Float(clamp(x / max(w, 1), 0, 1))
                            gradient.stops.append(.init(location: loc, color: gradient.color(at: loc)))
                            dragging = gradient.stops.count - 1
                        }
                        selected = dragging
                    }
                    guard let i = dragging, i < gradient.stops.count else { return }
                    if g.location.y > 36, gradient.stops.count > 2 {
                        gradient.stops.remove(at: i); dragging = nil; selected = 0; onCommit()
                        return
                    }
                    gradient.stops[i].location = Float(clamp(g.location.x / max(w, 1), 0, 1))
                }
                .onEnded { _ in if dragging != nil { dragging = nil; onCommit() } })
        }
        .frame(height: 14)
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .focusRing(focused, radius: Theme.radiusSmall)
        .onKeyPress { press in key(press) }
        .help("Click to add a color stop. Drag a stop down to remove it.")
        .accessibilityElement()
        .accessibilityLabel("Gradient stops")
        .accessibilityValue("\(gradient.stops.count) stops" + (selected.flatMap { gradient.stops[safe: $0] }.map {
            ", selected at \(Int($0.location * 100)) percent" } ?? ""))
    }

    @ViewBuilder private var stopControls: some View {
        if let i = selected, i < gradient.stops.count {
            HStack(spacing: Theme.space3) {
                ColorWell(label: "Stop color", color: Binding(get: { gradient.stops[safe: i]?.color ?? .black },
                                                               set: { if i < gradient.stops.count { gradient.stops[i].color = $0 } }),
                          showsAlpha: true, editsStoredColor: editsStoredColors, onCommit: onCommit)
                LabeledNumberField(label: "Location", value: Binding(
                    get: { Double((gradient.stops[safe: i]?.location ?? 0) * 100).rounded() },
                    set: { if i < gradient.stops.count { gradient.stops[i].location = Float($0 / 100) } }),
                    range: 0...100, unit: "%", width: 60, onCommit: onCommit)
                Spacer()
                Button { remove(i) } label: { Image(systemName: "trash") }
                    .buttonStyle(ChromaIconButtonStyle())
                    .accessibilityLabel("Delete stop")
                    .disabled(because: gradient.stops.count <= 2 ? "A gradient needs at least two stops." : nil)
            }
        }
    }

    private func remove(_ i: Int) {
        guard gradient.stops.count > 2, i < gradient.stops.count else { return }
        gradient.stops.remove(at: i)
        selected = 0
        onCommit()
    }

    private func key(_ press: KeyPress) -> KeyPress.Result {
        let order = sortedIndices
        if press.characters == "[" || press.characters == "]" {
            let pos = selected.flatMap { order.firstIndex(of: $0) } ?? 0
            selected = order[clamp(pos + (press.characters == "]" ? 1 : -1), 0, order.count - 1)]
            return .handled
        }
        guard let i = selected, i < gradient.stops.count else { return .ignored }
        let d: Float = press.modifiers.contains(.shift) ? 0.1 : 0.01
        switch press.key {
        case .leftArrow: gradient.stops[i].location = clamp(gradient.stops[i].location - d, 0, 1)
        case .rightArrow: gradient.stops[i].location = clamp(gradient.stops[i].location + d, 0, 1)
        case .backspace, .deleteForward: remove(i); return .handled
        default: return .ignored
        }
        keyCommit?.cancel()
        keyCommit = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(500))
            if !Task.isCancelled { onCommit() }
        }
        return .handled
    }
}

private struct StopMarker: View {
    var color: RGBA
    var isSelected: Bool
    @Environment(\.documentColors) private var colors
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 2).fill(colors.opaquePreview(color))
            RoundedRectangle(cornerRadius: 2).strokeBorder(isSelected ? Theme.accent : Theme.lineStrong, lineWidth: isSelected ? 2 : 1)
        }
        .frame(width: 12, height: 14)
    }
}

// MARK: - Anchor grid

/// 3×3 anchor picker (Canvas Size). Arrow keys move the anchor.
struct AnchorGrid: View {
    @Binding var anchor: CanvasAnchor
    @FocusState private var focused: Bool
    private let cells: [CanvasAnchor] = [.topLeft, .top, .topRight, .left, .center, .right, .bottomLeft, .bottom, .bottomRight]

    var body: some View {
        let idx = cells.firstIndex(of: anchor) ?? 4
        Grid(horizontalSpacing: 2, verticalSpacing: 2) {
            ForEach(0..<3, id: \.self) { r in
                GridRow {
                    ForEach(0..<3, id: \.self) { c in
                        let i = r * 3 + c
                        let dx = c - idx % 3, dy = r - idx / 3
                        Image(systemName: symbol(dx: dx, dy: dy))
                            .font(.system(size: i == idx ? 9 : 10, weight: .semibold))
                            .foregroundStyle(i == idx ? Theme.onAccent : Theme.muted)
                            .frame(width: Theme.hitMin, height: Theme.hitMin)
                            .background(RoundedRectangle(cornerRadius: Theme.radiusSmall).fill(i == idx ? Theme.accent : Theme.stage))
                            .contentShape(Rectangle())
                            .onTapGesture { anchor = cells[i] }
                            .accessibilityElement()
                            .accessibilityLabel(cells[i].title)
                            .accessibilityAddTraits(i == idx ? [.isButton, .isSelected] : .isButton)
                            .accessibilityAction { anchor = cells[i] }
                    }
                }
            }
        }
        .padding(2)
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .focusRing(focused)
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { press in
            var r = idx / 3, c = idx % 3
            switch press.key {
            case .leftArrow: c = max(0, c - 1)
            case .rightArrow: c = min(2, c + 1)
            case .upArrow: r = max(0, r - 1)
            default: r = min(2, r + 1)
            }
            anchor = cells[r * 3 + c]
            return .handled
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Anchor")
    }

    private func symbol(dx: Int, dy: Int) -> String {
        if dx == 0 && dy == 0 { return "circle.fill" }
        guard abs(dx) <= 1, abs(dy) <= 1 else { return "circle" }
        switch (dx, dy) {
        case (-1, -1): return "arrow.up.left"
        case (0, -1): return "arrow.up"
        case (1, -1): return "arrow.up.right"
        case (-1, 0): return "arrow.left"
        case (1, 0): return "arrow.right"
        case (-1, 1): return "arrow.down.left"
        case (0, 1): return "arrow.down"
        default: return "arrow.down.right"
        }
    }
}

extension CanvasAnchor {
    var title: String {
        switch self {
        case .topLeft: "Top left"; case .top: "Top"; case .topRight: "Top right"
        case .left: "Left"; case .center: "Center"; case .right: "Right"
        case .bottomLeft: "Bottom left"; case .bottom: "Bottom"; case .bottomRight: "Bottom right"
        }
    }
}
