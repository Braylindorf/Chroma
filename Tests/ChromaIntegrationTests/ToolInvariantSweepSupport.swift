import ChromaCore
import ChromaRender
import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Foundation
import Testing

// MARK: - Target Fixtures

/// Every document/layer configuration covered by the cross-tool invariant sweep.
enum SweepTarget: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case pixelWithContent
    case emptyPixel
    case textLayer
    case shapeLayer
    case group
    case layerWithMask
    case layerMaskTarget
    case lockedTransparency
    case lockedPixels
    case lockedPosition
    case lockedAll
    case hiddenLayer
    case activeSelection
    case sixteenBitDocument

    var testDescription: String { rawValue }

    @MainActor
    func makeSession(canvasSize: IntSize = IntSize(width: 64, height: 64)) -> (app: AppModel, session: EditorSession, primaryLayerID: LayerID, secondaryLayerID: LayerID) {
        let app = AppModel()
        app.openWindow = nil
        app.foregroundColor = RGBA(r: 0.85, g: 0.15, b: 0.2, a: 1)
        app.backgroundColor = RGBA(r: 0.1, g: 0.25, b: 0.85, a: 1)
        app.toolOptions = ToolOptions()
        // Keep brush diameters compact for the 64×64 sweep so debug runs stay fast and inside the canvas.
        app.toolOptions.paint.brush.diameter = 8
        app.toolOptions.paint.pencil.diameter = 6
        app.toolOptions.paint.mixerBrush.brush.diameter = 8
        app.toolOptions.paint.eraser.diameter = 8
        app.toolOptions.paint.cloneStamp.diameter = 8
        app.toolOptions.paint.healing.diameter = 8
        app.toolOptions.paint.retouch.diameter = 8
        app.toolOptions.paint.toning.diameter = 8
        app.toolOptions.selection.quickSelectionDiameter = 10

        let format: PixelFormat = (self == .sixteenBitDocument) ? .rgba16f : .rgba8
        let doc = Document(size: canvasSize, resolution: 72, colorProfile: .sRGB, pixelFormat: format, background: .white)
        let bgID = doc.layers[0].id
        let session = EditorSession(document: doc, name: "Sweep-\(rawValue)", app: app)
        session.viewSize = CGSize(width: 320, height: 320)
        session.viewport = Viewport(zoom: 4, center: CGPoint(x: Double(canvasSize.width) / 2, y: Double(canvasSize.height) / 2))

        func paintedBoxLayer(name: String = "Painted", locks: LayerLocks = [], visible: Bool = true) -> Layer {
            var buf = PixelBuffer(width: 36, height: 36, fill: RGBA(r: 0.2, g: 0.65, b: 0.35, a: 1))
            // Add a contrasting inner patch so flood/wand/heal/retouch/blur have non-uniform edges.
            let stripe = RGBA(r: 0.85, g: 0.55, b: 0.15, a: 1).premultiplied
            for y in 10..<26 {
                for x in 10..<26 {
                    buf.setPixel(x, y, stripe)
                }
            }
            var layer = Layer.pixels(name, buffer: buf, at: IntPoint(x: 14, y: 14), format: format)
            layer.locks = locks
            layer.isVisible = visible
            return layer
        }

        let primaryID: LayerID
        switch self {
        case .pixelWithContent, .sixteenBitDocument:
            let layer = paintedBoxLayer()
            primaryID = layer.id
            session.addLayer(layer, name: "Setup Layer")

        case .emptyPixel:
            let layer = Layer.pixels("Empty", format: format)
            primaryID = layer.id
            session.addLayer(layer, name: "Setup Empty")

        case .textLayer:
            var text = TextContent(string: "Hi", fontName: "HelveticaNeue", fontSize: 18,
                                   color: .black, alignment: .left, origin: CGPoint(x: 12, y: 16))
            text.boxSize = CGSize(width: 40, height: 28)
            let rendered = TextRenderer.render(text, colorSpace: doc.colorSpace, format: format)
            let layer = Layer(name: "Text Layer", content: .text(text, rendered: rendered))
            primaryID = layer.id
            session.addLayer(layer, name: "Setup Text")

        case .shapeLayer:
            let shape = ShapeContent(kind: .rectangle(cornerRadius: 4),
                                     rect: CGRect(x: 14, y: 14, width: 36, height: 36),
                                     fill: RGBA(r: 0.25, g: 0.45, b: 0.85, a: 1),
                                     stroke: RGBA(r: 0.1, g: 0.1, b: 0.1, a: 1),
                                     strokeWidth: 2)
            let rendered = ShapeRenderer.render(shape, colorSpace: doc.colorSpace, format: format)
            let layer = Layer(name: "Shape Layer", content: .shape(shape, rendered: rendered))
            primaryID = layer.id
            session.addLayer(layer, name: "Setup Shape")

        case .group:
            let child = paintedBoxLayer(name: "Group Child")
            let group = Layer.group("Group 1", children: [child])
            primaryID = group.id
            session.addLayer(group, name: "Setup Group")

        case .layerWithMask:
            var layer = paintedBoxLayer(name: "Masked Layer")
            layer.mask = LayerMask(size: canvasSize, fill: 255)
            primaryID = layer.id
            session.addLayer(layer, name: "Setup Masked")

        case .layerMaskTarget:
            var layer = paintedBoxLayer(name: "Masked Target")
            layer.mask = LayerMask(size: canvasSize, fill: 255)
            primaryID = layer.id
            session.addLayer(layer, name: "Setup Masked Target")
            session.paintTarget = .mask

        case .lockedTransparency:
            let layer = paintedBoxLayer(name: "Lock Alpha", locks: [.transparency])
            primaryID = layer.id
            session.addLayer(layer, name: "Setup Lock Transparency")

        case .lockedPixels:
            let layer = paintedBoxLayer(name: "Lock Pixels", locks: [.pixels])
            primaryID = layer.id
            session.addLayer(layer, name: "Setup Lock Pixels")

        case .lockedPosition:
            let layer = paintedBoxLayer(name: "Lock Position", locks: [.position])
            primaryID = layer.id
            session.addLayer(layer, name: "Setup Lock Position")

        case .lockedAll:
            let layer = paintedBoxLayer(name: "Lock All", locks: .all)
            primaryID = layer.id
            session.addLayer(layer, name: "Setup Lock All")

        case .hiddenLayer:
            let layer = paintedBoxLayer(name: "Hidden Layer", visible: false)
            primaryID = layer.id
            session.addLayer(layer, name: "Setup Hidden")

        case .activeSelection:
            let layer = paintedBoxLayer(name: "Selected Pixels")
            primaryID = layer.id
            session.addLayer(layer, name: "Setup Layer")
            let sel = Selection(rect: IntRect(x: 16, y: 16, width: 32, height: 32), canvas: canvasSize)
            session.setSelection(sel, name: "Setup Selection")
        }

        return (app, session, primaryID, bgID)
    }
}

