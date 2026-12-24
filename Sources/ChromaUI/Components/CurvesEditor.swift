// Curves editor: per-channel points over a histogram backdrop, Auto and the point pickers.
import ChromaCore
import ChromaRender
import SwiftUI

enum CurveChannel: String, CaseIterable, Identifiable {
    case rgb, red, green, blue
    var id: String { rawValue }
    var label: String { switch self { case .rgb: "RGB"; case .red: "Red"; case .green: "Green"; case .blue: "Blue" } }
    var keyPath: WritableKeyPath<CurvesParams, [CurvePoint]> {
        switch self { case .rgb: \.rgb; case .red: \.red; case .green: \.green; case .blue: \.blue }
    }
    var tone: ToneChannel {
        switch self { case .rgb: .all; case .red: .red; case .green: .green; case .blue: .blue }
    }
    var histogramChannel: HistogramChannel {
        switch self { case .rgb: .luminosity; case .red: .red; case .green: .green; case .blue: .blue }
    }
    var color: Color {
        switch self { case .rgb: Theme.fg; case .red: ChannelPalette.red; case .green: ChannelPalette.green; case .blue: ChannelPalette.blue }
    }
}

/// Click the graph to add a point, drag to move, drag a point off the graph (or press Delete) to remove it.
/// Keyboard: arrows move the selected point (⇧ ×10), [ and ] select the previous/next point.
struct CurvesEditor: View {
    @Binding var params: CurvesParams
    var source: AdjustmentSource?
    var onCommit: () -> Void

    @State private var channel: CurveChannel = .rgb
    @State private var selected: Int? = nil
    @State private var dragIndex: Int? = nil
    @State private var keyCommit: Task<Void, Never>?
    @FocusState private var focused: Bool

