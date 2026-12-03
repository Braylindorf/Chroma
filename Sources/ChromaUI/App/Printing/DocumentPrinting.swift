// File ▸ Print and File ▸ Page Setup. The document prints as Export shows it: the visible composite in its own
// profile, which macOS converts for the printer. Nothing here changes the document or its history.
import AppKit
import ChromaCore
import ChromaIO

@MainActor
enum DocumentPrinting {
    /// Opens the system print panel on the document's window.
    static func print(_ s: EditorSession) {
        run(s, in: SessionWindows.shared.window(for: s))
    }

    /// Opens the system page setup panel. Its settings stay with the document until it closes.
    static func pageSetup(_ s: EditorSession) {
        if let reason = s.printReason { return s.showMessage(reason) }
        let info = printInfo(for: s)
        let layout = NSPageLayout()
        guard let window = SessionWindows.shared.window(for: s) else {
            if layout.runModal(with: info) == NSApplication.ModalResponse.OK.rawValue { s.printInfo = info }
            return
        }
        s.isPrinting = true
        layout.beginSheet(using: info, on: window) { result in
            s.isPrinting = false
            if result == .changed { s.printInfo = info }
        }
    }

    /// Prints a settled snapshot. Without panels it goes straight to the destination in `info`.
    @discardableResult
    static func run(_ s: EditorSession, in window: NSWindow?, info: NSPrintInfo? = nil, showsPanels: Bool = true,
                    completion: ((Bool) -> Void)? = nil) -> NSPrintOperation? {
        if let reason = s.printReason {
            s.showMessage(reason)
            completion?(false)
            return nil
        }
        s.endPendingToolEdits()
        let document = s.committedDocument
        do { try PrintRaster.validate(document) } catch {
            report(error, s, in: window, alert: showsPanels)
            completion?(false)
            return nil
        }
        let job = PrintJob(document, options: s.printOptions ?? s.app.printOptions)
        let accessory = showsPanels ? PrintAccessory(job) : nil
        let operation = NSPrintOperation(view: PrintView(job) { accessory?.refresh() },
                                         printInfo: wholeSheets(info ?? printInfo(for: s)))
        operation.jobTitle = s.displayName
        // The pages are drawn on a thread of their own while the app stays responsive, with a progress sheet that cancels.
        operation.canSpawnSeparateThread = true
        operation.showsPrintPanel = showsPanels
        operation.showsProgressPanel = showsPanels
        if let accessory {
            operation.printPanel.options = [.showsCopies, .showsPageRange, .showsPaperSize, .showsOrientation, .showsPreview]
            operation.printPanel.addAccessoryController(accessory)
        }
        let preview = accessory.map { accessory in job.startPreview { accessory.previewChanged() } }
        s.isPrinting = true
        let run = PrintRun { success in
            preview?.cancel()
            finish(s, job, info: operation.printInfo, success: success, in: window, alert: showsPanels)
            completion?(success)
        }
        if let window { run.start(operation, on: window) } else { run.finish(operation.run()) }
        return operation
    }

    /// Keeps the settings of a print that went ahead, and says why one failed. A cancelled print changes nothing.
    static func finish(_ s: EditorSession, _ job: PrintJob, info: NSPrintInfo, success: Bool, in window: NSWindow?, alert: Bool) {
        s.isPrinting = false
        if success {
            s.printInfo = remembered(info)
            s.printOptions = job.options
            s.app.printOptions = job.options
        } else if let failure = job.failure {
            report(failure, s, in: window, alert: alert)
        }
    }

    private static func report(_ error: any Error, _ s: EditorSession, in window: NSWindow?, alert: Bool) {
        s.showMessage("Couldn't print “\(s.displayName)”")
        if alert { ShellAlerts.show(error, title: "Couldn't print “\(s.displayName)”", in: window) }
    }

    // MARK: Print settings

    /// The document's settings, or the Mac's with the paper turned to the image's shape.
    static func printInfo(for s: EditorSession) -> NSPrintInfo {
        if let info = s.printInfo { return copy(info) }
        let info = copy(.shared)
        let size = PrintLayout.actualSize(of: s.committedDocument)
        info.orientation = size.width > size.height ? .landscape : .portrait
        return info
    }

    private static func copy(_ info: NSPrintInfo) -> NSPrintInfo { (info.copy() as? NSPrintInfo) ?? NSPrintInfo() }

    /// `PrintView` lays out whole sheets, so AppKit must neither scale, center nor inset them.
    private static func wholeSheets(_ info: NSPrintInfo) -> NSPrintInfo {
        let info = copy(info)
        info.leftMargin = 0
        info.rightMargin = 0
        info.topMargin = 0
        info.bottomMargin = 0
        info.horizontalPagination = .clip
        info.verticalPagination = .clip
        info.isHorizontallyCentered = false
        info.isVerticallyCentered = false
        return info
    }

    /// Keeps the printer, paper and quality. Where the last print went, its copies and its page range are its own.
    private static func remembered(_ info: NSPrintInfo) -> NSPrintInfo {
        let info = copy(info)
        info.jobDisposition = .spool
        let settings = info.dictionary()
        settings.removeObject(forKey: NSPrintInfo.AttributeKey.jobSavingURL)
        settings[NSPrintInfo.AttributeKey.copies] = 1
        settings[NSPrintInfo.AttributeKey.allPages] = true
        settings.removeObject(forKey: NSPrintInfo.AttributeKey.firstPage)
        settings.removeObject(forKey: NSPrintInfo.AttributeKey.lastPage)
        return info
    }
}

/// Outlives the call that starts a print, until AppKit reports how it ended from the thread that drew the pages.
private final class PrintRun: NSObject {
    private static var running: Set<PrintRun> = []
    private var completion: ((Bool) -> Void)?

    init(_ completion: @escaping (Bool) -> Void) { self.completion = completion }

    func start(_ operation: NSPrintOperation, on window: NSWindow) {
        Self.running.insert(self)
        operation.runModal(for: window, delegate: self, didRun: #selector(didRun(_:success:contextInfo:)), contextInfo: nil)
    }

    @objc nonisolated private func didRun(_ operation: NSPrintOperation, success: Bool, contextInfo: UnsafeMutableRawPointer?) {
        Task { @MainActor in finish(success) }
    }

    func finish(_ success: Bool) {
        Self.running.remove(self)
        completion?(success)
        completion = nil
    }
}
