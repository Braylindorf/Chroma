// CONTRACT. Shared by all UI code. Aurora design tokens
// translated for a native macOS pro tool. See docs/architecture/ui.md, "Aurora on macOS".
import AppKit
import SwiftUI

public enum Theme {
    // MARK: Color — neutral grays (no hue), one accent, status colors. Light and dark share names.
    /// Window background behind panels.
    public static let bg = Color(nsColor: NS.bg)
    /// Panel / card surface.
    public static let surface = Color(nsColor: NS.surface)
    /// Recessed area (canvas pasteboard, wells, list backgrounds).
    public static let stage = Color(nsColor: NS.stage)
    public static let line = Color(nsColor: NS.line)
    public static let lineStrong = Color(nsColor: NS.lineStrong)
    public static let fg = Color(nsColor: NS.fg)
    public static let muted = Color(nsColor: NS.muted)
    public static let accent = Color(nsColor: NS.accent)
    public static let onAccent = Color(nsColor: NS.onAccent)
    public static let danger = Color(nsColor: NS.danger)
    public static let ok = Color(nsColor: NS.ok)

    /// Hover / pressed tints derived from the foreground, so they follow both themes.
    public static let hoverTint = fg.opacity(0.06)
    public static let pressedTint = fg.opacity(0.12)
    public static let selectedTint = accent.opacity(0.18)

    /// The same tokens as AppKit colors (dynamic: they resolve against the drawing appearance), for AppKit
    /// and Core Animation views. One source of truth: the SwiftUI colors above are made from these.
    public enum NS {
        public static let bg = dynamic(light: 0xF7F7F7, dark: 0x1B1B1B)
        public static let surface = dynamic(light: 0xFFFFFF, dark: 0x232323)
        public static let stage = dynamic(light: 0xF1F1F1, dark: 0x161616)
        public static let line = dynamic(light: 0xDFDFDF, dark: 0x2E2E2E)
        public static let lineStrong = dynamic(light: 0xC4C4C4, dark: 0x3D3D3D)
        public static let fg = dynamic(light: 0x1B1B1B, dark: 0xEEEEEE)
        public static let muted = dynamic(light: 0x636363, dark: 0x9E9E9E)
        public static let accent = dynamic(light: 0x2F63C7, dark: 0x6EA2F2)
        public static let onAccent = dynamic(light: 0xFFFFFF, dark: 0x101010)
        public static let danger = dynamic(light: 0xC8302C, dark: 0xF2766B)
        public static let ok = dynamic(light: 0x1F7A4A, dark: 0x5FD08F)
        public static let hoverTint = dynamic(light: 0x1B1B1B, dark: 0xEEEEEE, alpha: 0.06)
        public static let pressedTint = dynamic(light: 0x1B1B1B, dark: 0xEEEEEE, alpha: 0.12)
        public static let selectedTint = dynamic(light: 0x2F63C7, dark: 0x6EA2F2, alpha: 0.18)
        /// Half-strength selection tint (rows in a multi-selection that aren't the active one).
        public static let selectedTintHalf = dynamic(light: 0x2F63C7, dark: 0x6EA2F2, alpha: 0.09)

        // Type roles as AppKit fonts (matched to native macOS 26 system controls and SwiftUI roles below).
        public static let textBody = NSFont.systemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        public static let textLabel = NSFont.systemFont(ofSize: 12, weight: .regular)
        public static let textButton = NSFont.systemFont(ofSize: 12, weight: .regular)
        public static let textHeading = NSFont.systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        public static let textData = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)

