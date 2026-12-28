import ChromaCore

/// A tool that can hold an open transform box: Move one around layers, a path tool one around its path.
@MainActor
protocol TransformHost: Tool {
    var openBox: TransformBox? { get }
    /// The open box as the options bar shows it.
    var readout: TransformReadout { get }
    /// Carry only a current box and its previews across a change to a group's disclosure.
    func groupDisclosureDidChange(from previous: Int, to revision: Int, update: (inout Document) -> Void)
    /// Ends a box whose document has changed under it.
    func discardIfStale(_ ctx: any ToolContext)
    /// Why the open box can't take a quarter or half turn (nil: it can).
    func turnReason(_ ctx: any ToolContext) -> String?
}

/// What applying the open box would do.
package enum OpenTransform {
    /// No box is open, or it changes nothing.
    case nothing
    /// `movesSelection`: the box is around a layer's selected pixels.
    case transform(TransformRepeat, movesSelection: Bool)
    /// The box doesn't take the number in a field, and has said why.
    case refused
}

extension TransformHost {
    /// The box named `box`, if it is still the open one.
    private func openBox(_ box: UInt64, _ ctx: any ToolContext) -> TransformBox? {
        discardIfStale(ctx)
        return readout.box == box ? openBox : nil
    }

    /// Enters a number from the options bar, unless the tool already took it from the field it was typed into.
    func enter(_ value: Double, for field: TransformField, box: UInt64, _ ctx: any ToolContext) {
        guard let open = openBox(box, ctx) else { return }
        let taken = readout.taken
        forget(field)
        if let taken, taken.field == field, taken.value == value { return }
        open.set(field, to: value, in: ctx)
    }

    func typing(_ value: Double?, for field: TransformField, box: UInt64) {
        guard readout.box == box else { return }
        if let value {
            readout.typed = (field, value)
            readout.taken = nil
            readout.isRefused = false
        } else {
            forget(field)
        }
    }

    /// `field` no longer shows a number that was typed. Another one can: scrubbing a label doesn't leave it.
    private func forget(_ field: TransformField) {
        if readout.typed?.field == field { readout.typed = nil }
        if readout.taken?.field == field {
            readout.taken = nil
            readout.isRefused = false
        }
    }

    func setReference(_ anchor: Anchor, box: UInt64, _ ctx: any ToolContext) {
        guard let open = openBox(box, ctx) else { return }
        takeTyped(ctx)
        open.setReference(anchor, in: ctx)
    }

    func setWarpStyle(_ style: WarpStyle, box: UInt64, _ ctx: any ToolContext) {
        guard let open = openBox(box, ctx) else { return }
        takeTyped(ctx)
        open.setWarpStyle(style, in: ctx)
    }

    /// A number still in its field was typed for the box as it is, so it goes in before the box is dragged, turned or
    /// applied. The field enters it again when it is left. False when the box refuses it, and then nothing tries it again:
    /// by the time the field is left, the box or its options may take a number that the person was told doesn't work.
    @discardableResult
    func takeTyped(_ ctx: any ToolContext) -> Bool {
        guard let openBox, let typed = readout.typed else { return true }
        readout.typed = nil
        readout.taken = typed
        readout.isRefused = !openBox.set(typed.field, to: typed.value, in: ctx)
        return !readout.isRefused
    }

    /// What applying the open box would do, with a number still in its field taken in. It is refused for as long as the
    /// field shows a number that the box didn't take.
    func openTransform(_ ctx: any ToolContext) -> OpenTransform {
        discardIfStale(ctx)
        if readout.isRefused {
            ctx.showMessage("The box can't take the number in the options bar. Change it, or press Escape there.")
            return .refused
        }
        guard takeTyped(ctx) else { return .refused }
        guard let openBox, openBox.changed,
              let operation = openBox.repeatOperation(interpolation: ctx.options.selection.interpolation) else { return .nothing }
        return .transform(operation, movesSelection: openBox.movesSelection)
    }

    /// Turns the pending box and consumes any mouse-up from the previous drag.
    func turnTransform(_ turn: LayerTurn, in ctx: any ToolContext) -> Bool {
        discardIfStale(ctx)
        guard let openBox else { return false }
        takeTyped(ctx)
        if let reason = turnReason(ctx) { ctx.showMessage(reason) } else { openBox.turn(turn, in: ctx) }
        return true
    }
}