// MARK: - Gestures & Interleavings

enum SweepGesture: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case click
    case drag
    case dragShift
    case dragOption
    case doubleClick
    case returnKey
    case escapeKey

    var testDescription: String { rawValue }
}

enum SweepInterleaving: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case deleteActiveLayer
    case undo
    case redo
    case switchTool
    case switchActiveLayer
    case toggleVisibility
    case addLayer
    case selectAll
    case deselect

    var testDescription: String { rawValue }
}

/// Tools/modes that retain `hasPendingState == true` after mouse-up or command entry.
enum PostGesturePendingMode: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case moveFreeTransform
    case moveFreeTransformAfterDrag
    case moveFreeTransformLiftedSelection
    case moveFreeTransformTextLayer
    case moveFreeTransformShapeLayer
    case cropPending
    case polygonalLassoPending
    case lassoOptionPolygonPending

    var testDescription: String { rawValue }

    var toolID: ToolID {
        switch self {
        case .moveFreeTransform, .moveFreeTransformAfterDrag, .moveFreeTransformLiftedSelection,
             .moveFreeTransformTextLayer, .moveFreeTransformShapeLayer:
            return .move
        case .cropPending:
            return .crop
        case .polygonalLassoPending:
            return .polygonalLasso
        case .lassoOptionPolygonPending:
            return .lasso
        }
    }
}

