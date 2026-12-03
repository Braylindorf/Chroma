// Contour picker that shows each preset's curve shape.
import ChromaCore
import SwiftUI

nonisolated extension EffectContour {
    var displayName: String {
        switch self {
        case .linear: "Linear"
        case .cone: "Cone"
        case .coneInverted: "Cone – Inverted"
        case .cove: "Cove – Deep"
        case .gaussian: "Gaussian"
        case .halfRound: "Half Round"
        case .ring: "Ring"
        case .rollingSlope: "Rolling Slope – Descending"
        case .sawtooth: "Sawtooth"
        }
    }

    /// The curve's shape for drawing (input 0…1 → output 0…1). An approximation of the preset
    /// curves for the picker's thumbnails; the renderer owns the exact mapping.
    func previewValue(_ x: Double) -> Double {
        let x = clamp(x, 0, 1)
        switch self {
        case .linear: return x
        case .cone: return 1 - abs(2 * x - 1)
        case .coneInverted: return abs(2 * x - 1)
        case .cove: return x * x * x
        case .gaussian: return 0.5 - 0.5 * cos(.pi * x)
        case .halfRound: return (1 - (1 - x) * (1 - x)).squareRoot()
        case .ring: return exp(-pow((x - 0.5) / 0.2, 2))
        case .rollingSlope: return clamp(1 - x + 0.12 * sin(3 * .pi * x), 0, 1)
        case .sawtooth: return x < 1 ? (x * 2).truncatingRemainder(dividingBy: 1) : 1
        }
    }
}

/// The curve drawn in a small square, y up.
nonisolated struct ContourShape: Shape {
    var contour: EffectContour
    func path(in r: CGRect) -> Path {
        var p = Path()
        let n = 48
        for i in 0...n {
            let x = Double(i) / Double(n)
            let pt = CGPoint(x: r.minX + CGFloat(x) * r.width, y: r.maxY - CGFloat(contour.previewValue(x)) * r.height)
            if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
        }
        return p
    }
}

struct ContourThumbnail: View {
    var contour: EffectContour
    var size: CGFloat = 22
    @Environment(\.isEnabled) private var isEnabled
    var body: some View {
        ContourShape(contour: contour)
            .stroke(isEnabled ? Theme.fg : Theme.muted, style: StrokeStyle(lineWidth: 1.25, lineCap: .round, lineJoin: .round))
            .padding(3)
            .frame(width: size, height: size)
            .background(RoundedRectangle(cornerRadius: Theme.radiusSmall).fill(Theme.stage))
            .overlay(RoundedRectangle(cornerRadius: Theme.radiusSmall).strokeBorder(Theme.line, lineWidth: 1))
    }
}

/// Button showing the current contour; opens a grid of every preset.
struct ContourPicker: View {
    var label = "Contour"
    @Binding var contour: EffectContour
    @State private var open = false
    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button { open = true } label: {
            HStack(spacing: Theme.space1) {
                ContourThumbnail(contour: contour)
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(isEnabled ? Theme.muted : Theme.muted.opacity(0.6))
            }
            .padding(.horizontal, Theme.space1)
            .frame(minHeight: Theme.hitMin)
            .background(RoundedRectangle(cornerRadius: Theme.radius).fill(hovering && isEnabled ? Theme.hoverTint : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(ContourButtonStyle())
        .onHover { hovering = $0 }
        .help("\(label): \(contour.displayName)")
        .accessibilityLabel(label)
        .accessibilityValue(contour.displayName)
        .popover(isPresented: $open, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: Theme.space2) {
                Text(label).font(Theme.textHeading)
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(44), spacing: Theme.space1), count: 3), spacing: Theme.space1) {
                    ForEach(EffectContour.allCases, id: \.self) { c in
                        Button { contour = c; open = false } label: {
                            ContourThumbnail(contour: c, size: 36)
                        }
                        .buttonStyle(ChromaIconButtonStyle(isSelected: c == contour, size: 44))
                        .help(c.displayName)
                        .accessibilityLabel(c.displayName)
                        .accessibilityAddTraits(c == contour ? .isSelected : [])
                    }
                }
                Text(contour.displayName).font(Theme.textLabel).foregroundStyle(Theme.muted)
            }
            .padding(Theme.space3)
        }
    }
}

/// Icon-sized press (90%) without the icon style's fixed square frame.
private struct ContourButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion && isEnabled ? 0.9 : 1)
            .animation(Theme.ease(Theme.dur1), value: configuration.isPressed)
    }
}
