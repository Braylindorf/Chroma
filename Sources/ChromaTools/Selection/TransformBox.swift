import ChromaCore
import CoreGraphics
import Foundation

/// The box of Free Transform: its corners, handles, numbers and reference point. `FreeTransform` moves layers with it and
/// `PathTransform` a path.
@MainActor
class TransformBox {
    enum Manipulation {
        case move, rotate, handle(Int)
        /// Dragging the reference point.
        case reference
    }

    struct Drag {
        var from: CGPoint
        var quad: [CGPoint]
        var mode: Manipulation
        var numbers: TransformNumbers
        var lastEvent: ToolEvent?
        var lastShown = -Double.infinity
    }

    let source: CGRect
    /// The directions the source has no length in. It can be moved, turned and slanted there but not scaled.
    let isFlat: (x: Bool, y: Bool)
    /// Why the corners can't go where perspective puts them (nil: they can).
    let projectiveRefusal: TransformRefusal?
    var quad: [CGPoint]
    /// The corners on screen, when they trail `quad`.
    var displayedQuad: [CGPoint]?
    private(set) var mode: TransformMode
    private var quarterTurns: Int? = 0
    private(set) var drag: Drag?
    /// Snapping for the current drag (collected at mouse-down, without what is being transformed).
    var snapper: Snapper?
    var snapFeedback: SnapFeedback?
    private(set) var reference = TransformReference.center
    /// The size, angle and skew of the box. `numbers` adds where the reference point is.
    private var shape = TransformNumbers()
    private let readout: TransformReadout?

    init(source: CGRect, isFlat: (x: Bool, y: Bool) = (false, false), projectiveRefusal: TransformRefusal?,
         mode: TransformMode, readout: TransformReadout?) {
        self.source = source
        self.isFlat = isFlat
        self.projectiveRefusal = projectiveRefusal
        self.mode = mode
        self.readout = readout
        quad = source.corners
        showNumbers()
    }

    // MARK: What the box moves

    /// Puts the corners at `proposed` and shows it, or returns false and leaves them. `wholePixels` says whether samples
    /// that land on whole pixels move as they are. Nil leaves that as it is.
    @discardableResult
    func present(_ proposed: [CGPoint], wholePixels: Bool? = nil, in ctx: any ToolContext) -> Bool { false }
    /// Why `present` refused corners that map.
    func refusal(of mapping: ImageMapping) -> String { "" }
    func affine(of turn: LayerTurn) -> CGAffineTransform { turn.affine(for: quad) }
    func referenceMoved(_ ctx: any ToolContext) {}
    /// Whether the box is around selected pixels, which take the selection along.
    var movesSelection: Bool { false }
    /// Whether dragging a corner on its own is refused where perspective is. Otherwise it takes its edge along.
    var refusesDistortion: Bool { false }

    // MARK: Dragging

    var changed: Bool { !matches(quad, source.corners) }

    func setMode(_ mode: TransformMode, in ctx: any ToolContext) {
        guard mode != self.mode else { return }
        endDrag()
        self.mode = mode
    }

    /// False when the box can't go there, which it says.
    @discardableResult
    func turn(_ turn: LayerTurn, in ctx: any ToolContext) -> Bool {
        endDrag()
        let affine = affine(of: turn), proposed = quad.map { $0.applying(affine) }
        guard present(proposed, wholePixels: true, in: ctx) || matches(quad, proposed) else {
            if let mapping = ImageMapping(source: source, quad: proposed) { ctx.showMessage(refusal(of: mapping)) }
            return false
        }
        if let count = quarterTurns {
            let steps = turn == .half ? 2 : turn == .clockwise90 ? 1 : 3
            quarterTurns = (count + steps) % 4
        }
        shape.angle = TransformNumbers.turn(shape.angle + (turn == .half ? 180 : turn == .clockwise90 ? 90 : -90))
        showNumbers()
        ctx.invalidateOverlay()
        return true
    }

    func repeatOperation(interpolation: Interpolation) -> TransformRepeat? {
        switch quarterTurns {
        case 1: return .turn(.clockwise90)
        case 2: return .turn(.half)
        case 3: return .turn(.counterClockwise90)
        default:
            guard let mapping = ImageMapping(source: source, quad: quad) else { return nil }
            return TransformRepeat(source: source, mapping: mapping, interpolation: interpolation)
        }
    }