// MARK: - Event Helpers

@MainActor
enum SweepInput {
    static func event(
        at location: CGPoint,
        in session: EditorSession,
        modifiers: ToolModifiers = [],
        clickCount: Int = 1
    ) -> ToolEvent {
        let viewLocation = session.viewport.documentToView(location, viewSize: session.viewSize)
        return ToolEvent(
            location: location,
            viewLocation: viewLocation,
            pressure: 1,
            tilt: .zero,
            modifiers: modifiers,
            clickCount: clickCount,
            timestamp: 0,
            isTablet: false
        )
    }

    /// Selects `id` through `EditorSession.setActiveTool` (the app's real tool switch path),
    /// ensuring `activate` runs even when `id` matches the initial default tool.
    static func selectTool(_ id: ToolID, on session: EditorSession) {
        if session.activeToolID == id {
            let fallback: ToolID = (id == .hand) ? .zoom : .hand
            session.setActiveTool(fallback)
        }
        session.setActiveTool(id)
        if PathTools.contains(id), session.document.activePath == nil {
            var fixture = session.document
            TortureTool.seedPath(for: id, in: &fixture, scale: 1)
            if let path = fixture.activePath { session.perform("Set Up Path") { $0.editPath(path) } }
        }
        if id == .cloneStamp || id == .healingBrush {
            // Prime a valid source so the stamp and Healing Brush enter pending state.
            let tool = session.activeTool
            let src = event(at: CGPoint(x: 20, y: 20), in: session, modifiers: [.option])
            tool.mouseDown(src, session)
            tool.mouseUp(src, session)
        }
    }

    /// Mirrors `CanvasNSView.handleKey` for Return/Escape dispatch to the active tool.
    static func sendKey(_ key: ToolKey, modifiers: ToolModifiers = [], to tool: any Tool, session: EditorSession) {
        if tool.keyDown(key, modifiers: modifiers, session) { return }
        switch key {
        case .escape where tool.hasPendingState: tool.cancelPending(session)
        case .return where tool.hasPendingState: tool.commitPending(session)
        default: break
        }
    }

    static func alternateTool(for id: ToolID) -> ToolID {
        id == .hand ? .zoom : .hand
    }
}

// MARK: - Document Equality & Diffing

enum DocumentComparison {
    /// Returns nil when `a` and `b` have identical structure, metadata, selection, and pixels;
    /// otherwise returns a concise description of the first difference.
    static func diff(_ a: Document, _ b: Document, ignoreLayerSelection: Bool = false) -> String? {
        if a.size != b.size { return "size \(a.size) != \(b.size)" }
        if a.resolution != b.resolution { return "resolution \(a.resolution) != \(b.resolution)" }
        if a.colorProfile != b.colorProfile { return "colorProfile \(a.colorProfile) != \(b.colorProfile)" }
        if a.pixelFormat != b.pixelFormat { return "pixelFormat \(a.pixelFormat) != \(b.pixelFormat)" }
        if !ignoreLayerSelection {
            if a.activeLayerID != b.activeLayerID {
                return "activeLayerID \(String(describing: a.activeLayerID)) != \(String(describing: b.activeLayerID))"
            }
            if a.selectedLayerIDs != b.selectedLayerIDs {
                return "selectedLayerIDs \(a.selectedLayerIDs) != \(b.selectedLayerIDs)"
            }
        }
        if a.guides != b.guides { return "guides differ (\(a.guides.count) vs \(b.guides.count))" }
        if a.colorSamplers != b.colorSamplers { return "color samplers differ (\(a.colorSamplers.count) vs \(b.colorSamplers.count))" }
        if a.slices != b.slices { return "slices differ (\(a.slices.count) vs \(b.slices.count))" }
        if a.workPath != b.workPath { return "Work Path differs" }
        if a.paths != b.paths { return "saved paths differ" }
        if !ignoreLayerSelection, a.activePathID != b.activePathID { return "active path differs" }
        if a.globalLight != b.globalLight { return "globalLight differs" }
        if let selDiff = selectionDiff(a.selection, b.selection) { return selDiff }
        return layersDiff(a.layers, b.layers, path: "root")
    }

