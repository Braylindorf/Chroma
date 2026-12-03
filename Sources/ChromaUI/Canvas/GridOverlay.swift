// View ▸ Grid: gridlines and subdivisions over the document, drawn by two shape layers in a view that sits
// under the tool overlay (guides and tool marks stay on top).
//
// Performance: no `draw(_:)`. A pan or zoom rebuilds two paths of only the visible lines (level of detail drops
// subdivisions, then gridlines, below 4 pt apart) and only when the transform or settings changed; nothing
// touches SwiftUI.
import AppKit
import ChromaCore
import QuartzCore

final class GridOverlayView: NSView {
    /// What the grid depends on; the paths rebuild only when it changes.
    struct Input: Equatable {
        var transform: CGAffineTransform
        var documentSize: IntSize
        var viewSize: CGSize
        var zoom: Double
        var pixelAspect: Double = 1
        var resolution: Double
        var settings: GridSettings
    }

    private let major = CAShapeLayer()
    private let minor = CAShapeLayer()
    private var input: Input?
    /// Paths built so far (tests and diagnostics).
    private(set) var rebuilds = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        for l in [minor, major] {
            l.fillColor = nil
            l.lineWidth = 1
            l.lineCap = .butt
            l.actions = ["path": NSNull(), "strokeColor": NSNull(), "lineDashPattern": NSNull(), "hidden": NSNull(),
                         "position": NSNull(), "bounds": NSNull()]
            layer?.addSublayer(l)
        }
        isHidden = true
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Major and minor line counts currently drawn (tests).
    private(set) var lineCounts = (major: 0, minor: 0)

    /// Shows the grid for `input`, or hides it (nil).
    func update(_ new: Input?) {
        guard let new else {
            if !isHidden { isHidden = true }
            input = nil
            return
        }
        if isHidden { isHidden = false }
        guard new != input else { return }
        input = new
        rebuild(new)
    }

    private func rebuild(_ i: Input) {
        let signpost = PerfSignpost.overlay.beginInterval("grid", id: PerfSignpost.overlay.makeSignpostID())
        defer { PerfSignpost.overlay.endInterval("grid", signpost) }
        rebuilds += 1
        let t = i.transform
        // Visible document rect: the view's corners mapped back (a bounding box when the view is rotated).
        let inv = t.inverted()
        let corners = [CGPoint.zero, CGPoint(x: i.viewSize.width, y: 0), CGPoint(x: 0, y: i.viewSize.height),
                       CGPoint(x: i.viewSize.width, y: i.viewSize.height)].map { $0.applying(inv) }
        let xs = corners.map(\.x), ys = corners.map(\.y)
        let visX = Double(xs.min() ?? 0)...Double(xs.max() ?? 0)
        let visY = Double(ys.min() ?? 0)...Double(ys.max() ?? 0)
        let w = Double(i.documentSize.width), h = Double(i.documentSize.height)
        let spacing = GridGeometry.spacing(i.settings, resolution: i.resolution, documentSize: i.documentSize)
        let vx = GridGeometry.lines(length: w, spacing: spacing.x, subdivisions: i.settings.subdivisions, visible: visX, zoom: i.zoom * i.pixelAspect)
        let vy = GridGeometry.lines(length: h, spacing: spacing.y, subdivisions: i.settings.subdivisions, visible: visY, zoom: i.zoom)
        // Lines span the visible part of the document only.
        let y0 = max(visY.lowerBound, 0), y1 = min(visY.upperBound, h)
        let x0 = max(visX.lowerBound, 0), x1 = min(visX.upperBound, w)
        let axisAligned = abs(t.b) < 1e-9 && abs(t.c) < 1e-9
        func align(_ p: CGPoint) -> CGPoint {
            axisAligned ? CGPoint(x: (p.x - 0.5).rounded() + 0.5, y: (p.y - 0.5).rounded() + 0.5) : p
        }
        func path(_ vertical: [Double], _ horizontal: [Double]) -> CGPath {
            let p = CGMutablePath()
            for x in vertical {
                p.move(to: align(CGPoint(x: x, y: y0).applying(t))); p.addLine(to: align(CGPoint(x: x, y: y1).applying(t)))
            }
            for y in horizontal {
                p.move(to: align(CGPoint(x: x0, y: y).applying(t))); p.addLine(to: align(CGPoint(x: x1, y: y).applying(t)))
            }
            return p
        }
        lineCounts = (vx.major.count + vy.major.count, vx.minor.count + vy.minor.count)
        major.path = path(vx.major, vy.major)
        minor.path = path(vx.minor, vy.minor)
        let dash = i.settings.style.dashPattern.map { NSNumber(value: Double($0)) }
        major.lineDashPattern = dash.isEmpty ? nil : dash
        minor.lineDashPattern = dash.isEmpty ? nil : dash
        major.strokeColor = i.settings.color.cgColor(alpha: 0.8)
        minor.strokeColor = i.settings.color.cgColor(alpha: 0.35)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let s = window?.backingScaleFactor ?? 2
        major.contentsScale = s
        minor.contentsScale = s
    }
}
