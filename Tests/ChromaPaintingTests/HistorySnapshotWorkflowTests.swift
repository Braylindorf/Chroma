import AppKit
import ChromaCore
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import Foundation
import Observation
import Testing

/// Snapshots and new documents from a recorded state, through the session with real tools, in every color mode.
@MainActor
@Suite(.serialized) struct HistorySnapshotWorkflowTests {
    enum Kind: String, CaseIterable, CustomTestStringConvertible {
        case rgb8, rgb16, rgb32, gray8, gray16, lab8, lab16, cmyk8, cmyk16
        var testDescription: String { rawValue }
        var mode: ColorMode {
            switch self { case .rgb8, .rgb16, .rgb32: .rgb; case .gray8, .gray16: .grayscale; case .lab8, .lab16: .lab; case .cmyk8, .cmyk16: .cmyk }
        }
        var depth: BitDepth {
            switch self { case .rgb8, .gray8, .lab8, .cmyk8: .eight; case .rgb16, .gray16, .lab16, .cmyk16: .sixteen; case .rgb32: .thirtyTwo }
        }
    }

    /// A 300×200 document with a masked layer "Paint" above the background, a selection-free canvas and one guide.
    private func session(_ kind: Kind, in shared: AppModel? = nil) throws -> EditorSession {
        let app = shared ?? AppModel()
        app.openWindow = nil
        app.profileLibrary = ProfileLibrary(settings: ColorSettings(defaults: TestDefaults.make("snapshots")), files: [])
        app.foregroundColor = .black
        let spec = NewDocumentSpec(name: "Poster", size: IntSize(width: 300, height: 200), resolution: 144,
                                   workingProfile: kind.mode == .grayscale ? .genericGray() : .sRGB, background: .white,
                                   colorMode: kind.mode, bitDepth: kind.depth, pixelAspectRatio: .square)
        let s = kind.mode == .cmyk ? try app.createInkDocument(spec, profile: .generic()) : app.createDocument(spec)
        #expect(s.document.colorMode == kind.mode && s.document.bitDepth == kind.depth)
        s.addGuide(.vertical, at: 30)
        s.newLayer()
        s.setActiveTool(.pencil)
        s.options.paint.pencil.diameter = 9
        stroke(s, y: 40)
        s.setActiveTool(.brush)
        s.options.paint.brush.diameter = 11
        s.endPendingToolEdits()
        #expect(s.history.current.name == "Pencil Tool" && s.statusMessage == nil)
        return s
    }

    private func event(_ x: Double, _ y: Double) -> ToolEvent { ToolEvent(location: CGPoint(x: x, y: y)) }

    private func press(_ s: EditorSession, y: Double) {
        s.activeTool.mouseDown(event(40, y), s)
        for x in stride(from: 50.0, through: 270, by: 10) { s.activeTool.mouseDragged(event(x, y), s) }
    }
    private func stroke(_ s: EditorSession, y: Double) {
        press(s, y: y)
        s.activeTool.mouseUp(event(270, y), s)
    }
    /// A stroke whose pixels a worker is still painting: released, and not yet a step.
    private func releaseStroke(_ s: EditorSession) {
        let diameter = s.options.paint.brush.diameter
        s.options.paint.brush.diameter = 240
        stroke(s, y: 150)
        s.options.paint.brush.diameter = diameter
        #expect(s.activeTool.hasPendingState, "the stroke is a step already")
    }
    private func paint(_ s: EditorSession, y: Double) {
        stroke(s, y: y)
        s.endPendingToolEdits()
    }
    private func names(_ s: EditorSession) -> [String] { s.history.entries.map(\.name) }

    // MARK: Taking and restoring

