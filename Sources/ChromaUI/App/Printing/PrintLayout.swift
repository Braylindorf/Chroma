// Where a printed document lands on paper: its size, and the pages it spreads over.
import ChromaCore
import CoreGraphics

/// What the print panel's own settings ask for.
nonisolated struct PrintOptions: Equatable, Sendable {
    enum Scale: Sendable { case fit, actual }
    var scale = Scale.fit
    var centered = true
}

/// Pages run left to right, then down. Sizes are points on paper.
nonisolated struct PrintLayout: Equatable, Sendable {
    /// One direction across the paper, measured from its left or top edge.
    private struct Axis: Equatable {
        var pages = 1
        /// Where the image starts on the first page.
        var start: CGFloat
        var length: CGFloat
        /// The part of every page that shows the image.
        var window: ClosedRange<CGFloat>

        init(length: CGFloat, paper: CGFloat, printable: ClosedRange<CGFloat>, centered: Bool) {
            self.length = length
            let room = printable.upperBound - printable.lowerBound
            // Half a point of rounding is not worth a page.
            if length <= room + 0.5 {
                start = centered ? max(printable.lowerBound, min((paper - length) / 2, printable.upperBound - length))
                                 : printable.lowerBound
                window = 0...paper
            } else if length <= paper + 0.5 {
                // It fits the sheet and only its edges fall where the printer can't reach.
                start = (paper - length) / 2
                window = 0...paper
            } else {
                pages = Int(((length - 0.5) / room).rounded(.up))
                start = printable.lowerBound
                window = printable
            }
        }

        func start(onPage page: Int) -> CGFloat { start - CGFloat(page) * (window.upperBound - window.lowerBound) }
    }

    let paper: CGSize
    /// The whole image on paper.
    let imageSize: CGSize
    /// The finest detail the image has at this size, in document pixels per inch.
    let pixelsPerInch: CGFloat
    private let across: Axis, down: Axis

    var columns: Int { across.pages }
    var rows: Int { down.pages }
    var pageCount: Int { columns * rows }

    /// `printable` is the part of the paper the printer reaches, from the bottom left. `pageScale` is Page Setup's.
    init(_ document: Document, options: PrintOptions, paper: CGSize, printable: CGRect, pageScale: CGFloat = 1) {
        let sheet = CGRect(origin: .zero, size: paper)
        var printable = printable.intersection(sheet)
        if printable.width < 1 || printable.height < 1 { printable = sheet }
        let actual = Self.actualSize(of: document)
        let fit = min(printable.width / actual.width, printable.height / actual.height)
        let scale = (options.scale == .fit ? fit : 1) * (pageScale.isFinite && pageScale > 0 ? pageScale : 1)
        self.paper = paper
        imageSize = CGSize(width: actual.width * scale, height: actual.height * scale)
        pixelsPerInch = 72 * min(CGFloat(document.size.width) / imageSize.width, CGFloat(document.size.height) / imageSize.height)
        across = Axis(length: imageSize.width, paper: paper.width, printable: printable.minX...printable.maxX, centered: options.centered)
        down = Axis(length: imageSize.height, paper: paper.height,
                    printable: (paper.height - printable.maxY)...(paper.height - printable.minY), centered: options.centered)
    }

    static func resolution(of document: Document) -> Double {
        document.resolution.isFinite && document.resolution > 0 ? document.resolution : 72
    }

    static func verticalResolution(of document: Document) -> Double {
        guard let axis = document.printResolution?.vertical, axis.ppi > 0 else { return resolution(of: document) }
        return axis.ppi
    }

    /// The document at its own resolution, with the pixel shape the canvas shows.
    static func actualSize(of document: Document) -> CGSize {
        let resolution = resolution(of: document)
        let aspect = document.pixelAspectRatio.isValid ? document.pixelAspectRatio.ratio : 1
        return CGSize(width: Double(max(document.size.width, 1)) * aspect * 72 / resolution,
                      height: Double(max(document.size.height, 1)) * 72 / verticalResolution(of: document))
    }

    /// Where the whole image lies against page `page` (from 1), and the part of the page that shows it. From the bottom left.
    func placement(onPage page: Int) -> (image: CGRect, visible: CGRect) {
        let column = (page - 1) % columns, row = (page - 1) / columns
        let image = CGRect(x: across.start(onPage: column), y: paper.height - down.start(onPage: row) - imageSize.height,
                           width: imageSize.width, height: imageSize.height)
        let window = CGRect(x: across.window.lowerBound, y: paper.height - down.window.upperBound,
                            width: across.window.upperBound - across.window.lowerBound,
                            height: down.window.upperBound - down.window.lowerBound)
        return (image, image.intersection(window))
    }
}
