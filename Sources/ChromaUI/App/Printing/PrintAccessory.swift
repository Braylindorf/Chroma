// Chroma's own settings in the system print panel: the scale and the position of the image.
import AppKit
import ChromaCore

final class PrintAccessory: NSViewController, @MainActor NSPrintPanelAccessorizing {
    private let job: PrintJob
    private let fit = NSButton(radioButtonWithTitle: "Scale to fit", target: nil, action: nil)
    private let actual: NSButton
    private let center = NSButton(checkboxWithTitle: "Center on page", target: nil, action: nil)
    private let summary = NSTextField(labelWithString: "")
    private let actualTitle: String

    /// The print panel watches this and draws its preview again when it changes.
    @objc private(set) dynamic var revision = 0

    init(_ job: PrintJob) {
        self.job = job
        let horizontal = PrintLayout.resolution(of: job.document)
        let vertical = PrintLayout.verticalResolution(of: job.document)
        var density = NumberText.format(horizontal, precision: 1)
        if horizontal != vertical { density += " × " + NumberText.format(vertical, precision: 1) }
        actualTitle = "Actual size (\(density) ppi)"
        actual = NSButton(radioButtonWithTitle: actualTitle, target: nil, action: nil)
        super.init(nibName: nil, bundle: nil)
        title = "Image"
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("PrintAccessory has no archive") }

    override func loadView() {
        fit.toolTip = "Make the image as large as the page allows."
        actual.toolTip = "Print at the document's resolution. A larger image continues on more pages."
        for button in [fit, actual, center] {
            button.target = self
            button.action = #selector(choose)
        }
        summary.textColor = .secondaryLabelColor
        summary.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        summary.setAccessibilityLabel("Printed size")
        let stack = NSStackView(views: [fit, actual, center, summary])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.setCustomSpacing(12, after: actual)
        stack.setCustomSpacing(12, after: center)
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 20, bottom: 12, right: 20)
        // The stack leaves its trailing inset out of its fitting width.
        NSLayoutConstraint.activate([stack.widthAnchor.constraint(greaterThanOrEqualToConstant: 320)]
            + stack.arrangedSubviews.map { $0.trailingAnchor.constraint(lessThanOrEqualTo: stack.trailingAnchor, constant: -20) })
        view = stack
        refresh()
    }

    @objc private func choose(_ sender: NSButton) {
        var options = job.options
        switch sender {
        case fit: options.scale = .fit
        case actual: options.scale = .actual
        default: options.centered = center.state == .on
        }
        guard options != job.options else { return refresh() }
        job.options = options
        if let info = representedObject as? NSPrintInfo { _ = job.layOut(for: info) }
        refresh()
        previewChanged()
    }

    func previewChanged() { revision += 1 }

    /// Shows the settings and the pages they make on the current paper.
    func refresh() {
        let options = job.options
        fit.state = options.scale == .fit ? .on : .off
        actual.state = options.scale == .actual ? .on : .off
        center.state = options.centered ? .on : .off
        guard let layout = job.layout else { return }
        let spreads = layout.columns > 1 && layout.rows > 1
        center.isEnabled = !spreads
        center.toolTip = spreads ? "The image is larger than the page in both directions." : "Place the image in the middle of the page."
        summary.stringValue = Self.describe(layout)
        preferredContentSize = view.fittingSize
    }

    /// "10 × 7.5 in on one page", or with the pages an image spreads over.
    static func describe(_ layout: PrintLayout, locale: Locale = .current) -> String {
        let metric = locale.measurementSystem != .us
        func length(_ points: CGFloat) -> String { NumberText.format(points / 72 * (metric ? 2.54 : 1), precision: 2) }
        let size = "\(length(layout.imageSize.width)) × \(length(layout.imageSize.height)) \(metric ? "cm" : "in")"
        guard layout.pageCount > 1 else { return "\(size) on one page" }
        return "\(size) on \(layout.pageCount) pages, \(layout.columns) across and \(layout.rows) down"
    }

    func keyPathsForValuesAffectingPreview() -> Set<String> { [#keyPath(revision)] }

    func localizedSummaryItems() -> [[NSPrintPanel.AccessorySummaryKey: String]] {
        let options = job.options
        return [[.itemName: "Scale", .itemDescription: options.scale == .fit ? fit.title : actualTitle],
                [.itemName: "Position", .itemDescription: options.centered ? "Centered" : "Top left"]]
    }
}