    private static func selectionDiff(_ a: Selection?, _ b: Selection?) -> String? {
        switch (a, b) {
        case (nil, nil): return nil
        case (nil, .some): return "selection nil != non-nil"
        case (.some, nil): return "selection non-nil != nil"
        case (.some(let sa), .some(let sb)):
            if sa.bounds != sb.bounds { return "selection.bounds \(String(describing: sa.bounds)) != \(String(describing: sb.bounds))" }
            if sa.mask != sb.mask { return "selection.mask differs" }
            return nil
        }
    }

    private static func layersDiff(_ a: [Layer], _ b: [Layer], path: String) -> String? {
        if a.count != b.count {
            return "\(path).layers count \(a.count) (\(a.map(\.name))) != \(b.count) (\(b.map(\.name)))"
        }
        for i in a.indices {
            if let d = layerDiff(a[i], b[i], path: "\(path)[\(i):\(a[i].name)]") { return d }
        }
        return nil
    }

    private static func layerDiff(_ a: Layer, _ b: Layer, path: String) -> String? {
        if a.id != b.id { return "\(path).id \(a.id) != \(b.id)" }
        if a.name != b.name { return "\(path).name \(a.name) != \(b.name)" }
        if a.isVisible != b.isVisible { return "\(path).isVisible \(a.isVisible) != \(b.isVisible)" }
        if a.opacity != b.opacity { return "\(path).opacity \(a.opacity) != \(b.opacity)" }
        if a.fillOpacity != b.fillOpacity { return "\(path).fillOpacity \(a.fillOpacity) != \(b.fillOpacity)" }
        if a.blendMode != b.blendMode { return "\(path).blendMode \(a.blendMode) != \(b.blendMode)" }
        if a.locks != b.locks { return "\(path).locks \(a.locks) != \(b.locks)" }
        if a.isClippingMask != b.isClippingMask { return "\(path).isClippingMask \(a.isClippingMask) != \(b.isClippingMask)" }
        if a.style != b.style { return "\(path).style differs" }
        if let md = maskDiff(a.mask, b.mask, path: path) { return md }
        switch (a.content, b.content) {
        case (.pixels(let ra), .pixels(let rb)):
            return rasterDiff(ra, rb, path: "\(path).pixels")
        case (.text(let ta, let ra), .text(let tb, let rb)):
            if ta != tb { return "\(path).text content differs" }
            return rasterDiff(ra, rb, path: "\(path).text.rendered")
        case (.shape(let sa, let ra), .shape(let sb, let rb)):
            if sa != sb { return "\(path).shape content differs" }
            return rasterDiff(ra, rb, path: "\(path).shape.rendered")
        case (.group(let ga), .group(let gb)):
            if ga.artboard != gb.artboard { return "artboard geometry or background differs" }
            if ga.isExpanded != gb.isExpanded { return "\(path).group.isExpanded \(ga.isExpanded) != \(gb.isExpanded)" }
            return layersDiff(ga.children, gb.children, path: path)
        case (.adjustment(let aa), .adjustment(let ab)):
            return aa == ab ? nil : "\(path).adjustment differs"
        case (.solidColor(let ca), .solidColor(let cb)):
            return ca == cb ? nil : "\(path).solidColor \(ca) != \(cb)"
        default:
            return "\(path).kind \(a.kind) != \(b.kind)"
        }
    }

    private static func maskDiff(_ a: LayerMask?, _ b: LayerMask?, path: String) -> String? {
        switch (a, b) {
        case (nil, nil): return nil
        case (nil, .some): return "\(path).mask nil != non-nil"
        case (.some, nil): return "\(path).mask non-nil != nil"
        case (.some(let ma), .some(let mb)):
            if ma.origin != mb.origin { return "\(path).mask.origin \(ma.origin) != \(mb.origin)" }
            if ma.defaultValue != mb.defaultValue { return "\(path).mask.defaultValue \(ma.defaultValue) != \(mb.defaultValue)" }
            if ma.isEnabled != mb.isEnabled { return "\(path).mask.isEnabled \(ma.isEnabled) != \(mb.isEnabled)" }
            if ma.isLinked != mb.isLinked { return "\(path).mask.isLinked \(ma.isLinked) != \(mb.isLinked)" }
            if ma.buffer != mb.buffer { return "\(path).mask.buffer differs" }
            return nil
        }
    }