    func mouseDown(_ point: CGPoint, zoom: Double, option: Bool = false, snapper: Snapper? = nil) {
        self.snapper = snapper
        snapFeedback = nil
        let visible = displayedQuad ?? quad
        let handles = BoxHandles.points(visible)
        let mode: Manipulation
        if grabsReference(at: point, handles: handles, in: visible, zoom: zoom, option: option) {
            mode = .reference
        } else if TransformPreview.rotationHandle(for: visible, zoom: zoom).distance(to: point) * zoom <= 8 {
            mode = .rotate
        } else if let handle = BoxHandles.hit(point, among: handles, zoom: zoom), scales(handle) {
            mode = .handle(handle)
        } else {
            mode = closedPath(visible).contains(point) || isOnLine(point, handles: handles, zoom: zoom) ? .move : .rotate
        }
        drag = Drag(from: point, quad: quad, mode: mode, numbers: shape)
    }

    /// Whether a handle has a length to scale.
    private func scales(_ handle: Int) -> Bool {
        handle.isMultiple(of: 2) ? !(isFlat.x && isFlat.y) : handle == 1 || handle == 5 ? !isFlat.y : !isFlat.x
    }

    /// A flat box has no inside to press, so its line takes a press near it.
    private func isOnLine(_ point: CGPoint, handles: [CGPoint], zoom: Double) -> Bool {
        guard isFlat.x || isFlat.y else { return false }
        let a = handles[isFlat.y ? 7 : 1], line = handles[isFlat.y ? 3 : 5] - a, p = point - a
        let along = clamp((p.x * line.x + p.y * line.y) / max(line.x * line.x + line.y * line.y, 1e-12), 0, 1)
        return point.distance(to: a + line * along) * zoom <= 8
    }

    /// A press on the reference point takes it, but leaves the handles and the middle of the box what they are for.
    /// With Option it takes the point from there too, as long as the point was moved or no handle is in reach.
    private func grabsReference(at point: CGPoint, handles: [CGPoint], in quad: [CGPoint], zoom: Double, option: Bool) -> Bool {
        let reach = reference.position(in: quad).distance(to: point)
        guard reach * zoom <= 7 else { return false }
        let controls = handles + [TransformPreview.rotationHandle(for: quad, zoom: zoom)]
        let nearest = controls.map { $0.distance(to: point) }.min() ?? .infinity
        if nearest * zoom > 8 { return option || reference != .center }
        return option && reference != .center && reach <= nearest
    }

    func endDrag() {
        if drag != nil { showNumbers() }
        drag = nil
        snapper = nil
        snapFeedback = nil
    }

