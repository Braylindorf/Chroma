// The live canvas at the top of File ▸ New: the document's real proportions and background, measured in its own
// unit. Dragging an edge or the corner resizes it; the Width and Height fields do the same from the keyboard.
import AppKit
import ChromaCore
import SwiftUI

struct NewDocumentStage: View {
    /// The settings being shown. Only its size, unit, resolution and background matter here.
    let document: DocumentTemplate
    let colors: InterfaceColors
    /// Writes a size in pixels (fractional, as `DocumentTemplate` keeps it).
    let resize: (CGSize) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The scale stays put during a drag, so the edge follows the pointer; the canvas fits itself again after it.
    @State private var drag: (start: CGSize, scale: CGFloat)?

    /// Room around the canvas for the title above it and the measurements beside and below it.
    private static let margins = EdgeInsets(top: 68, leading: 96, bottom: 48, trailing: 96)
    /// How much of that room a canvas takes at rest. The rest is there to drag into.
    private static let restingFill: CGFloat = 0.84
    nonisolated private static let measureGap: CGFloat = 12

    private var size: CGSize { CGSize(width: document.exactWidth, height: document.exactHeight) }

    var body: some View {
        let summary = NewDocumentSummary(document)
        GeometryReader { proxy in
            let room = CGSize(width: max(1, proxy.size.width - Self.margins.leading - Self.margins.trailing),
                              height: max(1, proxy.size.height - Self.margins.top - Self.margins.bottom))
            let scale = drag?.scale ?? min(room.width / size.width, room.height / size.height) * Self.restingFill
            let shown = CGSize(width: max(3, size.width * scale), height: max(3, size.height * scale))
            canvas(shown, scale: scale, room: room)
                .position(x: Self.margins.leading + room.width / 2, y: Self.margins.top + room.height / 2)
                .animation(reduceMotion || drag != nil ? nil : Theme.ease(Theme.dur3), value: shown)
        }
        .overlay(alignment: .topLeading) {
            VStack(alignment: .leading, spacing: 2) {
                Text("New Document").font(Theme.textLargeTitle).accessibilityAddTraits(.isHeader)
                Text(verbatim: summary.text).font(Theme.textData).lineLimit(1).truncationMode(.middle)
                    .accessibilityLabel(summary.spoken)
            }
            .foregroundStyle(Theme.onArtwork)
            .padding(.horizontal, Theme.space5).padding(.top, Theme.space4 + 2)
        }
        .background { StageArtwork() }
        .clipped()
    }

    private func canvas(_ shown: CGSize, scale: CGFloat, room: CGSize) -> some View {
        CanvasFill(background: document.background, custom: document.customBackground, colors: colors)
            .frame(width: shown.width, height: shown.height)
            .shadow(color: Theme.artworkShade.opacity(0.45), radius: 18, y: 8)
            .overlay(alignment: .bottom) { measure(.horizontal, shown).offset(y: Self.measureGap + 26) }
            .overlay(alignment: .trailing) {
                // Starts at the canvas's edge whatever the number's width.
                measure(.vertical, shown).fixedSize(horizontal: true, vertical: false)
                    .alignmentGuide(.trailing) { $0[.leading] - Self.measureGap }
            }
            .overlay { handles(shown, scale: scale, room: room) }
            .accessibilityHidden(true)
    }

    // MARK: Measurements

    private func measure(_ axis: Axis, _ shown: CGSize) -> some View {
        let unit = document.unit
        let value = unit.fromPixels(axis == .horizontal ? size.width : size.height, resolution: document.resolution, reference: 0)
        let text = Text(verbatim: "\(NumberText.format(value, precision: unit.fieldPrecision)) \(unit.suffix)")
            .font(Theme.textData).foregroundStyle(Theme.onArtwork).fixedSize()
            .contentTransition(.numericText())
            // The paint behind can be bright.
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(Theme.artworkShade.opacity(0.45), in: Capsule())
        let line = MeasureLine(axis: axis).stroke(Theme.onArtwork.opacity(0.7), lineWidth: 1)
        return Group {
            if axis == .horizontal {
                VStack(spacing: 2) {
                    line.frame(width: shown.width, height: 7)
                    text.frame(height: 17)
                }
                .frame(width: shown.width, height: 26)
            } else {
                HStack(spacing: Theme.space1) {
                    line.frame(width: 7, height: shown.height)
                    text
                }
            }
        }
    }