    private static func rasterDiff(_ a: RasterContent, _ b: RasterContent, path: String) -> String? {
        if a.offset != b.offset { return "\(path).offset \(a.offset) != \(b.offset)" }
        if a.surface.format != b.surface.format { return "\(path).format \(a.surface.format) != \(b.surface.format)" }
        let coords = Set(a.surface.tiles.keys).union(b.surface.tiles.keys)
        for coord in coords {
            switch (a.surface.tiles[coord], b.surface.tiles[coord]) {
            case (nil, nil):
                continue
            case (.some(let tile), nil):
                if !tile.isFullyTransparent { return "\(path).tile(\(coord.x),\(coord.y)) non-transparent vs missing" }
            case (nil, .some(let tile)):
                if !tile.isFullyTransparent { return "\(path).tile(\(coord.x),\(coord.y)) missing vs non-transparent" }
            case (.some(let ta), .some(let tb)):
                if ta.storage === tb.storage { continue }
                let equal = ta.withUnsafeBytes { ba in
                    tb.withUnsafeBytes { bb in
                        ba.count == bb.count && (ba.count == 0 || memcmp(ba.baseAddress!, bb.baseAddress!, ba.count) == 0)
                    }
                }
                if !equal { return "\(path).tile(\(coord.x),\(coord.y)) pixels differ" }
            }
        }
        return nil
    }
}

// MARK: - Invariant Checker

/// Tracks interleaved mutations (deletions, additions, visibility, guides, selections)
/// and checks every cross-tool invariant after each step in a sequence.
@MainActor
final class InvariantChecker {
    let session: EditorSession
    let label: String
    private(set) var deletedLayerIDs: Set<LayerID> = []
    private(set) var addedLayerIDs: Set<LayerID> = []
    private(set) var expectedVisibility: [LayerID: Bool] = [:]
    private(set) var expectedActiveLayerID: LayerID?
    private(set) var expectedGuideIDs: Set<UUID> = []
    private(set) var expectedSelectionAfterInterleave: (isNonNil: Bool, bounds: IntRect?)?
    private(set) var violations: [String] = []

    init(session: EditorSession, label: String) {
        self.session = session
        self.label = label
    }

    /// Executes `session.deleteSelectedLayers()` and records every removed layer ID (including descendants).
    func deleteActiveLayers() {
        let beforeIDs = Set(session.document.allLayers.map(\.id))
        session.deleteSelectedLayers()
        let afterIDs = Set(session.document.allLayers.map(\.id))
        let removed = beforeIDs.subtracting(afterIDs)
        deletedLayerIDs.formUnion(removed)
        addedLayerIDs.subtract(removed)
        for id in removed { expectedVisibility.removeValue(forKey: id) }
    }

    /// Executes `session.undo()` and un-marks deleted IDs ONLY if history actually stepped backward to restore them.
    func undo() {
        let beforeIndex = session.history.currentIndex
        session.undo()
        let afterIndex = session.history.currentIndex
        if afterIndex < beforeIndex {
            let restoredIDs = Set(session.history.current.document.allLayers.map(\.id))
            deletedLayerIDs.subtract(restoredIDs)
            addedLayerIDs.formIntersection(restoredIDs)
            expectedVisibility.removeAll()
            expectedActiveLayerID = nil
            expectedGuideIDs.formIntersection(Set(session.history.current.document.guides.map(\.id)))
            expectedSelectionAfterInterleave = nil
        }
    }