    func update(_ event: ToolEvent, _ ctx: any ToolContext) {
        guard let drag else { return }
        self.drag?.lastEvent = event
        let proposed: [CGPoint]
        var delta = event.location - drag.from
        let zoom = ctx.viewport.zoom
        var feedback: SnapFeedback?
        var manipulation = drag.mode
        if mode == .rotate {
            if case .reference = manipulation {
                // The point moves in every mode.
            } else if case .handle = manipulation, event.modifiers.contains(.command) || event.modifiers.contains(.option) {
                // Command deforms a handle and Option scales about the reference point.
            } else {
                manipulation = .rotate
            }
        }
        switch manipulation {
        case .reference:
            moveReference(to: event.location, snapping: !event.modifiers.disablesSnapping, ctx)
            showNumbers(at: event.timestamp)
            return
        case .move:
            if let snapper {
                if !event.modifiers.disablesSnapping {
                    delta = delta + snapper.offset(for: boundingRect(drag.quad.map { $0 + delta }), zoom: zoom)
                }
                feedback = snapper.feedback(for: boundingRect(drag.quad.map { $0 + delta }))
            }
            proposed = drag.quad.map { $0 + delta }
        case .rotate:
            let center = reference.position(in: drag.quad)
            let from = drag.from - center, to = event.location - center
            guard (from.length > 0.001 || mode == .rotate), to.length > 0.001 else { return }
            var angle = atan2(to.y, to.x) - atan2(from.y, from.x)
            if event.modifiers.contains(.shift) {
                let snap = Double.pi / 12
                let current = edgeAngle(drag.quad)
                angle = ((current + angle) / snap).rounded() * snap - current
            }
            let rotation = CGAffineTransform(rotationAngle: angle)
            proposed = drag.quad.map { center + ($0 - center).applying(rotation) }
        case .handle(let index):
            let handleOnQuad = BoxHandles.points(drag.quad)[index]
            let legacyScale = event.modifiers.contains(.shift) || event.modifiers.contains(.option)
            let deformation = event.modifiers.contains(.command) || (!legacyScale && mode != .scale)
            if let snapper, !event.modifiers.disablesSnappingControlOnly {
                // Corners snap on both axes; edge handles only along the axis they move (unrotated boxes).
                let aligned = abs(sin(edgeAngle(drag.quad))) < 1e-6
                let corner = index.isMultiple(of: 2)
                let horizontalEdge = index == 1 || index == 5
                let target = snapper.snap(handleOnQuad + delta, zoom: zoom,
                                          x: corner || (aligned && !horizontalEdge), y: corner || (aligned && horizontalEdge))
                delta = target - handleOnQuad
            }
            if deformation {
                let command = event.modifiers.contains(.command)
                let perspective = index.isMultiple(of: 2)
                    && (command ? event.modifiers.contains([.option, .shift]) : mode == .perspective)
                let corner = index.isMultiple(of: 2) && (command || mode != .skew)
                if perspective || (corner && refusesDistortion), let projectiveRefusal {
                    ctx.showMessage(projectiveRefusal.reason)
                    return
                }
                let handle = !command && mode == .skew && index.isMultiple(of: 2)
                    ? skewEdge(of: index, on: drag.quad, delta: delta) : index
                proposed = distort(drag.quad, index: handle, delta: delta, perspective: perspective)
            } else {
                proposed = scale(drag, index: index, delta: delta, modifiers: event.modifiers)
            }
        }
        if case .handle(let index) = manipulation, let snapper {
            feedback = snapper.feedback(forPoint: BoxHandles.points(proposed)[index])
        }
        if feedback != snapFeedback {
            snapFeedback = feedback
            ctx.invalidateOverlay()
        }
        if present(proposed, in: ctx) { quarterTurns = nil }
        shape = drag.numbers
        switch manipulation {
        case .move, .reference: break
        case .rotate: follow(from: drag.quad, turning: true)
        case .handle: follow(from: drag.quad, turning: false)
        }
        showNumbers(at: event.timestamp)
    }

    // MARK: Numbers and the reference point

    /// The box as numbers.
    var numbers: TransformNumbers {
        var numbers = shape
        let point = reference.position(in: quad)
        numbers.x = point.x
        numbers.y = point.y
        return numbers
    }

    private func follow(from start: [CGPoint], turning: Bool) {
        shape.follow(TransformAxes(quad), from: TransformAxes(start), of: source.size, turning: turning)
    }

    /// Shows the numbers, or during a drag at most 30 times a second.
    func showNumbers(at time: Double? = nil) {
        guard let readout else { return }
        if let time, let last = drag?.lastShown {
            guard time - last >= 1.0 / 30 else { return }
            drag?.lastShown = time
        }
        readout.show(numbers, reference, warpStyle)
    }

    var warpStyle: WarpStyle { .flat }
    /// Bends the box by a preset, where it can be bent.
    func setWarpStyle(_ style: WarpStyle, in ctx: any ToolContext) {}