    @Test(arguments: Kind.allCases) func restoringIsOneStepThatUndoTakesBack(_ kind: Kind) throws {
        let s = try session(kind)
        let kept = Print(s.document)
        let id = s.takeSnapshot()
        #expect(s.snapshots.all.map(\.name) == ["Snapshot 1"])
        let steps = names(s)
        s.restoreSnapshot(id)
        #expect(names(s) == steps, "the document is already in that state")

        paint(s, y: 90)
        let painted = Print(s.document)
        #expect(painted != kept)
        s.viewport.zoom = 3
        let view = s.viewport
        s.restoreSnapshot(id)
        #expect(names(s) == steps + ["Brush Tool", "Restore Snapshot 1"])
        #expect(Print(s.document) == kept && Print(s.committedDocument) == kept && s.viewport == view)
        s.restoreSnapshot(id)
        #expect(s.history.current.name == "Restore Snapshot 1" && names(s).count == steps.count + 2, "restoring again changes nothing")

        s.undo()
        #expect(Print(s.document) == painted)
        s.redo()
        #expect(Print(s.document) == kept)
        // Painting on the restored state leaves the snapshot alone.
        paint(s, y: 150)
        s.revert()
        #expect(Print(s.document) != kept)
        #expect(s.snapshots[id].map { Print($0.document) } == kept)
        s.undo()
        s.restoreSnapshot(id)
        #expect(Print(s.document) == kept && s.history.current.name == "Restore Snapshot 1" && s.history.canRedo, "undone back to it: nothing to do")
    }

    /// The history keeps 60 steps. A snapshot outlasts them, and takes nothing from them.
    @Test(arguments: [Kind.rgb8, .cmyk16]) func aSnapshotOutlastsTheSteps(_ kind: Kind) throws {
        let s = try session(kind)
        let kept = Print(s.document), id = s.takeSnapshot(), state = s.history.current.id
        for i in 0..<70 { s.addGuide(.horizontal, at: Double(i)) }
        paint(s, y: 120)
        #expect(s.history.entries.count == s.history.limit && !s.history.entries.contains { $0.id == state })
        let late = Print(s.document)
        s.restoreSnapshot(id)
        #expect(Print(s.document) == kept && s.history.entries.count == s.history.limit)
        s.undo()
        #expect(Print(s.document) == late)
    }

    @Test(arguments: [Kind.rgb8, .rgb32, .cmyk8]) func takingOneCopiesNoPixelsAndDeletingItFreesWhatOnlyItHeld(_ kind: Kind) throws {
        let s = try session(kind)
        let before = Storages(s.document)
        let id = s.takeSnapshot()
        #expect(before.count > 1)
        #expect(s.snapshots[id].map { Storages($0.document) } == before && Storages(s.document) == before, "the same tiles, not copies")
        weak var held = s.document.activeLayer.flatMap(Storages.first(of:))
        #expect(held != nil)
        // The stroke writes that tile, and 60 more steps push the old one out of the history.
        for y in [10, 190] { paint(s, y: Double(y)) }
        for i in 0..<70 { s.addGuide(.horizontal, at: Double(i)) }
        s.compositeCache = nil
        #expect(held != nil)
        s.deleteSnapshot(id)
        #expect(held == nil)
        #expect(s.snapshots.isEmpty)
        s.restoreSnapshot(id)
        s.renameSnapshot(id, to: "Gone")
        #expect(s.newDocument(from: .snapshot(id)) == nil && s.history.current.name == "New Guide", "a deleted snapshot can't act")
    }

    @Test func theEditedMarkFollowsTheStepAsForAnyOther() throws {
        let s = try session(.rgb8)
        s.markSavedAtCurrentState()
        let id = s.takeSnapshot()
        #expect(!s.isDirty, "taking a snapshot edits nothing")
        paint(s, y: 90)
        s.restoreSnapshot(id)
        #expect(s.isDirty)
        s.undo()
        s.undo()
        #expect(!s.isDirty)
        s.redo()
        s.redo()
        s.markSavedAtCurrentState()
        #expect(!s.isDirty)
        // A live edit after restoring goes back to the restored state.
        let restored = Print(s.document)
        press(s, y: 130)
        s.activeTool.cancelPending(s)
        s.revert()
        #expect(Print(s.document) == restored)
    }

    /// A step writes nothing the snapshot rows read, and a snapshot nothing the step rows read.
    @Test func stepsAndSnapshotRowsDontRenderEachOther() throws {
        let s = try session(.rgb8)
        func writes(_ read: @escaping @MainActor () -> Void, _ body: () -> Void) -> Bool {
            let flag = Flag()
            withObservationTracking { read() } onChange: { flag.set() }
            body()
            return flag.value
        }
        let rows: @MainActor () -> Void = { _ = s.snapshots.all }
        let steps: @MainActor () -> Void = { _ = s.historyRevision; _ = s.structureRevision; _ = s.menuFacts }
        var id: UUID?
        #expect(writes(rows) { id = s.takeSnapshot() })
        let snapshot = try #require(id)
        #expect(!writes(rows) { paint(s, y: 90) })
        #expect(!writes(rows) { s.restoreSnapshot(snapshot); s.undo(); s.redo(); s.jumpToHistory(0) })
        #expect(!writes(rows) { s.renameSnapshot(snapshot, to: "Snapshot 1 ") }, "the name it has")
        #expect(!writes(steps) { s.renameSnapshot(snapshot, to: "First"); s.takeSnapshot(); s.deleteSnapshot(snapshot) })
    }

