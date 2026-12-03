// An anchored floating popup panel styled with Aurora tokens (`Theme.surface`, `Theme.radiusBox`,
// `Theme.lineStrong`) and no speech-bubble arrow nub. Replaces SwiftUI's `.popover(...)` so popups
// align cleanly near window edges and resize smoothly without macOS 26 popover bezel distortion.
import AppKit
import SwiftUI

extension View {
    /// Presents a transient floating popup anchored to this view on `edge` (`.bottom` opens below,
    /// `.top` above, `.trailing` to the right, `.leading` to the left), flipping when screen space
    /// is tight and clamping inside the visible screen bounds.
    func chromaPopover<Content: View>(
        isPresented: Binding<Bool>,
        edge: Edge = .bottom,
        animatesAppearance: Bool = true,
        @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        modifier(AnchoredPopoverModifier(isPresented: isPresented, edge: edge,
                                         animatesAppearance: animatesAppearance, popoverContent: content))
    }
}

/// Pure frame math for anchored popups (screen coordinates, y-up).
enum PopoverPlacement {
    static let gap: CGFloat = 6
    static let screenMargin: CGFloat = 8

    static func frame(
        for size: CGSize,
        relativeTo anchor: CGRect,
        edge: Edge,
        in visibleFrame: CGRect,
        gap: CGFloat = gap,
        margin: CGFloat = screenMargin
    ) -> CGRect {
        let inset = visibleFrame.insetBy(dx: margin, dy: margin)
        let bounds = (inset.width > 0 && inset.height > 0) ? inset : visibleFrame
        let width = min(size.width.rounded(.up), bounds.width)
        let height = min(size.height.rounded(.up), bounds.height)

        let maxX = max(bounds.minX, bounds.maxX - width)
        let maxY = max(bounds.minY, bounds.maxY - height)
        let clampX: (CGFloat) -> CGFloat = { min(max($0, bounds.minX), maxX) }
        let clampY: (CGFloat) -> CGFloat = { min(max($0, bounds.minY), maxY) }

        let roomBelow = anchor.minY - gap - bounds.minY
        let roomAbove = bounds.maxY - (anchor.maxY + gap)
        let roomRight = bounds.maxX - (anchor.maxX + gap)
        let roomLeft = anchor.minX - gap - bounds.minX

        var origin = CGPoint.zero
        switch edge {
        case .bottom:
            let preferredY = anchor.minY - gap - height
            let y = (preferredY < bounds.minY && roomAbove > roomBelow) ? (anchor.maxY + gap) : preferredY
            origin = CGPoint(x: clampX(anchor.minX), y: clampY(y))
        case .top:
            let preferredY = anchor.maxY + gap
            let y = (preferredY + height > bounds.maxY && roomBelow > roomAbove) ? (anchor.minY - gap - height) : preferredY
            origin = CGPoint(x: clampX(anchor.minX), y: clampY(y))
        case .trailing:
            let preferredX = anchor.maxX + gap
            let x = (preferredX + width > bounds.maxX && roomLeft > roomRight) ? (anchor.minX - gap - width) : preferredX
            origin = CGPoint(x: clampX(x), y: clampY(anchor.maxY - height))
        case .leading:
            let preferredX = anchor.minX - gap - width
            let x = (preferredX < bounds.minX && roomRight > roomLeft) ? (anchor.maxX + gap) : preferredX
            origin = CGPoint(x: clampX(x), y: clampY(anchor.maxY - height))
        }

        return CGRect(x: origin.x.rounded(), y: origin.y.rounded(), width: width, height: height)
    }
}

private struct AnchoredPopoverModifier<PopoverContent: View>: ViewModifier {
    @Binding var isPresented: Bool
    let edge: Edge
    let animatesAppearance: Bool
    let popoverContent: () -> PopoverContent
    @Environment(EditorSession.self) private var session: EditorSession?
    @Environment(AppModel.self) private var appModel: AppModel?
    @Environment(\.documentColors) private var documentColors

    func body(content: Content) -> some View {
        content.background(
            AnchoredPopoverBridge(
                isPresented: $isPresented,
                edge: edge,
                animatesAppearance: animatesAppearance,
                makeContent: { wrappedContent() }
            )
        )
    }

    private func wrappedContent() -> AnyView {
        var view = AnyView(PopoverSurface { popoverContent() }.environment(\.documentColors, documentColors))
        if let session { view = AnyView(view.environment(session)) }
        if let appModel { view = AnyView(view.environment(appModel)) }
        return view
    }
}

