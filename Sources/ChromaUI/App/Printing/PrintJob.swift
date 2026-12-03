// What AppKit draws when a document prints. AppKit asks for pages on the main thread for the panel's preview and on
// its own thread for the print itself, so everything here is free of the main actor.
import AppKit
import ChromaCore
import ChromaIO
import ChromaRender
import Synchronization

/// The operation printing on this thread. Swift declares `NSPrintOperation` for the main actor and traps when its
/// properties are read elsewhere, but AppKit keeps one current operation per thread and draws the pages on a thread of
/// its own. These public properties are therefore read through Objective-C.
nonisolated struct CurrentPrint {
    let info: NSPrintInfo
    let isPreview: Bool

    init(info: NSPrintInfo, isPreview: Bool) {
        self.info = info
        self.isPreview = isPreview
    }

    init?() {
        guard let operation = (NSPrintOperation.self as AnyObject).value(forKey: "currentOperation") as? NSObject,
              let info = operation.value(forKey: "printInfo") as? NSPrintInfo else { return nil }
        let quality = operation.value(forKey: "preferredRenderingQuality") as? Int
        self.init(info: info, isPreview: quality == NSPrintOperation.RenderingQuality.responsive.rawValue)
    }

    /// The progress sheet's Cancel sets this from the main thread, and AppKit stops at the next page.
    var isCancelled: Bool { info.jobDisposition == .cancel }
    func cancel() { info.jobDisposition = .cancel }
}

/// One print of a settled document snapshot.
nonisolated final class PrintJob: Sendable {
    /// Finer than any printer's photo resolution. A denser image is averaged down, to between this and twice it.
    static let detail: CGFloat = 600
    private static let previewSide = 2048

    let document: Document
    private struct State {
        var options: PrintOptions
        var layout: PrintLayout?
        var preview: CGImage?
        var failure: (any Error)?
    }
    private let state: Mutex<State>
    private let previewReady = DispatchGroup()

    init(_ document: Document, options: PrintOptions) {
        self.document = document
        state = Mutex(State(options: options))
    }

    var options: PrintOptions {
        get { state.withLock { $0.options } }
        set { state.withLock { $0.options = newValue } }
    }
    var layout: PrintLayout? { state.withLock { $0.layout } }
    /// What stopped the pages from being drawn.
    var failure: (any Error)? { state.withLock { $0.failure } }

    /// Lays the pages out for the paper, orientation and scale `info` holds at this moment.
    func layOut(for info: NSPrintInfo) -> PrintLayout {
        let layout = PrintLayout(document, options: options, paper: info.paperSize, printable: info.imageablePageBounds,
                                 pageScale: info.scalingFactor)
        state.withLock { $0.layout = layout }
        return layout
    }

    /// Makes the small picture the print panel shows, then calls `ready` on the main actor.
    func startPreview(ready: @escaping @MainActor @Sendable () -> Void) -> Task<Void, Never> {
        previewReady.enter()
        return Task.detached(priority: .userInitiated) { [self] in
            let pixels = try? Compositor().thumbnail(document, maxDimension: Self.previewSide)
            let image = pixels?.makeCGImage(colorSpace: document.presentationColorSpace)
            state.withLock { $0.preview = image }
            previewReady.leave()
            await ready()
        }
    }

    /// Draws one page with its bottom left corner at the context's origin. A failure cancels the print.
    func draw(page: Int, in context: CGContext, for print: CurrentPrint) {
        guard let layout, (1...layout.pageCount).contains(page), !print.isCancelled else { return }
        let (image, visible) = layout.placement(onPage: page)
        guard !visible.isEmpty else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: visible)
        context.interpolationQuality = .high
        if print.isPreview {
            // A preview that is a moment late is drawn when it arrives. Waiting this long spares most documents the blank page.
            _ = previewReady.wait(timeout: .now() + .milliseconds(250))
            if let preview = state.withLock({ $0.preview }) { context.draw(preview, in: image) }
            return
        }
        do {
            try drawPixels(of: image, visible: visible, layout: layout, in: context) { print.isCancelled }
        } catch {
            if !(error is CancellationError) { state.withLock { $0.failure = error } }
            print.cancel()
        }
    }

    private func drawPixels(of image: CGRect, visible: CGRect, layout: PrintLayout, in context: CGContext,
                            isCancelled: @escaping () -> Bool) throws {
        let size = document.size
        let x = image.width / CGFloat(size.width), y = image.height / CGFloat(size.height)
        // One extra pixel on each side lets neighboring pages interpolate across the cut.
        let left = Int(((visible.minX - image.minX) / x).rounded(.down)) - 1
        let right = Int(((visible.maxX - image.minX) / x).rounded(.up)) + 1
        let top = Int(((image.maxY - visible.maxY) / y).rounded(.down)) - 1
        let bottom = Int(((image.maxY - visible.minY) / y).rounded(.up)) + 1
        let raster = try PrintRaster(document, region: IntRect(x: left, y: top, width: right - left, height: bottom - top),
                                     reduction: max(1, Int(layout.pixelsPerInch / Self.detail)), isCancelled: isCancelled) {
            try Compositor.printSource(for: document, in: $0)
        }
        let area = raster.area
        autoreleasepool {
            context.draw(raster.image, in: CGRect(x: image.minX + CGFloat(area.x) * x, y: image.maxY - CGFloat(area.maxY) * y,
                                                  width: CGFloat(area.width) * x, height: CGFloat(area.height) * y))
        }
        try raster.checkError()
    }
}

/// The pages, side by side. It is never in a window.
final class PrintView: NSView {
    nonisolated private let job: PrintJob
    nonisolated private let laidOut: @MainActor @Sendable () -> Void

    /// `laidOut` follows each time AppKit asks for the pages, as it does when the paper or the scale changes.
    init(_ job: PrintJob, laidOut: @escaping @MainActor @Sendable () -> Void = {}) {
        self.job = job
        self.laidOut = laidOut
        // Larger than any run of pages, because the pages change while the print panel is open.
        super.init(frame: NSRect(x: 0, y: 0, width: 1e9, height: 1e5))
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("PrintView has no archive") }

    nonisolated override func knowsPageRange(_ range: NSRangePointer) -> Bool {
        guard let info = CurrentPrint()?.info else { return false }
        range.pointee = NSRange(location: 1, length: job.layOut(for: info).pageCount)
        let laidOut = self.laidOut
        Task { @MainActor in laidOut() }
        return true
    }

    nonisolated override func rectForPage(_ page: Int) -> NSRect {
        guard let paper = job.layout?.paper else { return .zero }
        return NSRect(x: CGFloat(page - 1) * paper.width, y: 0, width: paper.width, height: paper.height)
    }

    /// Each page is a whole sheet, so it starts at the sheet's corner.
    nonisolated override func locationOfPrintRect(_ rect: NSRect) -> NSPoint { .zero }

    nonisolated override func draw(_ dirtyRect: NSRect) {
        guard let print = CurrentPrint(), let context = NSGraphicsContext.current?.cgContext,
              let paper = job.layout?.paper, paper.width > 0 else { return }
        let page = Int(dirtyRect.midX / paper.width) + 1
        context.saveGState()
        defer { context.restoreGState() }
        context.translateBy(x: CGFloat(page - 1) * paper.width, y: 0)
        job.draw(page: page, in: context, for: print)
    }
}