    /// Executes `session.redo()` and updates tracked IDs for what redo restored or re-deleted.
    func redo() {
        let beforeIDs = Set(session.document.allLayers.map(\.id))
        let beforeGuides = Set(session.document.guides.map(\.id))
        let beforeIndex = session.history.currentIndex
        session.redo()
        if session.history.currentIndex > beforeIndex {
            let afterIDs = Set(session.document.allLayers.map(\.id))
            deletedLayerIDs.formUnion(beforeIDs.subtracting(afterIDs))
            deletedLayerIDs.subtract(afterIDs)
            let newGuides = Set(session.document.guides.map(\.id)).subtracting(beforeGuides)
            expectedGuideIDs.formUnion(newGuides)
        }
    }

    /// Checks all per-step invariants.
    func checkStep(
        _ step: String,
        dragTool: (any Tool)? = nil,
        requireNotPending: Bool = false,
        allowSelectionMutation: Bool = true,
        allowGuideMutation: Bool = false,
        allowActiveLayerMutation: Bool = false
    ) {
        let active = session.activeTool

        // 1. Deleted layer never resurrects in document or committedDocument unless undo restored it.
        for id in deletedLayerIDs {
            if session.document.layer(id) != nil {
                record("[\(label) @ \(step)] deleted layer \(id) resurrected in session.document")
            }
            if session.committedDocument.layer(id) != nil {
                record("[\(label) @ \(step)] deleted layer \(id) resurrected in session.committedDocument")
            }
        }

        // 1b. An interleaved committed layer addition, visibility toggle, active-layer switch, guide,
        //     or (for non-selection tools) selection edit must not be silently wiped out by a stale snapshot.
        for id in addedLayerIDs where session.document.layer(id) == nil {
            record("[\(label) @ \(step)] interleaved added layer \(id) vanished from session.document (stale document snapshot overwrite)")
        }
        for (id, expected) in expectedVisibility {
            if let layer = session.document.layer(id), layer.isVisible != expected {
                record("[\(label) @ \(step)] interleaved visibility \(expected) on layer \(id) reverted to \(layer.isVisible) (stale document snapshot overwrite)")
            }
        }
        if !allowActiveLayerMutation, let expectedActive = expectedActiveLayerID,
           session.document.layer(expectedActive) != nil,
           session.document.activeLayerID != expectedActive {
            record("[\(label) @ \(step)] interleaved activeLayerID \(expectedActive) reverted to \(String(describing: session.document.activeLayerID)) (stale document snapshot overwrite)")
        }
        if !allowGuideMutation {
            let currentGuides = Set(session.document.guides.map(\.id))
            for gid in expectedGuideIDs where !currentGuides.contains(gid) {
                record("[\(label) @ \(step)] interleaved redone guide vanished from session.document (stale document snapshot overwrite)")
            }
        }
        if !allowSelectionMutation, let expected = expectedSelectionAfterInterleave {
            let hasSel = session.document.selection != nil
            if hasSel != expected.isNonNil || session.document.selection?.bounds != expected.bounds {
                record("[\(label) @ \(step)] interleaved selection \(String(describing: expected.bounds)) overwritten by non-selection tool with \(String(describing: session.document.selection?.bounds))")
            }
        }

        // 2. If requested (after commit/cancel/deactivate/undo), hasPendingState must be false.
        if requireNotPending {
            if active.hasPendingState {
                record("[\(label) @ \(step)] activeTool(\(active.id)).hasPendingState is still true")
            }
            if let dragTool, dragTool !== active, dragTool.hasPendingState {
                record("[\(label) @ \(step)] dragTool(\(dragTool.id)).hasPendingState is still true")
            }
        }

        // 3. Navigation never changes the document, even while a view gesture is pending.
        let anyPending = active.hasPendingState || (dragTool?.hasPendingState == true)
        let navigation = [ToolID.hand, .zoom, .rotateView].contains((dragTool ?? active).id)
        if !anyPending || navigation {
            if let diff = DocumentComparison.diff(session.document, session.committedDocument) {
                record("[\(label) @ \(step)] document != committedDocument while hasPendingState == false: \(diff)")
            }
        }

        // 4. Overlay items are empty once nothing is pending (accounting for legitimate idle chrome).
        if !active.hasPendingState {
            let items = active.overlay(session)
            if let unexpected = unexpectedIdleOverlay(items: items, toolID: active.id) {
                record("[\(label) @ \(step)] unexpected overlay while \(active.id) hasPendingState == false: \(unexpected)")
            }
        }

        // 5. History index remains valid.
        if !(0..<session.history.entries.count).contains(session.history.currentIndex) {
            record("[\(label) @ \(step)] history.currentIndex \(session.history.currentIndex) out of bounds 0..<\(session.history.entries.count)")
        }
    }