    // MARK: Resizing

    private func handles(_ shown: CGSize, scale: CGFloat, room: CGSize) -> some View {
        // A canvas is centered, so each side moves half of the change. Both sides of an axis can be dragged.
        ZStack {
            ForEach(CanvasEdge.allCases, id: \.self) { edge in
                let grab = edge.grab(shown)
                Color.clear
                    .frame(width: grab.width, height: grab.height)
                    .contentShape(Rectangle())
                    .pointerStyle(.frameResize(position: edge.position))
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                        .onChanged { g in
                            let from = drag ?? (size, scale)
                            if drag == nil { drag = from }
                            let limit = CGSize(width: max(from.start.width, room.width / from.scale),
                                               height: max(from.start.height, room.height / from.scale))
                            resize(CanvasResize(start: from.start, scale: from.scale, unit: document.unit, resolution: document.resolution)
                                .size(dragging: edge, by: g.translation, limit: limit,
                                      keepsProportions: NSEvent.modifierFlags.contains(.shift)))
                        }
                        .onEnded { _ in drag = nil })
                    .position(x: shown.width * (1 + CGFloat(edge.x)) / 2, y: shown.height * (1 + CGFloat(edge.y)) / 2)
                    .help("Drag to resize. Hold ⇧ to keep the proportions.")
            }
            // Corner knobs say the canvas can be dragged.
            ForEach(CanvasEdge.corners, id: \.self) { edge in
                Circle().fill(Theme.onArtwork)
                    .overlay(Circle().strokeBorder(Theme.artworkShade.opacity(0.5), lineWidth: 1))
                    .frame(width: 9, height: 9)
                    .position(x: shown.width * (1 + CGFloat(edge.x)) / 2, y: shown.height * (1 + CGFloat(edge.y)) / 2)
                    .allowsHitTesting(false)
            }
        }
    }
}

/// The side or corner of the canvas being dragged: -1, 0 or 1 on each axis, with y down.
struct CanvasEdge: Hashable, CaseIterable {
    var x: Int
    var y: Int

    static let corners = [CanvasEdge(x: -1, y: -1), CanvasEdge(x: 1, y: -1), CanvasEdge(x: -1, y: 1), CanvasEdge(x: 1, y: 1)]
    /// Corners last, so they win where they overlap a side.
    static let allCases = [CanvasEdge(x: -1, y: 0), CanvasEdge(x: 1, y: 0), CanvasEdge(x: 0, y: -1), CanvasEdge(x: 0, y: 1)] + corners

    fileprivate var position: FrameResizePosition {
        switch (x, y) {
        case (-1, -1): .topLeading
        case (1, -1): .topTrailing
        case (-1, 1): .bottomLeading
        case (1, 1): .bottomTrailing
        case (-1, _): .leading
        case (1, _): .trailing
        case (_, -1): .top
        default: .bottom
        }
    }

    /// The area that takes the drag.
    fileprivate func grab(_ canvas: CGSize) -> CGSize {
        let reach: CGFloat = 16
        return CGSize(width: x == 0 ? canvas.width : reach, height: y == 0 ? canvas.height : reach)
    }
}

/// Turns a drag on the canvas into a document size: round numbers in the document's own unit, at a step that
/// suits how far the canvas is zoomed out.
struct CanvasResize {
    /// Fractional pixels.
    let start: CGSize
    /// Points per pixel.
    let scale: CGFloat
    let unit: LengthUnit
    let resolution: Double

