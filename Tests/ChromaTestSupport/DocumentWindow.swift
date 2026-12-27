import AppKit
@testable import ChromaUI
import Foundation

/// A session's own closable window, away from the screen. It answers the questions the app asks as sheets.
@MainActor package final class DocumentWindow {
    package let window: NSWindow
    private var closeObserver: (any NSObjectProtocol)?
    package private(set) var closes = 0

    package init(_ session: EditorSession) {
        _ = NSApplication.shared
        MainRunLoop.keepRunning()
        window = NSWindow(contentRect: NSRect(x: -6000, y: 0, width: 500, height: 300),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        SessionWindows.shared.register(window, for: session)
        closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window,
                                                               queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.closes += 1 }
        }
    }

    /// The texts of the question on screen, joined, or nil without one.
    package var question: String? {
        func labels(_ view: NSView) -> [String] {
            ((view as? NSTextField).map { [$0.stringValue] } ?? []) + view.subviews.flatMap(labels)
        }
        return window.attachedSheet?.contentView.map { labels($0).joined(separator: "\n") }
    }

    package var asksToSave: Bool { question?.contains("Do you want to save the changes") == true }

    package func answer(_ response: NSApplication.ModalResponse) {
        if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: response) }
    }

    package func close() {
        for sheet in window.sheets { window.endSheet(sheet) }
        if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
        SessionWindows.shared.unregister(window)
        if closes == 0 { window.close() }
    }
}