private struct PopoverSurface<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.radiusBox, style: .continuous)
        content()
            .foregroundStyle(Theme.fg)
            .font(Theme.textBody)
            .background(Theme.surface)
            .clipShape(shape)
            .overlay(shape.strokeBorder(Theme.lineStrong, lineWidth: 1).allowsHitTesting(false))
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct AnchoredPopoverBridge: NSViewRepresentable {
    @Binding var isPresented: Bool
    let edge: Edge
    let animatesAppearance: Bool
    let makeContent: () -> AnyView

    func makeCoordinator() -> AnchoredPopoverController {
        AnchoredPopoverController()
    }

    func makeNSView(context: Context) -> PopoverAnchorView {
        let view = PopoverAnchorView()
        let controller = context.coordinator
        controller.anchorView = view
        view.onDetach = { [weak controller] in
            controller?.handleAnchorDetached()
        }
        return view
    }

    func updateNSView(_ view: PopoverAnchorView, context: Context) {
        let controller = context.coordinator
        controller.anchorView = view
        controller.edge = edge
        controller.onDismissBinding = { [isPresented = $isPresented] in
            if isPresented.wrappedValue { isPresented.wrappedValue = false }
        }
        if isPresented {
            controller.presentOrUpdate(rootView: makeContent(), animatesAppearance: animatesAppearance)
        } else {
            controller.closePanel(restoreFocus: true)
        }
    }

    static func dismantleNSView(_ view: PopoverAnchorView, coordinator: AnchoredPopoverController) {
        view.onDetach = nil
        coordinator.closePanel(restoreFocus: false)
    }
}

/// Zero-interference anchor view placed behind the trigger control to read its screen rectangle.
private final class PopoverAnchorView: NSView {
    var onDetach: (() -> Void)?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { onDetach?() }
    }
}

private final class AnchoredPopoverPanel: NSPanel {
    var onCancel: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }
}

private final class PopoverHostingView<Content: View>: NSHostingView<Content> {
    var onIdealSizeChange: ((CGSize) -> Void)?
    private var lastIdealSize: CGSize = .zero

    override func layout() {
        super.layout()
        let size = fittingSize
        guard size.width > 1, size.height > 1 else { return }
        if abs(size.width - lastIdealSize.width) > 0.5 || abs(size.height - lastIdealSize.height) > 0.5 {
            lastIdealSize = size
            onIdealSizeChange?(size)
        }
    }
}

@MainActor
private final class AnchoredPopoverController {
    weak var anchorView: PopoverAnchorView?
    var edge: Edge = .bottom
    var onDismissBinding: (() -> Void)?

    private var panel: AnchoredPopoverPanel?
    private weak var parentWindow: NSWindow?
    private var hostingView: PopoverHostingView<AnyView>?
    private var mouseMonitor: Any?
    private var windowObservers: [NSObjectProtocol] = []
    private var pendingResize = false

    func presentOrUpdate(rootView: AnyView, animatesAppearance: Bool) {
        if let hostingView, let panel {
            hostingView.rootView = rootView
            if panel.appearance !== parentWindow?.appearance {
                panel.appearance = parentWindow?.appearance
            }
            scheduleReposition()
            return
        }

        guard let anchorView, let parent = anchorView.window else { return }

        let host = PopoverHostingView(rootView: rootView)
        host.wantsLayer = true
        host.appearance = parent.appearance
        host.onIdealSizeChange = { [weak self] _ in
            self?.scheduleReposition()
        }

        let initialSize = host.fittingSize
        let frame = computedFrame(for: initialSize, relativeTo: anchorView, in: parent)

        let panel = AnchoredPopoverPanel(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.isMovable = false
        panel.isMovableByWindowBackground = false
        panel.appearance = parent.appearance
        panel.contentView = host
        host.frame = CGRect(origin: .zero, size: frame.size)
        host.layoutSubtreeIfNeeded()
        panel.onCancel = { [weak self] in
            self?.dismiss()
        }

        self.panel = panel
        self.parentWindow = parent
        self.hostingView = host

        let animate = animatesAppearance && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        panel.alphaValue = animate ? 0 : 1
        parent.addChildWindow(panel, ordered: .above)
        if parent.isKeyWindow {
            panel.makeKey()
        } else {
            panel.orderFront(nil)
        }
        // Avoid AppKit/SwiftUI dumping initial focus onto the first focusable slider or button;
        // controls that want immediate typing claim focus via @FocusState.
        clearDefaultControlFocus(in: panel)
        DispatchQueue.main.async { [weak self, weak panel] in
            MainActor.assumeIsolated {
                guard let self, let panel, panel === self.panel else { return }
                self.clearDefaultControlFocus(in: panel)
            }
        }
        panel.invalidateShadow()

        if animate {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = Theme.dur1
                context.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0, 0, 1)
                panel.animator().alphaValue = 1
            }
        }