    func size(dragging edge: CanvasEdge, by move: CGSize, limit: CGSize, keepsProportions: Bool) -> CGSize {
        let w = start.width + 2 * CGFloat(edge.x) * move.width / scale
        let h = start.height + 2 * CGFloat(edge.y) * move.height / scale
        guard keepsProportions else {
            return CGSize(width: edge.x == 0 ? start.width : snap(w, max: limit.width),
                          height: edge.y == 0 ? start.height : snap(h, max: limit.height))
        }
        // The axis that moved furthest leads. The other follows exactly, so the proportions hold.
        let sx = w / start.width, sy = h / start.height
        let widthLeads = edge.y == 0 || (edge.x != 0 && abs(sx - 1) >= abs(sy - 1))
        let most = min(limit.width / start.width, limit.height / start.height)
        if widthLeads {
            let width = snap(w, max: start.width * most)
            return CGSize(width: width, height: clamp(start.height * width / start.width, 1, maxDocumentSide))
        }
        let height = snap(h, max: start.height * most)
        return CGSize(width: clamp(start.width * height / start.height, 1, maxDocumentSide), height: height)
    }

    /// The smallest round step in `unit` that is at least what one point of dragging covers.
    var step: Double {
        let perPoint = unit.fromPixels(2 / scale, resolution: resolution, reference: 0)
        let decade = pow(10, (log10(max(perPoint, 1e-6))).rounded(.down))
        let round = [1, unit == .pixels ? 2 : 2.5, 5, 10].first { $0 * decade >= perPoint * 0.999 } ?? 10
        return max(round * decade, unit == .pixels ? 1 : pow(10, -Double(unit.fieldPrecision)))
    }

    private func snap(_ pixels: CGFloat, max limit: CGFloat) -> CGFloat {
        let value = unit.fromPixels(pixels, resolution: resolution, reference: 0)
        let most = unit.fromPixels(min(limit, maxDocumentSide), resolution: resolution, reference: 0)
        let steps = (min(value, most) / step).rounded()
        let snapped = NumberText.quantize(max(steps, 1) * step, precision: unit.fieldPrecision)
        return clamp(unit.toPixels(snapped, resolution: resolution, reference: 0), 1, maxDocumentSide)
    }
}

/// The background a new document starts with, as its canvas will show it.
struct CanvasFill: View {
    let background: NewDocumentBackground
    let custom: RGBA
    let colors: InterfaceColors
    var cell: CGFloat = 8

    var body: some View {
        switch background {
        case .white: Color.white
        case .black: Color.black
        case .custom: colors.opaquePreview(custom)
        case .transparent: Checkerboard(cell: cell)
        }
    }
}

/// A dimension line with a tick at each end.
private nonisolated struct MeasureLine: Shape {
    let axis: Axis

    func path(in r: CGRect) -> Path {
        var p = Path()
        if axis == .horizontal {
            p.move(to: CGPoint(x: r.minX + 0.5, y: r.minY)); p.addLine(to: CGPoint(x: r.minX + 0.5, y: r.maxY))
            p.move(to: CGPoint(x: r.maxX - 0.5, y: r.minY)); p.addLine(to: CGPoint(x: r.maxX - 0.5, y: r.maxY))
            p.move(to: CGPoint(x: r.minX, y: r.midY)); p.addLine(to: CGPoint(x: r.maxX, y: r.midY))
        } else {
            p.move(to: CGPoint(x: r.minX, y: r.minY + 0.5)); p.addLine(to: CGPoint(x: r.maxX, y: r.minY + 0.5))
            p.move(to: CGPoint(x: r.minX, y: r.maxY - 0.5)); p.addLine(to: CGPoint(x: r.maxX, y: r.maxY - 0.5))
            p.move(to: CGPoint(x: r.midX, y: r.minY)); p.addLine(to: CGPoint(x: r.midX, y: r.maxY))
        }
        return p
    }
}

/// The quiet side of the Start window's painting, shaded so white text and any canvas color read on it.
private struct StageArtwork: View {
    var body: some View {
        Theme.artworkShade
            .overlay {
                GeometryReader { proxy in
                    if let artwork = StartBanner.artwork {
                        let aspect = artwork.size.width / max(artwork.size.height, 1)
                        let height = max(proxy.size.height, proxy.size.width / aspect) * 1.25
                        Image(nsImage: artwork).resizable().interpolation(.high)
                            .frame(width: height * aspect, height: height)
                            .offset(y: proxy.size.height - height)
                    }
                }
            }
            .overlay {
                LinearGradient(colors: [Theme.artworkShade.opacity(0.5), Theme.artworkShade.opacity(0.3)],
                               startPoint: .top, endPoint: .bottom)
            }
            .accessibilityHidden(true)
    }
}