    /// Checks history coherence after a sequence completes with no pending state:
    /// undo restores the prior state, redo re-applies the current state.
    func checkHistoryCoherence(step: String = "historyCoherence") {
        let active = session.activeTool
        if active.hasPendingState {
            record("[\(label) @ \(step)] cannot verify history coherence while \(active.id).hasPendingState is true")
            return
        }
        if let diff = DocumentComparison.diff(session.document, session.committedDocument) {
            record("[\(label) @ \(step)] pre-undo document != committedDocument: \(diff)")
        }

        let endDoc = session.document
        let endIndex = session.history.currentIndex
        let endEntryDoc = session.history.entries[endIndex].document

        if let diff = DocumentComparison.diff(endDoc, endEntryDoc, ignoreLayerSelection: true) {
            record("[\(label) @ \(step)] session.document diverges from history.current.document: \(diff)")
        }

        if session.history.canUndo {
            let expectedPrev = session.history.entries[endIndex - 1].document
            session.undo()
            if session.activeTool.hasPendingState {
                record("[\(label) @ \(step)] activeTool.hasPendingState became true after undo")
            }
            if session.history.currentIndex != endIndex - 1 {
                record("[\(label) @ \(step)] undo did not decrement history index (\(session.history.currentIndex) vs \(endIndex - 1))")
            }
            if let diff = DocumentComparison.diff(session.document, expectedPrev) {
                record("[\(label) @ \(step)] undo did not restore prior history entry: \(diff)")
            }
            if let diff = DocumentComparison.diff(session.document, session.committedDocument) {
                record("[\(label) @ \(step)] after undo, document != committedDocument: \(diff)")
            }

            session.redo()
            if session.activeTool.hasPendingState {
                record("[\(label) @ \(step)] activeTool.hasPendingState became true after redo")
            }
            if session.history.currentIndex != endIndex {
                record("[\(label) @ \(step)] redo did not restore history index (\(session.history.currentIndex) vs \(endIndex))")
            }
            if let diff = DocumentComparison.diff(session.document, endEntryDoc) {
                record("[\(label) @ \(step)] redo did not restore entry \(endIndex): \(diff)")
            }
            if let diff = DocumentComparison.diff(session.document, session.committedDocument) {
                record("[\(label) @ \(step)] after redo, document != committedDocument: \(diff)")
            }
            if let diff = DocumentComparison.diff(session.document, endDoc, ignoreLayerSelection: true) {
                record("[\(label) @ \(step)] undo+redo did not match post-sequence state: \(diff)")
            }
        }
    }

    func assertNoViolations(sourceLocation: SourceLocation = #_sourceLocation) {
        if !violations.isEmpty {
            Issue.record(Comment(rawValue: violations.joined(separator: "\n")), sourceLocation: sourceLocation)
        }
    }

    private func record(_ message: String) {
        if !violations.contains(message) {
            violations.append(message)
        }
    }

    private func unexpectedIdleOverlay(items: [OverlayItem], toolID: ToolID) -> String? {
        if toolID == .artboard { return idleArtboardOverlayProblem(items, session: session) }
        guard !items.isEmpty else { return nil }
        if toolID == .crop { return nil }
        // The ruler line and Slice Select's selected slice are idle marks, not pending state.
        if toolID == .ruler || toolID == .sliceSelect {
            let other = items.filter { item in
                switch item {
                case .line: toolID != .ruler
                case .rect, .handles: toolID != .sliceSelect
                default: true
                }
            }
            return other.isEmpty ? nil : "\(other.count) item(s) besides its marks"
        }
        if PathTools.contains(toolID) {
            let other = items.filter {
                switch $0 {
                case .pathGeometry, .pathPreview: false
                default: true
                }
            }
            return other.isEmpty ? nil : "\(other.count) item(s) besides path marks"
        }
        if toolID == .move && session.options.selection.showTransformControls { return nil }
        let brushFamily: Set<ToolID> = [
            .brush, .pencil, .eraser, .cloneStamp, .spotHealing, .healingBrush, .mixerBrush,
            .patternStamp, .colorReplacement, .backgroundEraser,
            .blur, .sharpen, .smudge, .dodge, .burn, .sponge,
        ]
        if brushFamily.contains(toolID) {
            let nonHover = items.filter { item in
                switch item {
                case .brushOutline, .crosshair: return false
                default: return true
                }
            }
            return nonHover.isEmpty ? nil : "\(nonHover.count) non-hover item(s)"
        }
        return "\(items.count) item(s) (\(items.map(Self.describeOverlay).joined(separator: ", ")))"
    }

