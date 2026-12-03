// Clicks on a document's canvas, borrowed from the active tool while a panel or dialog asks the person to point at
// something in the image.
import AppKit
import ChromaCore
import ChromaTools

/// While active, presses and drags on the canvas come here as document points and never reach the active tool, and the
/// pointer shows `cursor`. It works the same for a panel and for a dialog: a sheet blocks the canvas under it, so there
/// an event monitor takes the events first. Panning and zooming stay the canvas's own.
///
/// It ends by itself on Escape, and when the active tool, the active layer or the front document changes, a dialog opens
/// or closes, the canvas leaves its window, or another picker starts. A panel that starts one ends it when its controls
/// go away.
final class CanvasPicker {
    struct Event {
        enum Phase { case began, moved, ended }
        var phase: Phase
        /// In document space. A drag can leave the canvas, and a press on the pasteboard begins outside it.
        var location: CGPoint
        var modifiers: ToolModifiers
        var pixel: IntPoint { location.intPoint }
    }

    let cursor: NSCursor
    private weak var session: EditorSession?
    private let onEvent: (Event) -> Void
    private var onEnd: (() -> Void)?
    private var monitor: Any?
    private var hover: (area: NSTrackingArea, view: NSView)?
    private var isPressed = false
    private var showsCursor = false
    private let started: Context

    /// What the picker was started for. A change of any of it ends the picker.
    private struct Context: Equatable {
        var tool: ToolID
        var layer: LayerID?
        var isInFront: Bool
        var dialog: DialogRequest.ID?

        init(_ session: EditorSession) {
            tool = session.activeToolID
            layer = session.document.activeLayerID
            isInFront = session.app.activeSession.map { $0 === session } ?? true
            dialog = session.activeDialog?.id
        }
    }

    /// Starts picking on the session's canvas, in place of any picker it has.
    init(on session: EditorSession, cursor: NSCursor = CanvasCursors.eyedropper,
         onEvent: @escaping (Event) -> Void, onEnd: @escaping () -> Void) {
        session.canvasPicker?.end()
        self.session = session
        self.cursor = cursor
        self.onEvent = onEvent
        self.onEnd = onEnd
        started = Context(session)
        session.canvasPicker = self
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .mouseMoved,
                                                              .mouseEntered, .mouseExited, .cursorUpdate, .keyDown]) { [weak self] event in
            self?.takesBeforeWindow(event) == true ? nil : event
        }
        if let canvas {
            // The canvas follows the pointer only in the key window, which it isn't in under a sheet.
            let area = NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseMoved, .mouseEnteredAndExited, .cursorUpdate],
                                      owner: HoverOwner.shared, userInfo: nil)
            canvas.addTrackingArea(area)
            hover = (area, canvas)
        }
        followContext()
        canvas?.pickerChanged()
    }

    func end() {
        guard let onEnd else { return }
        self.onEnd = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if let hover { hover.view.removeTrackingArea(hover.area) }
        hover = nil
        if showsCursor { NSCursor.arrow.set() }
        showsCursor = false
        if let session, session.canvasPicker === self { session.canvasPicker = nil }
        canvas?.pickerChanged()
        onEnd()
    }

    isolated deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
    }

    private var canvas: CanvasNSView? { session?.canvasHost as? CanvasNSView }

    /// False once the picker no longer belongs to what it was started for, and ends it then.
    private var isCurrent: Bool {
        guard onEnd != nil else { return false }
        if let session, Context(session) == started { return true }
        end()
        return false
    }

    private func followContext() {
        guard let session, onEnd != nil else { return }
        withObservationTracking {
            _ = (session.activeToolID, session.app.activeSession, session.structureRevision, session.activeDialog?.id)
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, isCurrent else { return }
                followContext()
            }
        }
    }

    // MARK: Events

    /// The canvas offers its mouse events here first. True when the event was the picker's.
    func takesMouse(_ event: NSEvent, in canvas: CanvasNSView) -> Bool {
        let phase: Event.Phase
        switch event.type {
        case .leftMouseDown:
            guard isCurrent else { return false }
            isPressed = true
            phase = .began
        case .leftMouseDragged where isPressed: phase = .moved
        case .leftMouseUp where isPressed:
            isPressed = false
            phase = .ended
        default: return false
        }
        guard let session, onEnd != nil else { return true }
        let point = canvas.convert(event.locationInWindow, from: nil)
        onEvent(Event(phase: phase, location: session.viewport.viewToDocument(point, viewSize: canvas.bounds.size),
                      modifiers: CanvasNSView.modifiers(event.modifierFlags)))
        return true
    }

    /// Escape ends the picker before the tool, a field or a dialog's Cancel button sees the key.
    func takesKey(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, event.keyCode == KeyCode.escape, isCurrent else { return false }
        end()
        return true
    }

    /// Events on their way to a window. Escape is taken from the document window and its sheet, and the mouse only where a
    /// sheet would keep it from the canvas.
    private func takesBeforeWindow(_ event: NSEvent) -> Bool {
        guard let canvas, let window = canvas.window else { return false }
        if event.type == .keyDown {
            return (event.window === window || event.window?.sheetParent === window) && takesKey(event)
        }
        guard window.attachedSheet != nil else { return false }
        switch event.type {
        case .leftMouseDown:
            return event.window === window && isOver(canvas, at: event.locationInWindow) && takesMouse(event, in: canvas)
        case .leftMouseDragged, .leftMouseUp:
            return event.window === window && takesMouse(event, in: canvas)
        default:
            let over = event.window === window && event.type != .mouseExited && isOver(canvas, at: event.locationInWindow)
            if over { cursor.set() } else if showsCursor { NSCursor.arrow.set() }
            showsCursor = over
            return false
        }
    }

    private func isOver(_ canvas: CanvasNSView, at point: CGPoint) -> Bool {
        guard !canvas.isHiddenOrHasHiddenAncestor, let content = canvas.window?.contentView else { return false }
        return content.hitTest(content.superview?.convert(point, from: nil) ?? point) === canvas
    }

    /// The tracking area makes the events; the monitor reads them.
    private final class HoverOwner: NSResponder {
        static let shared = HoverOwner()
        override func mouseMoved(with event: NSEvent) {}
        override func mouseEntered(with event: NSEvent) {}
        override func mouseExited(with event: NSEvent) {}
        override func cursorUpdate(with event: NSEvent) {}
    }
}
