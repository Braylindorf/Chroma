// The options bar's brush button: the current tip, and a popover that sets its shape, spacing and pen tilt.
import AppKit
import ChromaCore
import ChromaTools
import SwiftUI

/// Shows the active brush's tip and opens `BrushTipOptions`.
struct BrushTipButton: View {
    let kp: WritableKeyPath<ToolOptions, BrushSettings>
    let showsHardness: Bool
    @Environment(EditorSession.self) private var session
    @State private var isPresented = false

    var body: some View {
        let preview = BrushPreview(session.options.paint, tool: session.activeToolID)
        Button { isPresented.toggle() } label: {
            HStack(spacing: Theme.space1) {
                BrushPicture(preview: preview, stroke: nil, size: CGSize(width: 18, height: 18)).equatable()
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(Theme.muted)
            }
        }
        .buttonStyle(OptionButtonStyle(isSelected: isPresented))
        .help("Set the brush tip's spacing, angle, roundness and pen tilt")
        .accessibilityLabel("Brush Tip")
        .chromaPopover(isPresented: $isPresented) { BrushTipOptions(kp: kp, showsHardness: showsHardness) }
    }
}

/// The popover. Every control edits the tool's own `BrushSettings`, as the bar does.
struct BrushTipOptions: View {
    let kp: WritableKeyPath<ToolOptions, BrushSettings>
    let showsHardness: Bool
    @Environment(EditorSession.self) private var session

    private static let pictureWidth: CGFloat = 296
    private static let strokeTip: CGFloat = 24

    var body: some View {
        let paint = session.options.paint, tool = session.activeToolID
        let preview = BrushPreview(paint, tool: tool)
        let reason = paint.tipShapeUnavailableReason(for: tool)
        let angle = angle, roundness = bind(\.roundness)
        VStack(alignment: .leading, spacing: Theme.space3) {
            HStack(alignment: .center, spacing: Theme.space3) {
                BrushTipDial(preview: preview, angle: angle, roundness: roundness)
                    .disabled(because: reason)
                VStack(alignment: .leading, spacing: Theme.space1) {
                    LabeledNumberField(label: "Size", value: bind(\.diameter), range: 1...5000, unit: "px", width: 72)
                        .help("Brush diameter ([ and ] change it)")
                    if showsHardness {
                        LabeledNumberField(label: "Hardness", value: percent(\.hardness), range: 0...100, unit: "%", width: 72)
                            .help("Edge softness (⇧[ and ⇧] change it)")
                    }
                    LabeledNumberField(label: "Spacing", value: percent(\.spacing), range: 1...1000, unit: "%", width: 72)
                        .help("Distance between dabs, as a share of the size")
                    LabeledNumberField(label: "Angle", value: angle, range: -180...180, unit: "°", width: 72)
                        .help("Counterclockwise turn of the tip. A round tip looks the same at every angle.")
                        .disabled(because: reason)
                    LabeledNumberField(label: "Roundness", value: percent(\.roundness), range: 1...100, unit: "%", width: 72)
                        .help("How round the tip is: 100% is a circle, less is flatter")
                        .disabled(because: reason)
                }
            }
            BrushPicture(preview: preview, stroke: Self.strokeTip, size: CGSize(width: Self.pictureWidth, height: 56)).equatable()
                .background(RoundedRectangle(cornerRadius: Theme.radius).fill(Theme.stage))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Theme.space1) {
                OptionToggle(title: "Pen tilt sets angle", isOn: bind(\.tiltControlsAngle),
                             help: "The tip points the way the pen leans. A mouse and an upright pen use Angle.")
                    .disabled(because: reason)
                OptionToggle(title: "Pen tilt sets roundness", isOn: bind(\.tiltControlsRoundness),
                             help: "The tip gets flatter as the pen leans over. A mouse and an upright pen use Roundness.")
                    .disabled(because: reason)
            }
        }
        .padding(Theme.space3)
        // The panel is never smaller than its content's minimum, which is a tall one when the labels can wrap.
        .fixedSize()
    }

    private func bind<T>(_ field: WritableKeyPath<BrushSettings, T>) -> Binding<T> {
        let session = session, kp = kp
        return Binding(get: { session.options[keyPath: kp][keyPath: field] },
                       set: { session.options[keyPath: kp][keyPath: field] = $0 })
    }

    private func percent(_ field: WritableKeyPath<BrushSettings, Double>) -> Binding<Double> {
        let value = bind(field)
        return Binding(get: { value.wrappedValue * 100 }, set: { value.wrappedValue = $0 / 100 })
    }

    /// Counterclockwise, as the other angle dials read. The setting runs the other way because y points down.
    private var angle: Binding<Double> {
        let value = bind(\.angle)
        return Binding(get: { normalizedAngle(0 - value.wrappedValue) }, set: { value.wrappedValue = normalizedAngle(0 - $0) })
    }
}

/// A brush's tip, or a stroke with a tip `stroke` points wide, in the text color. Redrawn only when it would look different.
private struct BrushPicture: View, Equatable {
    let preview: BrushPreview
    let stroke: CGFloat?
    let size: CGSize
    @Environment(\.displayScale) private var scale

    nonisolated static func == (a: Self, b: Self) -> Bool { a.preview == b.preview && a.stroke == b.stroke && a.size == b.size }

    var body: some View {
        let pixels = IntSize(width: Int(size.width * scale), height: Int(size.height * scale))
        let coverage = stroke.map { preview.stroke(size: pixels, diameter: Double($0 * scale)) } ?? preview.tip(side: pixels.width)
        Group {
            if let image = Self.image(coverage) {
                Image(decorative: image, scale: scale).renderingMode(.template).interpolation(.none)
            }
        }
        .frame(width: size.width, height: size.height)
    }