    /// Changes one number and leaves the others. The corners turn, scale and skew about the reference point, so a
    /// distorted box keeps its distortion. A number the transform can't have changes nothing, says why and returns false.
    @discardableResult
    func set(_ field: TransformField, to entered: Double, in ctx: any ToolContext) -> Bool {
        guard entered.isFinite else { return false }
        endDrag()
        defer {
            showNumbers()
            ctx.invalidateOverlay()
        }
        let current = numbers, value = TransformNumbers.shown(entered, field)
        // The number on show stands for the exact one.
        guard value != TransformNumbers.shown(current[field], field) else { return true }
        var next = current
        next[field] = value
        if ctx.options.selection.linksTransformSize {
            // Each side keeps its own direction, so a flip stays on the side it was entered for.
            if field == .width { next.height *= abs(value / current.width) }
            if field == .height { next.width *= abs(value / current.height) }
        }
        guard min(abs(next.width), abs(next.height)) >= TransformNumbers.leastScale else {
            ctx.showMessage("Width and height must be at least 0.1%. A negative number flips.")
            return false
        }
        guard max(abs(next.horizontalSkew), abs(next.verticalSkew)) < 90 else {
            ctx.showMessage("A skew must be between −90° and 90°.")
            return false
        }
        let turns = changed ? quarterTurns : 0
        if field == .angle, reference == .center, let turns {
            let rest = TransformNumbers.turn(value - current.angle)
            if let exact: LayerTurn = rest == 90 ? .clockwise90 : rest == -90 ? .counterClockwise90 : rest == 180 ? .half : nil {
                quarterTurns = turns
                return turn(exact, in: ctx)
            }
        }
        let proposed = corners(next, from: current)
        let mapping = ImageMapping(source: source, quad: proposed)
        // A flip or a quarter turn that lands on whole pixels moves them as they are.
        let wholePixels = mapping.map { $0.isPixelPermutation && $0.integerTranslation == nil }
        if !present(proposed, wholePixels: wholePixels, in: ctx), !matches(quad, proposed) {
            ctx.showMessage(mapping.map(refusal) ?? "These numbers would leave nothing to see.")
            return false
        }
        shape = next
        quarterTurns = changed ? nil : 0
        return true
    }

    private func corners(_ next: TransformNumbers, from current: TransformNumbers) -> [CGPoint] {
        let point = CGPoint(x: current.x, y: current.y)
        if next.x != current.x || next.y != current.y {
            return quad.map { $0 + CGPoint(x: next.x - current.x, y: next.y - current.y) }
        }
        let old = TransformAxes(quad), new = next.axes(of: source.size)
        guard old.isParallelogram else { return quad.map { point + new.point(old.offset($0 - point)) } }
        let reference = reference.offset
        return CGRect(x: -0.5, y: -0.5, width: 1, height: 1).corners.map { point + new.point($0 - reference) }
    }

    func setReference(_ anchor: Anchor, in ctx: any ToolContext) {
        endDrag()
        place(.anchor(anchor), ctx)
        showNumbers()
    }

    /// Follows the pointer, and settles on a corner, an edge or the middle close to it unless Control is down.
    private func moveReference(to point: CGPoint, snapping: Bool, _ ctx: any ToolContext) {
        let spots = Anchor.allCases.map { ($0, TransformReference.anchor($0).position(in: quad).distance(to: point)) }
        if snapping, let near = spots.min(by: { $0.1 < $1.1 }), near.1 * ctx.viewport.zoom <= 7 {
            place(.anchor(near.0), ctx)
        } else {
            place(.free(TransformAxes(quad).offset(point - quad.reduce(.zero, +) * 0.25)), ctx)
        }
    }

    private func place(_ next: TransformReference, _ ctx: any ToolContext) {
        guard next != reference else { return }
        reference = next
        referenceMoved(ctx)
        ctx.invalidateOverlay()
    }

    func modifiersChanged(_ modifiers: ToolModifiers, _ ctx: any ToolContext) {
        guard var event = drag?.lastEvent else { return }
        event.modifiers = modifiers
        update(event, ctx)
    }

    func matches(_ a: [CGPoint], _ b: [CGPoint]) -> Bool {
        zip(a, b).allSatisfy { $0.distance(to: $1) < 1e-8 }
    }

    func overlay(zoom: Double) -> [OverlayItem] {
        let quad = displayedQuad ?? quad
        let handles = BoxHandles.points(quad)
        let rotation = TransformPreview.rotationHandle(for: quad, zoom: zoom)
        let width = quad[0].distance(to: quad[1])
        let height = quad[0].distance(to: quad[3])
        return [
            .path(closedPath(quad), .solid), .line(from: handles[1], to: rotation, .solid),
            .handles(handles + [rotation]),
            .crosshair(reference.position(in: quad)),
            .label(geometryLabel(CGSize(width: width, height: height), angle: edgeAngle(quad)), at: quad[2])
        ]
    }

