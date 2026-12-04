// Control styles for the workspace chrome (palette, options bar, dock, status bar), built on Theme tokens.
// Every control has hover, pressed, focus and disabled states and keeps its footprint in all of them (Aurora).
import AppKit
import SwiftUI

/// Rows and tiles: tint on hover/press, never change size.
struct TileButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .overlay(RoundedRectangle(cornerRadius: Theme.radius).fill(configuration.isPressed && isEnabled ? Theme.pressedTint : .clear))
            .opacity(isEnabled ? 1 : 0.6)
    }
}

/// A small labelled control for the options bar: 24pt tall, tint on hover, darken + 97% on press.
struct OptionButtonStyle: ButtonStyle {
    var isSelected = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.textLabel)
            .foregroundStyle(isEnabled ? (isSelected ? Theme.accent : Theme.fg) : Theme.muted)
            .padding(.horizontal, Theme.space2)
            .frame(minWidth: OptionMetrics.height, minHeight: OptionMetrics.height)
            .background(
                RoundedRectangle(cornerRadius: Theme.radiusSmall)
                    .fill(isSelected ? Theme.selectedTint : configuration.isPressed ? Theme.pressedTint : hovering && isEnabled ? Theme.hoverTint : .clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: Theme.radiusSmall))
            .scaleEffect(configuration.isPressed && isEnabled && !reduceMotion ? 0.97 : 1)
            .animation(Theme.ease(Theme.dur1), value: configuration.isPressed)
            .onHover { hovering = $0 }
    }
}

enum OptionMetrics {
    /// Options-bar control height (dense macOS pro-panel size; hit areas extend via contentShape).
    static let height: CGFloat = 24
    static let fieldWidth: CGFloat = 46
    static let barHeight: CGFloat = 36
    static let statusHeight: CGFloat = 24
    static let paletteWidth: CGFloat = 44
}

/// Puts keyboard focus back on the canvas, or on the inline type editor while one is open (after committing a
/// field in the options bar or status bar).
@MainActor
enum CanvasFocus {
    static func restore() {
        guard let w = NSApp.keyWindow, let content = w.contentView, let canvas = find(in: content) else { return }
        restore(to: canvas)
    }
    /// For a list that a click gave the keyboard. Clearing its `FocusState` can leave SwiftUI's stand-in for the list as the
    /// window's first responder, and the canvas's keys then go nowhere.
    static func restore(in session: EditorSession) {
        if let canvas = session.canvasHost as? CanvasNSView { restore(to: canvas) }
    }
    private static func restore(to canvas: CanvasNSView) {
        canvas.window?.makeFirstResponder(canvas.textEditor?.view ?? canvas)
    }
    private static func find(in v: NSView) -> CanvasNSView? {
        if let c = v as? CanvasNSView { return c }
        for s in v.subviews { if let c = find(in: s) { return c } }
        return nil
    }
}