    private static func describeOverlay(_ item: OverlayItem) -> String {
        switch item {
        case .path(_, let s): "path(\(s))"
        case .pathGeometry: "pathGeometry"
        case .pathPreview: "pathPreview"
        case .rect(_, let s): "rect(\(s))"
        case .handles(let pts): "handles(\(pts.count))"
        case .brushOutline: "brushOutline"
        case .selectionStroke: "selectionStroke"
        case .label(let text, _): "label(\(text))"
        case .line(_, _, let s): "line(\(s))"
        case .crosshair: "crosshair"
        }
    }
}

// MARK: - Interleaving Execution

@MainActor
extension InvariantChecker {
    /// Prepares preconditions needed for `interleaving` to be a real, non-no-op mutation.
    func preparePreconditions(for interleaving: SweepInterleaving) {
        switch interleaving {
        case .undo:
            if !session.history.canUndo, let id = session.document.activeLayerID {
                session.setVisibility(id, true)
            }
        case .redo:
            // Create a real redoable entry (guide inside the canvas) without disturbing the target layer.
            session.addGuide(.vertical, at: 24)
            session.undo()
        case .deselect:
            if session.document.selection == nil {
                session.setSelection(Selection(rect: IntRect(x: 12, y: 12, width: 40, height: 40),
                                               canvas: session.document.size),
                                     name: "Pre-Deselect Selection")
            }
        default:
            break
        }
    }

    /// Executes `interleaving` on `session`, updating tracked invariants.
    func perform(
        _ interleaving: SweepInterleaving,
        secondaryLayerID: LayerID,
        currentToolID: ToolID
    ) {
        switch interleaving {
        case .deleteActiveLayer:
            deleteActiveLayers()
        case .undo:
            undo()
        case .redo:
            redo()
        case .switchTool:
            session.setActiveTool(SweepInput.alternateTool(for: currentToolID))
        case .switchActiveLayer:
            let fallback = session.document.allLayers.first(where: { $0.id != session.document.activeLayerID })?.id
                ?? secondaryLayerID
            if session.document.layer(fallback) != nil {
                session.selectLayer(fallback)
                expectedActiveLayerID = fallback
            }
        case .toggleVisibility:
            if let active = session.document.activeLayer {
                let nextVisible = !active.isVisible
                session.setVisibility(active.id, nextVisible)
                expectedVisibility[active.id] = nextVisible
            }
        case .addLayer:
            let beforeIDs = Set(session.document.allLayers.map(\.id))
            session.newLayer()
            let added = Set(session.document.allLayers.map(\.id)).subtracting(beforeIDs)
            addedLayerIDs.formUnion(added)
        case .selectAll:
            session.selectAll()
            expectedSelectionAfterInterleave = (true, session.document.selection?.bounds)
        case .deselect:
            session.deselect()
            expectedSelectionAfterInterleave = (false, nil)
        }
    }
}

extension ToolID {
    /// True for tools whose primary job is modifying `Document.selection`.
    var modifiesSelection: Bool {
        switch self {
        case .rectangularMarquee, .ellipticalMarquee, .singleRowMarquee, .singleColumnMarquee, .lasso,
             .polygonalLasso, .selectionBrush, .objectSelection, .magicWand, .quickSelection, .crop:
            return true
        default:
            return false
        }
    }
}