    // Use the rendered points without rewriting the document until the first edit.
    private var points: [CurvePoint] { AdjustmentCurve.normalizedPoints(params[keyPath: channel.keyPath]) }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.space2) {
            ChromaSegmented("Channel", selection: $channel, options: CurveChannel.allCases.map { ($0, $0.label) })
                .onChange(of: channel) { _, _ in selected = nil; dragIndex = nil }
                // Undo or a new source can leave a shorter curve. Edits here keep their selection in range.
                .onChange(of: points.count) { _, count in
                    if let i = selected, !(0..<count).contains(i) { selected = nil }
                    if let i = dragIndex, !(0..<count).contains(i) { dragIndex = nil }
                }
            graph
                .aspectRatio(1, contentMode: .fit)
            pointFields
            TonePointRow(params: $params, channel: channel.tone, source: source,
                         resetReason: points == CurvePoint.identity ? "This curve is already straight." : nil,
                         reset: { params[keyPath: channel.keyPath] = CurvePoint.identity }, onCommit: {
                             selected = nil
                             onCommit()
                         })
        }
    }

    private var graph: some View {
        GeometryReader { geo in
            let s = geo.size
            ZStack {
                RoundedRectangle(cornerRadius: Theme.radiusSmall).fill(Theme.stage)
                HistogramView(histogram: source?.histogram, channel: channel.histogramChannel, neutral: true)
                Canvas { ctx, size in
                    // Quarter grid and identity diagonal.
                    var grid = Path()
                    for i in 1..<4 {
                        let f = CGFloat(i) / 4
                        grid.move(to: CGPoint(x: f * size.width, y: 0)); grid.addLine(to: CGPoint(x: f * size.width, y: size.height))
                        grid.move(to: CGPoint(x: 0, y: f * size.height)); grid.addLine(to: CGPoint(x: size.width, y: f * size.height))
                    }
                    ctx.stroke(grid, with: .color(Theme.line), lineWidth: 1)
                    var diag = Path(); diag.move(to: CGPoint(x: 0, y: size.height)); diag.addLine(to: CGPoint(x: size.width, y: 0))
                    ctx.stroke(diag, with: .color(Theme.lineStrong), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                    // Other channels faintly when editing the composite.
                    if channel == .rgb {
                        for c in [CurveChannel.red, .green, .blue] where params[keyPath: c.keyPath] != CurvePoint.identity {
                            ctx.stroke(curvePath(params[keyPath: c.keyPath], size), with: .color(c.color.opacity(0.6)), lineWidth: 1)
                        }
                    }
                    ctx.stroke(curvePath(points, size), with: .color(channel.color), lineWidth: 1.5)
                    for (i, p) in points.enumerated() {
                        let c = CGPoint(x: CGFloat(p.x) * size.width, y: (1 - CGFloat(p.y)) * size.height)
                        let r = CGRect(x: c.x - 4, y: c.y - 4, width: 8, height: 8)
                        if i == selected { ctx.fill(Path(r), with: .color(channel.color)) }
                        ctx.stroke(Path(r), with: .color(channel.color), lineWidth: 1.25)
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: Theme.radiusSmall))
            .overlay(RoundedRectangle(cornerRadius: Theme.radiusSmall).strokeBorder(Theme.line, lineWidth: 1))
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { g in drag(g, size: s) }
                .onEnded { _ in
                    if dragIndex != nil { dragIndex = nil; onCommit() }
                })
            .help("Click to add a point. Drag a point off the graph to remove it.")
        }
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .focusRing(focused, radius: Theme.radiusSmall)
        .onKeyPress { press in key(press) }
        .accessibilityElement()
        .accessibilityLabel("\(channel.label) curve")
        .accessibilityValue((points.count == 1 ? "1 point" : "\(points.count) points") + (selected.flatMap { points[safe: $0] }.map { p in
            ", selected input \(Int(p.x * 255)), output \(Int(p.y * 255))" } ?? ""))
    }

    @ViewBuilder private var pointFields: some View {
        HStack(spacing: Theme.space3) {
            if let i = selected, points.indices.contains(i) {
                LabeledNumberField(label: "Input", value: coord(i, \.x), range: 0...255, width: 56, onCommit: onCommit)
                LabeledNumberField(label: "Output", value: coord(i, \.y), range: 0...255, width: 56, onCommit: onCommit)
            } else {
                Text("Select a point to type its values.").font(Theme.textLabel).foregroundStyle(Theme.muted)
            }
            Spacer()
        }
    }

    private func coord(_ i: Int, _ axis: WritableKeyPath<CurvePoint, Float>) -> Binding<Double> {
        Binding(get: { Double((points[safe: i]?[keyPath: axis] ?? 0) * 255).rounded() },
                set: { v in
                    var pts = points
                    guard pts.indices.contains(i), v.isFinite else { return }
                    var p = pts[i]
                    p[keyPath: axis] = Float(clamp(v, 0, 255) / 255)
                    if axis == \CurvePoint.x { p.x = constrainedX(p.x, index: i, in: pts) }
                    pts[i] = p
                    params[keyPath: channel.keyPath] = pts
                })
    }

    private func curvePath(_ pts: [CurvePoint], _ size: CGSize) -> Path {
        let lut = AdjustmentMath.curveLUT(pts, count: 128)
        var p = Path()
        for (i, v) in lut.enumerated() {
            let pt = CGPoint(x: CGFloat(i) / 127 * size.width, y: (1 - CGFloat(clamp(v, 0, 1))) * size.height)
            if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
        }
        return p
    }

    private func constrainedX(_ x: Float, index i: Int, in pts: [CurvePoint]) -> Float {
        // Imported points can be closer than the editor's usual spacing. Allow
        // them to move apart without forcing a point across its neighbor.
        let current = pts[i].x
        let lo: Float = i > 0 ? min(current, pts[i - 1].x + 0.01) : 0
        let hi: Float = i < pts.count - 1 ? max(current, pts[i + 1].x - 0.01) : 1
        return clamp(x, lo, hi)
    }

    private func drag(_ g: DragGesture.Value, size: CGSize) {
        let nx = Float(g.location.x / max(size.width, 1)), ny = Float(1 - g.location.y / max(size.height, 1))
        var pts = points
        if dragIndex == nil {
            focused = true
            let start = g.startLocation
            if let hit = pts.indices.min(by: { dist(pts[$0], start, size) < dist(pts[$1], start, size) }),
               dist(pts[hit], start, size) < 10 {
                dragIndex = hit
            } else {
                let p = CurvePoint(clamp(nx, 0, 1), clamp(ny, 0, 1))
                let idx = pts.firstIndex { $0.x > p.x } ?? pts.count
                // Don't stack points on the same x.
                if pts.contains(where: { abs($0.x - p.x) < 0.01 }) { return }
                pts.insert(p, at: idx)
                dragIndex = idx
            }
            selected = dragIndex
        }
        guard let i = dragIndex, pts.indices.contains(i) else { return }
        // Dragging an inner point well outside the graph removes it.
        let outside = g.location.x < -16 || g.location.y < -16 || g.location.x > size.width + 16 || g.location.y > size.height + 16
        if outside, i > 0, i < pts.count - 1, pts.count > 2 {
            pts.remove(at: i); dragIndex = nil; selected = nil
            params[keyPath: channel.keyPath] = pts
            onCommit()
            return
        }
        pts[i] = CurvePoint(constrainedX(nx, index: i, in: pts), clamp(ny, 0, 1))
        params[keyPath: channel.keyPath] = pts
    }

    private func dist(_ p: CurvePoint, _ loc: CGPoint, _ size: CGSize) -> CGFloat {
        hypot(CGFloat(p.x) * size.width - loc.x, (1 - CGFloat(p.y)) * size.height - loc.y)
    }

    private func key(_ press: KeyPress) -> KeyPress.Result {
        var pts = points
        if press.characters == "[" || press.characters == "]" {
            let forward = press.characters == "]"
            if let i = selected, pts.indices.contains(i) {
                selected = clamp(i + (forward ? 1 : -1), 0, pts.count - 1)
            } else {
                selected = forward ? pts.indices.first : pts.indices.last
            }
            return .handled
        }
        guard let i = selected, pts.indices.contains(i) else { return .ignored }
        let d: Float = press.modifiers.contains(.shift) ? 10 / 255 : 1 / 255
        switch press.key {
        case .leftArrow: pts[i].x = constrainedX(pts[i].x - d, index: i, in: pts)
        case .rightArrow: pts[i].x = constrainedX(pts[i].x + d, index: i, in: pts)
        case .upArrow: pts[i].y = clamp(pts[i].y + d, 0, 1)
        case .downArrow: pts[i].y = clamp(pts[i].y - d, 0, 1)
        case .backspace, .delete, .deleteForward:
            guard i > 0, i < pts.count - 1 else { return .handled }
            pts.remove(at: i); selected = nil
        default: return .ignored
        }
        params[keyPath: channel.keyPath] = pts
        keyCommit?.cancel()
        keyCommit = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(500))
            if !Task.isCancelled { onCommit() }
        }
        return .handled
    }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}
