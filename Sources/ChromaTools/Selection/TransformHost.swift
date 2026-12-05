import ChromaCore

/// A tool that can hold an open transform box: Move one around layers, a path tool one around its path.
@MainActor
protocol TransformHost: Tool {
    var openBox: TransformBox? { get }
    /// The open box as the options bar shows it.
    var readout: TransformReadout { get }
    /// Ends a box whose document has changed under it.
    func discardIfStale(_ ctx: any ToolContext)
    /// Why the open box can't take a quarter or half turn (nil: it can).
    func turnReason(_ ctx: any ToolContext) -> String?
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
        readout.typed = nil
        readout.taken = nil
        if let taken, taken.field == field, taken.value == value { return }
        open.set(field, to: value, in: ctx)
    }

    func typing(_ value: Double?, for field: TransformField, box: UInt64) {
        guard readout.box == box else { return }
        if let value {
            readout.typed = (field, value)
            readout.taken = nil
        } else if readout.typed?.field == field {
            readout.typed = nil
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
    /// applied. The field enters it again when it is left.
    func takeTyped(_ ctx: any ToolContext) {
        guard let openBox, let typed = readout.typed else { return }
        readout.typed = nil
        readout.taken = typed
        openBox.set(typed.field, to: typed.value, in: ctx)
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