    private func edgeAngle(_ quad: [CGPoint]) -> Double {
        let edge = quad[1] - quad[0]
        return atan2(edge.y, edge.x)
    }

    private func scale(_ drag: Drag, index: Int, delta: CGPoint, modifiers: ToolModifiers) -> [CGPoint] {
        guard let map = ImageMapping(source: source, quad: drag.quad) else { return drag.quad }
        let rect = source
        let corners = rect.corners
        let handles = BoxHandles.points(corners)
        let start = handles[index]
        let anchor = modifiers.contains(.option) ? reference.source(in: rect, quad: drag.quad, mapping: map)
            : handles[(index + 4) % 8]
        let handleOnQuad = BoxHandles.points(drag.quad)[index]
        let target = handleOnQuad + delta
        let a = map.sourcePoint(handleOnQuad.x, handleOnQuad.y)
        let b = map.sourcePoint(target.x, target.y)
        let p = start + CGPoint(x: b.x - a.x, y: b.y - a.y)
        let corner = index.isMultiple(of: 2)
        // A handle level with the point it scales from can't scale that way, nor a side with no length.
        let moveX = (corner || index == 3 || index == 7) && !isFlat.x && abs(start.x - anchor.x) > 1e-6 * rect.width
        let moveY = (corner || index == 1 || index == 5) && !isFlat.y && abs(start.y - anchor.y) > 1e-6 * rect.height
        guard moveX || moveY else { return drag.quad }
        var sx = moveX ? (p.x - anchor.x) / (start.x - anchor.x) : 1
        var sy = moveY ? (p.y - anchor.y) / (start.y - anchor.y) : 1
        if corner != modifiers.contains(.shift) {
            if corner {
                let magnitude = abs(sx - 1) >= abs(sy - 1) ? abs(sx) : abs(sy)
                sx = sx < 0 ? -magnitude : magnitude
                sy = sy < 0 ? -magnitude : magnitude
            } else if moveX {
                sy = abs(sx)
            } else {
                sx = abs(sy)
            }
        }
        // Handles can cross the opposite edge, but the exact zero-scale position is singular.
        if abs(sx) < 0.001 || abs(sy) < 0.001 { return drag.quad }
        return corners.map { map.point(CGPoint(x: anchor.x + ($0.x - anchor.x) * sx,
                                              y: anchor.y + ($0.y - anchor.y) * sy)) }
    }

    private func skewEdge(of index: Int, on quad: [CGPoint], delta: CGPoint) -> Int {
        let corner = index / 2
        let forward = quad[(corner + 1) % 4] - quad[corner]
        let backward = quad[(corner + 3) % 4] - quad[corner]
        // Only the ends of a flat box slant it.
        if isFlat.x || isFlat.y { return corner.isMultiple(of: 2) == isFlat.x ? (index + 1) % 8 : (index + 7) % 8 }
        let alongForward = abs(delta.x * forward.x + delta.y * forward.y) / forward.length
        let alongBackward = abs(delta.x * backward.x + delta.y * backward.y) / backward.length
        return alongForward >= alongBackward ? (index + 1) % 8 : (index + 7) % 8
    }

    private func distort(_ original: [CGPoint], index: Int, delta: CGPoint, perspective: Bool) -> [CGPoint] {
        var out = original
        let corner = index / 2
        let next = (corner + 1) % 4
        if !index.isMultiple(of: 2) {
            let edge = original[next] - original[corner]
            let unit = edge * (1 / max(edge.length, 1e-9))
            let skew = unit * (delta.x * unit.x + delta.y * unit.y)
            out[corner] = out[corner] + skew
            out[next] = out[next] + skew
        } else if projectiveRefusal != nil {
            out[corner] = out[corner] + delta
            out[next] = out[next] + delta
        } else if perspective {
            // Move the two corners of the nearer edge symmetrically, along that edge.
            let side = abs(delta.x) >= abs(delta.y) ? corner ^ 1 : corner ^ 3
            let edge = original[corner] - original[side]
            let unit = edge * (1 / max(edge.length, 1e-9))
            let amount = delta.x * unit.x + delta.y * unit.y
            out[corner] = out[corner] + unit * amount
            out[side] = out[side] - unit * amount
        } else {
            out[corner] = out[corner] + delta
        }
        return out
    }
}