    // MARK: Unfinished edits

    enum Unfinished: String, CaseIterable { case unfinishedStroke, releasedStroke, typing, freeTransform, filterPreview }
    enum Command: String, CaseIterable { case take, restore, restoreCurrent, copyCurrent, copyStep, copySnapshot }

    /// Every command settles what is unfinished as `jumpToHistory` does: a released stroke becomes a step, anything else is
    /// cancelled, and nothing of it comes back afterwards.
    @Test(arguments: Kind.allCases, Unfinished.allCases) func commandsSettleUnfinishedEdits(_ kind: Kind, _ unfinished: Unfinished) throws {
        for command in Command.allCases {
            let s = try session(kind)
            let first = Print(s.document), old = s.takeSnapshot(), oldStep = s.history.current.id
            paint(s, y: 90)
            let settled = Print(s.document), current = s.takeSnapshot(), steps = names(s)
            let label = Comment(rawValue: "\(kind.rawValue), \(unfinished.rawValue), \(command.rawValue)")

            let editor = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
            var controller: InlineTextEditorController?
            switch unfinished {
            case .unfinishedStroke: press(s, y: 150)
            case .releasedStroke: releaseStroke(s)
            case .typing:
                if let reason = s.toolUnavailableReason(.text) { #expect(kind.mode == .cmyk, "\(reason)"); continue }
                s.setActiveTool(.text)
                s.activeTool.mouseDown(event(60, 150), s)
                s.activeTool.mouseUp(event(60, 150), s)
                let id = try #require(s.textEditingLayerID, label)
                controller = InlineTextEditorController(session: s, layerID: id, hostView: editor)
                controller?.insert("Draft")
            case .freeTransform:
                if kind.mode == .cmyk { #expect(s.inkReason(.freeTransform) != nil); continue }
                SelectionTools.beginFreeTransform(s)
                let move = s.tool(for: .move)
                let box = try #require(s.document.activeLayer?.raster?.contentBounds(), label)
                move.mouseDown(event(Double(box.maxX), Double(box.maxY)), s)
                move.mouseDragged(event(Double(box.maxX) + 20, Double(box.maxY) + 30), s)
                move.mouseUp(event(Double(box.maxX) + 20, Double(box.maxY) + 30), s)
                #expect(move.hasPendingState && s.isFreeTransforming, label)
            case .filterPreview:
                // Filters need RGBA pixels; in CMYK the preview is a live opacity change.
                let id = try #require(s.document.activeLayerID)
                s.beginPreview()
                let size = s.document.size
                try s.updatePreview { d in
                    if kind.mode == .cmyk { d.updateLayer(id) { $0.opacity = 0.4 }; return }
                    _ = try d.updateLayer(id) { layer in
                        try layer.withPixels { try s.filterEngine.apply(.gaussianBlur(radius: 4), to: &$0, canvas: size, selection: nil, mode: kind.mode) }
                    }
                }
                #expect(s.isPreviewing && Print(s.document) != settled, label)
            }

            var copy: EditorSession?
            switch command {
            case .take: s.takeSnapshot()
            case .restore: s.restoreSnapshot(old)
            case .restoreCurrent: s.restoreSnapshot(current)
            case .copyCurrent: copy = s.newDocument(from: .current)
            case .copyStep: copy = s.newDocument(from: .step(oldStep))
            case .copySnapshot: copy = s.newDocument(from: .snapshot(old))
            }

            // What the document should be now, and what was taken from it.
            let released = unfinished == .releasedStroke
            var expected = steps + (released ? ["Brush Tool"] : [])
            if command == .restore { expected.append("Restore Snapshot 1") }
            if command == .restoreCurrent, released { expected.append("Restore Snapshot 2") }
            #expect(names(s) == expected, label)
            let after = Print(s.document)
            #expect(after == Print(s.committedDocument), label)
            #expect(!s.isPreviewing && !s.isFreeTransforming && s.transformPreview == nil && s.textEditingLayerID == nil, label)
            switch command {
            case .restore: #expect(after == first, label)
            case .restoreCurrent: #expect(after == settled, label)
            default: #expect((after == settled) == !released, label)
            }
            switch command {
            case .take: #expect(s.snapshots.all.last.map { Print($0.document) } == after && s.snapshots.all.count == 3, label)
            case .restore, .restoreCurrent: break
            case .copyCurrent: #expect(copy.map { Print($0.document) } == after, label)
            case .copyStep, .copySnapshot: #expect(copy.map { Print($0.document) } == first, label)
            }

            // The rest of the gesture, and the closed editor, write nothing back.
            let tool = unfinished == .freeTransform ? s.tool(for: .move) : s.activeTool
            if unfinished == .unfinishedStroke {
                tool.mouseDragged(event(200, 170), s)
                tool.mouseUp(event(200, 170), s)
            }
            controller?.insert("!")
            controller?.end(commit: true)
            s.endPendingToolEdits()
            #expect(Print(s.document) == after && names(s) == expected, label)
            #expect(s.snapshots[old].map { Print($0.document) } == first && s.snapshots[current].map { Print($0.document) } == settled, label)
            if command == .restore {
                s.undo()
                #expect((Print(s.document) == settled) == !released, label)
            }
        }
    }

    /// Committing the released stroke drops the undone steps. The one that was chosen still opens.
    @Test func anUndoneStepOpensAfterAReleasedStrokeReplacesIt() throws {
        let s = try session(.rgb8)
        paint(s, y: 90)
        let undone = s.history.current.id, print = Print(s.document)
        s.undo()
        releaseStroke(s)
        let copy = try #require(s.newDocument(from: .step(undone)))
        #expect(Print(copy.document) == print)
        #expect(!s.history.entries.contains { $0.id == undone } && s.history.current.name == "Brush Tool")
        #expect(s.newDocument(from: .step(undone)) == nil, "gone now")
    }

    /// A stroke that commits as the list is clicked moves the steps. The one that was clicked is the one that opens.
    @Test func aJumpGoesToTheClickedStepAfterAReleasedStrokeMovesIt() throws {
        let s = try session(.rgb8)
        paint(s, y: 90)
        let undone = s.history.current.id
        s.undo()
        let index = try #require(s.history.entries.firstIndex { $0.id == undone })
        releaseStroke(s)
        s.jumpToHistory(index)
        #expect(!s.history.entries.contains { $0.id == undone } && s.history.current.name == "Brush Tool")

        while s.history.entries.count < s.history.limit { s.perform("Step") { $0.resolution += 1 } }
        let chosen = s.history.entries[10], resolution = chosen.document.resolution
        releaseStroke(s)
        s.jumpToHistory(10)
        #expect(s.history.current.id == chosen.id && s.document.resolution == resolution)
    }

    /// Image ▸ Duplicate makes a document no file holds, so closing it asks to save.
    @Test func aDuplicateCountsAsUnsaved() throws {
        let s = try session(.rgb8), open = s.app.sessions.count
        s.duplicateDocument()
        let copy = try #require(s.app.sessions.last)
        #expect(s.app.sessions.count == open + 1 && copy !== s && copy.isDirty)
        #expect(copy.history.entries.count == 1 && Print(copy.document) == Print(s.document))
        copy.markSavedAtCurrentState()
        #expect(!copy.isDirty)
    }

    // MARK: Modes

    /// Restoring across a mode or depth change leaves the window as a jump to the same state does.
    @Test(arguments: [(Kind.rgb8, ColorMode.grayscale, BitDepth.eight), (.rgb8, .rgb, .sixteen), (.rgb16, .rgb, .eight), (.rgb32, .rgb, .eight),
                      (.rgb8, .lab, .sixteen), (.rgb8, .cmyk, .eight), (.cmyk8, .rgb, .eight), (.gray8, .rgb, .eight)])
    func theWindowFollowsTheRestoredMode(_ kind: Kind, _ mode: ColorMode, _ depth: BitDepth) async throws {
        func prepared() async throws -> (EditorSession, Int, UUID) {
            let s = try session(kind)
            let id = try #require(s.document.activeLayerID)
            s.addMask(id, .revealAll)
            s.paintTarget = .mask
            let step = s.history.currentIndex, snapshot = s.takeSnapshot()
            s.changeMode(to: mode, depth: depth)
            for _ in 0..<2000 where s.isConvertingMode { try await Task.sleep(for: .milliseconds(5)) }
            try #require(s.document.colorMode == mode && s.document.bitDepth == depth, "\(s.statusMessage ?? "")")
            s.selectLayer(s.document.layers[0].id)
            return (s, step, snapshot)
        }
        let (jumped, step, _) = try await prepared(), (restored, _, snapshot) = try await prepared()
        let converted = Print(restored.document)
        jumped.jumpToHistory(step)
        restored.restoreSnapshot(snapshot)
        #expect(restored.document.colorMode == kind.mode && restored.document.bitDepth == kind.depth)
        #expect(restored.menuFacts == jumped.menuFacts)
        #expect(restored.paintTarget == jumped.paintTarget)
        #expect(restored.document.activeLayer?.name == jumped.document.activeLayer?.name && restored.layerRows.activeLayer?.name == restored.document.activeLayer?.name)
        #expect((restored.inkSwatches == nil) == (kind.mode != .cmyk))
        for tool in ToolID.allCases { #expect(restored.toolUnavailableReason(tool) == jumped.toolUnavailableReason(tool)) }
        #expect(Print(restored.document).pixels == Print(jumped.document).pixels)
        // The tools of the restored mode work, and undo goes back across the change.
        let before = Print(restored.document)
        paint(restored, y: 170)
        #expect(Print(restored.document) != before && restored.history.current.name == "Brush Tool")
        restored.undo()
        restored.undo()
        #expect(Print(restored.document).pixels == converted.pixels && restored.document.colorMode == mode)
    }

    /// The pixel aspect ratio and paint inks belong to the window, not to the step.
    @Test func restoringKeepsTheAspectRatioAndInks() throws {
        let s = try session(.cmyk16)
        let id = s.takeSnapshot(), step = s.history.current.id
        let wide = try #require(PixelAspectRatio.presets.first { $0.ratio > 1 })
        let ink = CMYKSample(ink: [31, 65, 999, 19733], alpha: 65535)
        paint(s, y: 90)
        s.setSampledInk(ink, background: false)
        s.modifyWithoutHistory { $0.pixelAspectRatio = wide }
        s.restoreSnapshot(id)
        #expect(s.document.foregroundInk == ink && s.document.pixelAspectRatio == wide)
        let copy = try #require(s.newDocument(from: .step(step)))
        #expect(copy.document.foregroundInk == ink && copy.document.pixelAspectRatio == wide, "a copy of a step looks as the step does here")
    }

    // MARK: New documents

    @Test(arguments: Kind.allCases) func aNewDocumentIsTheSameAndSharesNoEdit(_ kind: Kind) throws {
        let app = AppModel(), s = try session(kind, in: app)
        let id = try #require(s.document.activeLayerID)
        s.addMask(id, .revealAll)
        s.perform("Select") { $0.selection = Selection(rect: IntRect(x: 20, y: 20, width: 250, height: 170), canvas: $0.size) }
        s.perform("Annotate") { d in
            d.paths = [VectorPath(name: "Saved")]
            d.colorSamplers = [ColorSampler(at: CGPoint(x: 12, y: 13))]
        }
        s.fileURL = URL(fileURLWithPath: "/tmp/Poster.chroma")
        s.markSavedAtCurrentState()
        let original = Print(s.document), steps = names(s)

        let copy = try #require(s.newDocument(from: .current))
        #expect(app.sessions.contains { $0 === copy } && copy !== s)
        #expect(copy.displayName == "Poster copy" && copy.fileURL == nil && !copy.canSaveInPlace && copy.isDirty)
        #expect(names(copy) == ["Open"] && copy.snapshots.isEmpty && !copy.undoRedo.canUndo)
        #expect(Print(copy.document) == original)
        #expect(copy.document.resolution == 144 && copy.document.guides == s.document.guides && copy.document.paths == s.document.paths)
        #expect(Storages(copy.document) == Storages(s.document), "opening it copies no pixels")
        #expect(names(s) == steps && !s.isDirty && s.displayName == "Poster", "the original is untouched")

        // Pixels, mask, selection, guides and layers, on one side and then the other.
        func edit(_ target: EditorSession, y: Double) {
            app.foregroundColor = .black
            target.setActiveTool(.brush)
            target.paintTarget = .pixels
            paint(target, y: y)
            target.paintTarget = .mask
            paint(target, y: y + 5)
            target.paintTarget = .pixels
            target.addGuide(.horizontal, at: y)
            target.perform("Select") { $0.selection = Selection(rect: IntRect(x: 0, y: 0, width: 280, height: Int(y) + 20), canvas: $0.size) }
            target.setOpacity(id, 0.5, commit: true)
        }
        edit(copy, y: 100)
        #expect(Print(s.document) == original && Print(s.history.current.document) == original)
        let edited = Print(copy.document)
        #expect(edited.pixels != original.pixels && edited.masks != original.masks && edited.rest != original.rest)
        edit(s, y: 60)
        #expect(Print(copy.document) == edited && Print(s.document) != original)
        copy.jumpToHistory(0)
        #expect(Print(copy.document) == original)
        #expect(copy.isDirty, "no step of it is in a file")
    }

    @Test func aStepOrSnapshotOpensAsItWas() throws {
        let s = try session(.rgb16)
        let early = Print(s.document), step = s.history.current.id, snapshot = s.takeSnapshot()
        paint(s, y: 90)
        s.renameSnapshot(snapshot, to: "Sketch")
        for state in [EditorSession.RecordedState.step(step), .snapshot(snapshot)] {
            let copy = try #require(s.newDocument(from: state))
            #expect(Print(copy.document) == early && copy.displayName == "Poster copy" && names(copy) == ["Open"])
        }
        #expect(s.history.current.name == "Brush Tool", "opening a step doesn't go to it")
    }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    var value: Bool { lock.withLock { fired } }
    func set() { lock.withLock { fired = true } }
}

/// A document byte for byte.
@MainActor
private struct Print: Equatable {
    var pixels: [String: Data] = [:]
    var masks: [String: Data] = [:]
    var rest: [String] = []

    init(_ d: Document) {
        for (i, layer) in d.allLayers.enumerated() {
            if let raster = layer.raster {
                for (c, tile) in raster.surface.tiles { pixels["\(i) \(c.x),\(c.y) \(raster.offset) \(raster.surface.format)"] = tile.withUnsafeBytes { Data($0) } }
            }
            if case .inks(let raster) = layer.content {
                for (c, tile) in raster.tiles { pixels["\(i) \(c.x),\(c.y) \(raster.offset) \(raster.format)"] = tile.storage.withBytes { Data($0) } }
            }
            if let mask = layer.mask {
                masks["\(i) \(mask.origin) \(mask.defaultValue)"] = mask.wordBuffer.map { $0.data.withUnsafeBytes { Data($0) } } ?? Data(mask.buffer.data)
            }
            rest.append("\(layer.id) \(layer.name) \(layer.kind) \(layer.isVisible) \(layer.opacity) \(layer.blendMode) \(layer.locks)")
            if case .text(let text, _) = layer.content { rest.append("\(text)") }
        }
        if let selection = d.selection { masks["selection"] = Data(selection.mask.data) }
        rest.append("\(d.size) \(d.resolution) \(d.colorMode) \(d.bitDepth) \(d.pixelFormat) \(d.guides) \(d.paths) \(d.colorSamplers) \(d.slices)")
        rest.append("\(d.cmykProfile.map { "\($0.digest)" } ?? "") \(d.colorProfile.digest)")
    }
}

/// The tile memory a document holds.
private struct Storages: Equatable {
    private var ids: Set<ObjectIdentifier> = []
    var count: Int { ids.count }

    init(_ d: Document) {
        for layer in d.allLayers {
            if let raster = layer.raster { ids.formUnion(raster.surface.tiles.values.map { ObjectIdentifier($0.storage) }) }
            if case .inks(let raster) = layer.content { ids.formUnion(raster.tiles.values.map { ObjectIdentifier($0.storage) }) }
        }
    }

    static func first(of layer: Layer) -> AnyObject? {
        if case .inks(let raster) = layer.content { return raster.tiles[TileCoord(x: 0, y: 0)]?.storage }
        return layer.raster?.surface.tiles[TileCoord(x: 0, y: 0)]?.storage
    }
}
