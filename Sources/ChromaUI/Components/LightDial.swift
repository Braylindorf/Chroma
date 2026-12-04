// Circular angle control (and, for bevels, altitude) with numeric fields. Angles are degrees, 0 =
// light from the right, counter-clockwise, -180…180.
import AppKit
import ChromaCore
import SwiftUI

/// Wraps any angle into -180…180.
func normalizedAngle(_ a: Double) -> Double {
    var v = a.truncatingRemainder(dividingBy: 360)
    if v > 180 { v -= 360 }
    if v <= -180 { v += 360 }
    return v
}

/// A dial you drag to aim the light. With an altitude binding, the distance from the rim sets altitude
/// (center = 90°, rim = 0°), for Bevel & Emboss shading.
/// Keyboard: ←/→ turn by 1° (⇧ 15°); ↑/↓ change altitude when there is one.
struct LightDial: View {
    @Binding var angle: Double
    var altitude: Binding<Double>? = nil
    var diameter: CGFloat = 44
    var accessibilityName = "Angle"
    /// Once per drag, and once keyboard steps pause.
    var onCommit: () -> Void = {}

    @FocusState private var focused: Bool
    @State private var hovering = false
    @State private var dragging = false
    @State private var keyCommit: Task<Void, Never>?
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        let r = diameter / 2
        let rad = angle * .pi / 180
        let reach = altitude.map { 1 - clamp($0.wrappedValue, 0, 90) / 90 } ?? 1
        let tip = CGPoint(x: r + cos(rad) * (r - 4) * reach, y: r - sin(rad) * (r - 4) * reach)
        ZStack {
            Circle().fill(isEnabled ? Theme.stage : Theme.bg)
            Circle().strokeBorder(hovering || dragging ? Theme.muted : Theme.lineStrong, lineWidth: 1)
            Path { p in p.move(to: CGPoint(x: r, y: r)); p.addLine(to: tip) }
                .stroke(isEnabled ? Theme.fg : Theme.muted, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
            Circle().fill(isEnabled ? Theme.fg : Theme.muted).frame(width: 2.5, height: 2.5)
                .position(x: r, y: r)
            if altitude != nil {
                Circle().strokeBorder(isEnabled ? Theme.fg : Theme.muted, lineWidth: 1.5)
                    .background(Circle().fill(Theme.surface))
                    .frame(width: 7, height: 7)
                    .position(tip)
            }
        }
        .frame(width: diameter, height: diameter)
        .contentShape(Circle())
        .focusRing(focused, radius: r)
        .onHover { hovering = $0 && isEnabled }
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { g in
                    guard isEnabled else { return }
                    dragging = true
                    let dx = g.location.x - r, dy = r - g.location.y
                    var a = atan2(dy, dx) * 180 / .pi
                    if NSEvent.modifierFlags.contains(.shift) { a = (a / 15).rounded() * 15 }
                    let na = normalizedAngle(a.rounded())
                    if na != angle { angle = na }
                    if let altitude {
                        let d = min(hypot(dx, dy) / max(r - 4, 1), 1)
                        let alt = ((1 - d) * 90).rounded()
                        if alt != altitude.wrappedValue { altitude.wrappedValue = alt }
                    }
                }
                .onEnded { _ in
                    guard dragging else { return }
                    dragging = false
                    onCommit()
                }
        )
        .focusable(isEnabled)
        .focused($focused)
        .focusEffectDisabled()
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { press in
            let big = press.modifiers.contains(.shift)
            switch press.key {
            case .leftArrow: angle = normalizedAngle(angle + (big ? 15 : 1))
            case .rightArrow: angle = normalizedAngle(angle - (big ? 15 : 1))
            default:
                guard let altitude else { return .ignored }
                let d: Double = (press.key == .upArrow ? 1 : -1) * (big ? 10 : 1)
                altitude.wrappedValue = clamp(altitude.wrappedValue + d, 0, 90)
            }
            commitSteps()
            return .handled
        }
        .accessibilityElement()
        .accessibilityLabel(accessibilityName)
        .accessibilityValue("\(Int(angle)) degrees" + (altitude.map { ", altitude \(Int($0.wrappedValue)) degrees" } ?? ""))
        .accessibilityAdjustableAction { dir in
            switch dir {
            case .increment: angle = normalizedAngle(angle + 1)
            case .decrement: angle = normalizedAngle(angle - 1)
            @unknown default: break
            }
            commitSteps()
        }
        // Help set before `accessibilityElement()` stays with the parts it replaces.
        .help(altitude == nil ? "Drag to aim. ⇧ snaps to 15°." : "Drag to aim the light; nearer the center is higher. ⇧ snaps to 15°.")
    }

    private func commitSteps() {
        keyCommit?.cancel()
        keyCommit = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(500))
            if !Task.isCancelled { onCommit() }
        }
    }
}

/// "Angle" label, dial, degree field, and an optional trailing control (Use Global Light).
struct AngleRow<Trailing: View>: View {
    var label = "Angle"
    @Binding var angle: Double
    var altitude: Binding<Double>? = nil
    var labelWidth: CGFloat
    /// What the angle does, for the field.
    var help = ""
    var onCommit: () -> Void = {}
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: .center, spacing: Theme.space3) {
            Text(label).font(Theme.textLabel).foregroundStyle(Theme.muted)
                .frame(width: labelWidth, alignment: .leading)
            LightDial(angle: $angle, altitude: altitude, accessibilityName: label, onCommit: onCommit)
            VStack(alignment: .leading, spacing: Theme.space1) {
                NumericField(value: Binding(get: { angle }, set: { angle = normalizedAngle($0) }),
                             range: -180...180, unit: "°", width: 64, accessibilityName: label, onCommit: onCommit)
                    .help(help)
                if let altitude {
                    HStack(spacing: Theme.space1) {
                        NumericField(value: altitude, range: 0...90, unit: "°", width: 64, accessibilityName: "Altitude", onCommit: onCommit)
                        Text("Altitude").font(Theme.textLabel).foregroundStyle(Theme.muted)
                    }
                }
            }
            Spacer(minLength: Theme.space2)
            trailing
        }
        .accessibilityElement(children: .contain)
    }
}

extension AngleRow where Trailing == EmptyView {
    init(label: String = "Angle", angle: Binding<Double>, altitude: Binding<Double>? = nil, labelWidth: CGFloat,
         help: String = "", onCommit: @escaping () -> Void = {}) {
        self.init(label: label, angle: angle, altitude: altitude, labelWidth: labelWidth, help: help, onCommit: onCommit) { EmptyView() }
    }
}
