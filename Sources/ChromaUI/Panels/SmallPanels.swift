// Adjustments panel.
import AppKit
import ChromaCore
import SwiftUI

// MARK: - Adjustments

extension AdjustmentKind {
    /// Concise one-line label shown under each icon in the Adjustments panel (tooltips show `displayName`).
    var shortTitle: String {
        switch self {
        case .brightnessContrast: "Brightness"
        case .levels: "Levels"
        case .curves: "Curves"
        case .exposure: "Exposure"
        case .vibrance: "Vibrance"
        case .hueSaturation: "Hue/Sat"
        case .colorBalance: "Balance"
        case .blackAndWhite: "B&W"
        case .photoFilter: "Photo Filter"
        case .channelMixer: "Mixer"
        case .selectiveColor: "Selective"
        case .invert: "Invert"
        case .posterize: "Posterize"
        case .threshold: "Threshold"
        case .gradientMap: "Gradient Map"
        case .desaturate: "Desaturate"
        }
    }
}

public struct AdjustmentsPanel: View {
    @Environment(EditorSession.self) private var session
    public init() {}
    public var body: some View {
        let kinds = AdjustmentKind.menuSections.flatMap { $0 }.filter(\.supportsLayer)
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 68, maximum: 92), spacing: Theme.space1)],
                      alignment: .leading, spacing: Theme.space1) {
                ForEach(kinds) { k in
                    Button {
                        session.addAdjustmentLayer(k.defaultValue, clipToBelow: ClickModifiers.option)
                    } label: {
                        VStack(spacing: 3) {
                            Image(systemName: k.symbol)
                                .font(.system(size: 15))
                                .foregroundStyle(Theme.fg)
                                .frame(height: 20)
                            Text(k.shortTitle)
                                .font(Theme.textCaption)
                                .foregroundStyle(Theme.muted)
                                .lineLimit(1)
                                .minimumScaleFactor(0.9)
                        }
                        .padding(.horizontal, 2)
                        .padding(.vertical, Theme.space1)
                        .frame(maxWidth: .infinity, minHeight: 46)
                    }
                    .buttonStyle(AdjustmentTileStyle())
                    .disabled(because: session.inkReason(.adjustmentLayer))
                    .help(session.inkReason(.adjustmentLayer) ?? "Add \(k.displayName) adjustment layer. Option-click to clip it.")
                    .accessibilityLabel("Add \(k.displayName) adjustment layer")
                }
            }
            .padding(Theme.space2)
        }
        .background(Theme.surface)
    }
}

/// Calm adjustment tile: tints on hover/press and keeps its footprint (Aurora tile rule).
private struct AdjustmentTileStyle: ButtonStyle {
    @State private var hovering = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                RoundedRectangle(cornerRadius: Theme.radius)
                    .fill(configuration.isPressed ? Theme.pressedTint : (hovering ? Theme.hoverTint : .clear))
            )
            .contentShape(RoundedRectangle(cornerRadius: Theme.radius))
            .onHover { hovering = $0 }
    }
}