    /// Black with the coverage as alpha, for a template image.
    private static func image(_ coverage: GrayBuffer) -> CGImage? {
        var data = Data(count: coverage.data.count * 4)
        for (i, alpha) in coverage.data.enumerated() { data[i * 4 + 3] = alpha }
        guard coverage.width > 0, coverage.height > 0, let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(width: coverage.width, height: coverage.height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: coverage.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}

/// Where the dial's parts are, and what a drag on them means. Angles are degrees, counterclockwise.
struct BrushTipDialGeometry {
    static let side: CGFloat = 132
    static let radius: CGFloat = 56
    static let handleReach: CGFloat = 9
    static var center: CGPoint { CGPoint(x: side / 2, y: side / 2) }

    var angle: Double
    var roundness: Double

    private var long: CGPoint { CGPoint(x: cos(angle * .pi / 180), y: -sin(angle * .pi / 180)) }
    private var short: CGPoint { CGPoint(x: long.y, y: -long.x) }

    /// The end of the long axis, on the rim.
    var pointer: CGPoint { Self.center + long * Self.radius }
    /// The ends of the short axis.
    var handles: [CGPoint] { [-1, 1].map { Self.center + short * ($0 * Self.radius * roundness) } }

    func grabsShortAxis(at point: CGPoint) -> Bool { handles.contains { $0.distance(to: point) <= Self.handleReach } }

    /// The angle that points the long axis at `point`. Nil at the center, which points nowhere.
    func angle(toward point: CGPoint, snapping: Bool) -> Double? {
        let d = point - Self.center
        guard d.length >= 1 else { return nil }
        let degrees = atan2(Double(-d.y), Double(d.x)) * 180 / .pi
        return normalizedAngle(snapping ? (degrees / 15).rounded() * 15 : degrees.rounded())
    }

    /// The roundness that puts the end of the short axis level with `point`, in whole percents.
    func roundness(at point: CGPoint) -> Double {
        let d = point - Self.center
        let reach = abs(Double(d.x * short.x + d.y * short.y) / Self.radius)
        return clamp((reach * 100).rounded(), 1, 100) / 100
    }
}

/// The tip as a dial: drag anywhere to turn it, or a handle on its short axis to change how round it is.
/// Keyboard: ←/→ turn by 1° (⇧ 15°); ↑/↓ change roundness by 1% (⇧ 10%).
struct BrushTipDial: View {
    let preview: BrushPreview
    @Binding var angle: Double
    @Binding var roundness: Double

    private enum Part { case rim, shortAxis }
    @State private var held: Part?
    @State private var hovering = false
    @FocusState private var focused: Bool
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        let dial = BrushTipDialGeometry(angle: angle, roundness: roundness)
        let side = BrushTipDialGeometry.side, radius = BrushTipDialGeometry.radius
        ZStack {
            RoundedRectangle(cornerRadius: Theme.radius).fill(Theme.stage)
            // The picture keeps a pixel clear around the tip, so its edge meets the rim.
            BrushPicture(preview: preview, stroke: nil, size: CGSize(width: radius * 2, height: radius * 2)).equatable()
                .foregroundStyle(isEnabled ? Theme.fg : Theme.muted)
            if isEnabled {
                Circle().strokeBorder(hovering || held != nil ? Theme.muted : Theme.lineStrong, lineWidth: 1)
                    .frame(width: radius * 2 + 2, height: radius * 2 + 2)
                knob.position(dial.pointer)
                ForEach(0..<2, id: \.self) { knob.position(dial.handles[$0]) }
            }
        }
        .frame(width: side, height: side)
        .contentShape(Rectangle())
        .focusRing(focused, radius: Theme.radius)
        .onHover { hovering = $0 && isEnabled }
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { g in
                    guard isEnabled else { return }
                    let part = held ?? (dial.grabsShortAxis(at: g.startLocation) ? .shortAxis : .rim)
                    held = part
                    switch part {
                    case .shortAxis:
                        // A press on a handle is not yet a change.
                        guard g.translation != .zero else { return }
                        let next = dial.roundness(at: g.location)
                        if next != roundness { roundness = next }
                    case .rim:
                        guard let next = dial.angle(toward: g.location, snapping: NSEvent.modifierFlags.contains(.shift)) else { return }
                        if next != angle { angle = next }
                    }
                }
                .onEnded { _ in held = nil }
        )
        .focusable(isEnabled)
        .focused($focused)
        .focusEffectDisabled()
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { press in
            let big = press.modifiers.contains(.shift)
            switch press.key {
            case .leftArrow: turn(big ? 15 : 1)
            case .rightArrow: turn(big ? -15 : -1)
            case .upArrow: widen(big ? 10 : 1)
            default: widen(big ? -10 : -1)
            }
            return .handled
        }
        // The popover's Roundness field is the assistive way to the other half.
        .accessibilityRepresentation {
            Slider(value: $angle, in: -180...180, step: 1) { Text("Tip Shape") }
                .accessibilityValue("\(Int(angle.rounded())) degrees, roundness \(Int((roundness * 100).rounded()))%")
        }
        .help("Drag to turn the tip, or drag a handle on its short side to change its roundness. ⇧ snaps to 15°.")
    }

    private var knob: some View {
        Circle().fill(Theme.surface)
            .overlay(Circle().strokeBorder(Theme.fg, lineWidth: 1.5))
            .frame(width: 7, height: 7)
    }

    private func turn(_ degrees: Double) {
        guard isEnabled else { return }
        angle = normalizedAngle(angle + degrees)
    }

    private func widen(_ percent: Double) {
        guard isEnabled else { return }
        roundness = clamp((roundness * 100).rounded() + percent, 1, 100) / 100
    }
}