        installMonitors(for: parent)
    }

    func dismiss() {
        closePanel(restoreFocus: true)
        onDismissBinding?()
    }

    func handleAnchorDetached() {
        let wasOpen = panel != nil
        closePanel(restoreFocus: false)
        if wasOpen {
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.onDismissBinding?() }
            }
        }
    }

    func closePanel(restoreFocus: Bool) {
        removeMonitors()
        guard let panel else { return }
        let wasKey = panel.isKeyWindow
        let parent = parentWindow
        self.panel = nil
        self.parentWindow = nil
        self.hostingView?.onIdealSizeChange = nil
        self.hostingView = nil
        panel.onCancel = nil

        // Close any nested child popups first so none are orphaned.
        for child in panel.childWindows ?? [] {
            panel.removeChildWindow(child)
            child.orderOut(nil)
        }
        parent?.removeChildWindow(panel)
        panel.orderOut(nil)

        if restoreFocus, wasKey, let parent, parent.isVisible {
            parent.makeKey()
        }
    }

    private func scheduleReposition() {
        guard !pendingResize else { return }
        pendingResize = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.pendingResize = false
                self.reposition()
            }
        }
    }

    private func clearDefaultControlFocus(in panel: AnchoredPopoverPanel) {
        if !(panel.firstResponder is NSText) {
            panel.makeFirstResponder(panel)
        }
    }

    private func reposition() {
        guard let panel, let host = hostingView, let anchorView, let parent = anchorView.window else { return }
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        guard size.width > 1, size.height > 1 else { return }
        let next = computedFrame(for: size, relativeTo: anchorView, in: parent)
        if panel.frame != next {
            panel.setFrame(next, display: true)
            host.frame = CGRect(origin: .zero, size: next.size)
            host.layoutSubtreeIfNeeded()
            panel.invalidateShadow()
        }
    }

    private func computedFrame(for size: CGSize, relativeTo anchorView: NSView, in parent: NSWindow) -> CGRect {
        let anchorInWindow = anchorView.convert(anchorView.bounds, to: nil)
        let anchorOnScreen = parent.convertToScreen(anchorInWindow)
        let visible = parent.screen?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        return PopoverPlacement.frame(for: size, relativeTo: anchorOnScreen, edge: edge, in: visible)
    }

    private func installMonitors(for parent: NSWindow) {
        removeMonitors()
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            guard let self, let panel = self.panel else { return event }
            if Self.isDescendantWindow(event.window, of: panel) { return event }
            if let level = event.window?.level, level.rawValue >= NSWindow.Level.popUpMenu.rawValue { return event }
            let hitAnchor: Bool = {
                guard let anchor = self.anchorView, event.window === anchor.window else { return false }
                let local = anchor.convert(event.locationInWindow, from: nil)
                return anchor.bounds.contains(local)
            }()
            self.dismiss()
            return hitAnchor ? nil : event
        }

        let nc = NotificationCenter.default
        for name in [NSWindow.willCloseNotification, NSWindow.willMiniaturizeNotification] {
            windowObservers.append(nc.addObserver(forName: name, object: parent, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.dismiss() }
            })
        }
        windowObservers.append(nc.addObserver(forName: NSWindow.didResizeNotification, object: parent, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleReposition() }
        })
    }

    private func removeMonitors() {
        if let mouseMonitor {
            NSEvent.removeMonitor(mouseMonitor)
            self.mouseMonitor = nil
        }
        let nc = NotificationCenter.default
        for observer in windowObservers { nc.removeObserver(observer) }
        windowObservers.removeAll()
    }

    private static func isDescendantWindow(_ candidate: NSWindow?, of root: NSWindow) -> Bool {
        guard let candidate else { return false }
        if candidate === root { return true }
        for child in root.childWindows ?? [] {
            if isDescendantWindow(candidate, of: child) { return true }
        }
        return false
    }
}