        static func dynamic(light: UInt32, dark: UInt32, alpha: CGFloat = 1) -> NSColor {
            NSColor(name: nil) { appearance in
                let isDark = appearance.bestMatch(from: [.darkAqua, .vibrantDark, .aqua, .vibrantLight]).map { [.darkAqua, .vibrantDark].contains($0) } ?? true
                let v = isDark ? dark : light
                return NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255,
                               blue: CGFloat(v & 0xFF) / 255, alpha: alpha)
            }
        }
    }

    // MARK: Type roles (matched to native macOS 26 system UI: SF Pro regular/semibold + tabular digits).
    public static let textBody = Font.system(size: 13, weight: .regular)
    public static let textLabel = Font.system(size: 12, weight: .regular)
    public static let textButton = Font.system(size: 12, weight: .regular)
    public static let textHeading = Font.system(size: 13, weight: .semibold)
    public static let textTitle = Font.system(size: 16, weight: .semibold)
    /// Specimen size for names rendered in their own typeface in the font picker.
    static let fontPreviewSize: CGFloat = 16
    /// Page titles in roomy windows (Start ▸ Recent), close to the macOS title style.
    public static let textLargeTitle = Font.system(size: 22, weight: .bold)
    /// A display heading over the Start window's artwork.
    static let textDisplay = Font.system(size: 34, weight: .bold)
    static let onArtwork = Color.white
    static let artworkShade = Color.black
    public static let textData = Font.system(size: 12, weight: .regular).monospacedDigit()
    /// Panel dock tab titles (fit cleanly in 28pt headers alongside native controls).
    public static let textTab = Font.system(size: 12, weight: .regular)
    public static let textTabSelected = Font.system(size: 12, weight: .medium)
    /// Tiny captions under dense icon tiles (matches macOS 10pt label font).
    public static let textCaption = Font.system(size: 10, weight: .regular)

    // MARK: Space (Aurora scale: 4 8 12 16 24 40 64)
    public static let space1: CGFloat = 4
    public static let space2: CGFloat = 8
    public static let space3: CGFloat = 12
    public static let space4: CGFloat = 16
    public static let space5: CGFloat = 24
    public static let space6: CGFloat = 40
    public static let space7: CGFloat = 64

    // MARK: Shape
    public static let radius: CGFloat = 8       // controls
    public static let radiusSmall: CGFloat = 4  // nested inside an 8pt container with 4pt padding
    public static let radiusBox: CGFloat = 12   // panels, sheets, popovers

    // MARK: Size
    /// Minimum pressable area. Aurora asks for 44; dense pro panels use macOS-standard 28pt rows
    /// with the hit area extended via `.contentShape` where neighbors allow (a decided exception: docs/architecture/ui.md).
    public static let hitMin: CGFloat = 28
    public static let toolButton: CGFloat = 36
    public static let rowHeight: CGFloat = 28
    public static let panelWidth: CGFloat = 322

    // MARK: Motion (Aurora: ease-out cubic-bezier(0.2, 0, 0, 1); 120 / 200 / 300 ms)
    public static func ease(_ duration: Double = 0.2) -> Animation { .timingCurve(0.2, 0, 0, 1, duration: duration) }
    public static let dur1 = 0.12
    public static let dur2 = 0.2
    public static let dur3 = 0.3

}

/// Labelled button: darkens and shrinks to 97% when pressed (Aurora "always" rule). Reduced motion drops the scale.
public struct ChromaButtonStyle: ButtonStyle {
    public enum Kind { case primary, secondary, ghost, destructive }
    var kind: Kind
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    public init(_ kind: Kind = .secondary) { self.kind = kind }

    public func makeBody(configuration: Configuration) -> some View {
        let fill: Color = switch kind {
        case .primary: Theme.accent
        case .destructive: Theme.danger
        case .secondary: Theme.surface
        case .ghost: .clear
        }
        let fg: Color = (kind == .primary || kind == .destructive) ? Theme.onAccent : Theme.fg
        return configuration.label
            .font(Theme.textButton)
            .foregroundStyle(isEnabled ? fg : Theme.muted)
            .padding(.horizontal, Theme.space3)
            .frame(minHeight: Theme.hitMin)
            .background(
                RoundedRectangle(cornerRadius: Theme.radius)
                    .fill(isEnabled ? fill : Theme.stage)
                    .overlay(RoundedRectangle(cornerRadius: Theme.radius).fill(Color.black.opacity(configuration.isPressed ? 0.14 : 0)))
            )
            .overlay(RoundedRectangle(cornerRadius: Theme.radius).strokeBorder(kind == .secondary ? Theme.lineStrong : .clear, lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: Theme.radius))
            .scaleEffect(configuration.isPressed && !reduceMotion && isEnabled ? 0.97 : 1)
            .animation(Theme.ease(Theme.dur1), value: configuration.isPressed)
    }
}

/// Icon-only button: shrinks to 90% when pressed; tints on hover/selection (or while highlighted by an open menu).
public struct ChromaIconButtonStyle: ButtonStyle {
    var isSelected: Bool
    var size: CGFloat
    var isHighlighted: Bool
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false
    public init(isSelected: Bool = false, size: CGFloat = Theme.hitMin, isHighlighted: Bool = false) {
        self.isSelected = isSelected
        self.size = size
        self.isHighlighted = isHighlighted
    }

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(isEnabled ? (isSelected ? Theme.accent : Theme.fg) : Theme.muted.opacity(0.6))
            .frame(width: size, height: size)
            .background(
                RoundedRectangle(cornerRadius: Theme.radius)
                    .fill(isSelected ? Theme.selectedTint : (configuration.isPressed ? Theme.pressedTint : (hovering || isHighlighted ? Theme.hoverTint : .clear)))
            )
            .contentShape(Rectangle())
            .scaleEffect(configuration.isPressed && !reduceMotion && isEnabled ? 0.9 : 1)
            .animation(Theme.ease(Theme.dur1), value: configuration.isPressed)
            .onHover { hovering = $0 }
    }
}
