import AppKit
import ChromaCore
import ChromaRender
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import Foundation
import Testing

/// Auto-Select's Layer/Group targets through the real Move tool, the canvas hover outline, Layers-panel hover
/// outlines and Expand Layer Group on Click.
@MainActor
@Suite(.serialized) struct MoveTargetingTests {
    /// Layer IDs of the fixture.
    struct IDs {
        var background, loose, outer, inner, deep, board, boardGroup, boardLeaf, boardLoose, locked, hidden, empty: LayerID
    }

    // Where each layer's 8×8 square sits (document pixels).
    static let loosePoint = IntPoint(x: 4, y: 4)
    static let deepPoint = IntPoint(x: 22, y: 4)
    static let boardLeafPoint = IntPoint(x: 6, y: 38)
    static let boardLoosePoint = IntPoint(x: 42, y: 42)
    static let lockedPoint = IntPoint(x: 4, y: 22)
    static let hiddenPoint = IntPoint(x: 52, y: 4)

    private static func square(_ name: String, at origin: IntPoint) -> Layer {
        Layer.pixels(name, buffer: PixelBuffer(width: 8, height: 8, fill: RGBA(r: 1, g: 0, b: 0)), at: origin)
    }

    /// Bottom to top: Background; Loose; Outer ▸ Inner ▸ Deep (both collapsed); Board (artboard over the bottom
    /// half, transparent) ▸ { Board Group ▸ Board Leaf, Board Loose }; Locked (position lock); Hidden; Empty.
    static func makeDocument() -> (Document, IDs) {
        var d = Document(size: IntSize(width: 64, height: 64), background: .white)
        let background = d.layers[0].id
        let loose = square("Loose", at: IntPoint(x: 2, y: 2))
        let deep = square("Deep", at: IntPoint(x: 20, y: 2))
        var inner = Layer.group("Inner", children: [deep])
        var outer = Layer.group("Outer", children: [])
        if case .group(var g) = inner.content { g.isExpanded = false; inner.content = .group(g) }
        outer.content = .group(GroupContent(children: [inner], isExpanded: false))
        let boardLeaf = square("Board Leaf", at: IntPoint(x: 4, y: 36))
        let boardGroup = Layer.group("Board Group", children: [boardLeaf])
        let boardLoose = square("Board Loose", at: IntPoint(x: 40, y: 40))
        let board = Layer.artboard("Board", Artboard(rect: IntRect(x: 0, y: 32, width: 64, height: 32), background: .transparent),
                                   children: [boardGroup, boardLoose])
        var locked = square("Locked", at: IntPoint(x: 2, y: 20))
        locked.locks.insert(.position)
        var hidden = square("Hidden", at: IntPoint(x: 50, y: 2))
        hidden.isVisible = false
        let empty = Layer.pixels("Empty")
        d.layers += [loose, outer, board, locked, hidden, empty]
        d.setActiveLayer(background)
        let ids = IDs(background: background, loose: loose.id, outer: outer.id, inner: inner.id, deep: deep.id,
                      board: board.id, boardGroup: boardGroup.id, boardLeaf: boardLeaf.id, boardLoose: boardLoose.id,
                      locked: locked.id, hidden: hidden.id, empty: empty.id)
        return (d, ids)
    }

    @Test func autoSelectFindsTheVisibleContentOfAStyledCutout() throws {
        var layer = Self.square("Cutout", at: IntPoint(x: 2, y: 2))
        layer.mask = LayerMask(size: IntSize(width: 3, height: 3), fill: 255, origin: IntPoint(x: 4, y: 4))
        layer.mask?.defaultValue = 0
        layer.style = LayerStyle()
        layer.style?.stroke = StrokeEffect()
        let behind = Self.square("Behind", at: IntPoint(x: 2, y: 2))
        let size = IntSize(width: 32, height: 32)
        let session = VectorMaskFixture.session(Document(size: size, layers: [behind, layer]))
        session.setActiveTool(.move)
        session.options.selection.autoSelectLayer = true
        session.options.selection.autoSelectTarget = .layer
        withPreferences {
            click(session, at: IntPoint(x: 3, y: 3))
            #expect(session.document.activeLayerID == behind.id)
            click(session, at: IntPoint(x: 5, y: 5))
            #expect(session.document.activeLayerID == layer.id)
        }
    }

    private func makeSession(target: AutoSelectTarget) -> (EditorSession, IDs) {
        let (d, ids) = Self.makeDocument()
        let s = EditorSession(document: d, name: "Targets", app: AppModel())
        s.setActiveTool(.move)
        s.options.selection.autoSelectLayer = true
        s.options.selection.autoSelectTarget = target
        return (s, ids)
    }

    /// Installs Move settings backed by throwaway defaults; returns the settings to restore.
    private func usePreferences() -> MovePreferences {
        let saved = MovePreferences.shared
        MovePreferences.shared = MovePreferences(defaults: TestDefaults.make("move"))
        return saved
    }

    /// Runs `body` with Move settings backed by throwaway defaults.
    private func withPreferences(hover: Bool = true, expand: Bool = false, panel: Bool = true,
                                 _ body: () throws -> Void) rethrows {
        let saved = MovePreferences.shared
        let prefs = MovePreferences(defaults: TestDefaults.make("move"))
        prefs.showsHoverBounds = hover
        prefs.expandsGroupsOnClick = expand
        prefs.showsLayersPanelHoverBounds = panel
        MovePreferences.shared = prefs
        defer { MovePreferences.shared = saved }
        try body()
    }

    /// A click without movement (⌃ held, as when snapping is off).
    private func click(_ s: EditorSession, at p: IntPoint) {
        let e = ToolEvent(location: CGPoint(x: Double(p.x) + 0.5, y: Double(p.y) + 0.5), modifiers: .control)
        s.activeTool.mouseDown(e, s)
        s.activeTool.mouseUp(e, s)
    }

    // MARK: Hit selection

    @Test func layerModePicksTheTopmostLayerAndGroupModeItsOutermostGroup() {
        let (d, ids) = Self.makeDocument()
        let layer = MoveTargeting.target(in: d.layers, at: Self.deepPoint, mode: .layer)
        #expect(layer == MoveTargeting.Target(id: ids.deep, ancestors: [ids.outer, ids.inner]))
        let group = MoveTargeting.target(in: d.layers, at: Self.deepPoint, mode: .group)
        #expect(group == MoveTargeting.Target(id: ids.outer, ancestors: []), "the outermost of two nested groups")
    }

    @Test func groupModeInsideAnArtboardPicksTheGroupInsideTheBoardOrTheLayerItself() {
        let (d, ids) = Self.makeDocument()
        #expect(MoveTargeting.target(in: d.layers, at: Self.boardLeafPoint, mode: .group)
            == MoveTargeting.Target(id: ids.boardGroup, ancestors: [ids.board]), "the board is not the group")
        #expect(MoveTargeting.target(in: d.layers, at: Self.boardLoosePoint, mode: .group)
            == MoveTargeting.Target(id: ids.boardLoose, ancestors: [ids.board]), "a layer directly in the board")
        #expect(MoveTargeting.target(in: d.layers, at: Self.boardLeafPoint, mode: .layer)?.id == ids.boardLeaf)
    }

    @Test func aLayerOutsideAnyGroupIsPickedInBothModes() {
        let (d, ids) = Self.makeDocument()
        for mode in AutoSelectTarget.allCases {
            #expect(MoveTargeting.target(in: d.layers, at: Self.loosePoint, mode: mode)?.id == ids.loose)
            // A transparent board area falls through to the background below the board.
            #expect(MoveTargeting.target(in: d.layers, at: IntPoint(x: 30, y: 50), mode: mode)?.id == ids.background)
        }
    }

    @Test func hiddenLayersAreSkippedLockedOnesArePickedEmptyOnesNever() {
        let (d, ids) = Self.makeDocument()
        #expect(MoveTargeting.target(in: d.layers, at: Self.hiddenPoint, mode: .layer)?.id == ids.background)
        #expect(MoveTargeting.target(in: d.layers, at: Self.lockedPoint, mode: .layer)?.id == ids.locked)
        let empty = try! #require(d.layer(ids.empty))
        #expect(MoveTargeting.contentBounds(of: empty, documentBounds: d.bounds) == nil)
    }

    // MARK: Clipping masks

    enum ClippingBase: CaseIterable {
        case normal, hidden, clear, zeroFill, zeroFillOfItsOwn, clearZeroFillOfItsOwn, zeroFillWithEffect, masked, group, hiddenGroupChild, adjustment, flagged
    }

    /// A blue layer over the whole canvas and a second, smaller one, both clipped to an 8×8 square. Wherever the
    /// compositor shows the clipped color, the click picks the clipped layer, and nowhere else.
    @Test(arguments: ClippingBase.allCases)
    func aClippedLayerIsPickedOnlyWhereItsBaseShowsIt(_ kind: ClippingBase) throws {
        var base = Self.square("Base", at: IntPoint(x: 2, y: 2))
        switch kind {
        case .normal: break
        case .hidden: base.isVisible = false
        case .clear: base.opacity = 0
        case .zeroFill: base.fillOpacity = 0
        case .zeroFillOfItsOwn, .clearZeroFillOfItsOwn:
            (base.fillOpacity, base.blendsClippedLayersAsGroup) = (0, false)
            if kind == .clearZeroFillOfItsOwn { base.opacity = 0 }
        case .zeroFillWithEffect: base = Self.zeroFill(base)
        case .masked: base.mask = LayerMask(size: IntSize(width: 64, height: 64), fill: 0)
        case .group: base = Layer.group("Base", children: [base])
        case .hiddenGroupChild:
            base.isVisible = false
            base = Layer.group("Base", children: [base])
        case .adjustment: base = Layer(name: "Base", content: .adjustment(.invert))
        case .flagged: base.isClippingMask = true
        }
        let blue = RGBA(r: 0, g: 0, b: 1), green = RGBA(r: 0, g: 1, b: 1)
        var wide = Layer.pixels("Wide", buffer: PixelBuffer(width: 64, height: 64, fill: blue), at: .zero)
        var small = Layer.pixels("Small", buffer: PixelBuffer(width: 4, height: 64, fill: green), at: IntPoint(x: 8, y: 0))
        wide.isClippingMask = true
        small.isClippingMask = true
        var d = Document(size: IntSize(width: 64, height: 64), background: .white)
        // The bottom sibling is a base whatever its flag says.
        if kind == .flagged { d.layers = [base, wide, small] } else { d.layers += [base, wide, small] }
        let image = Compositor().flatten(d)
        for p in [IntPoint(x: 4, y: 4), IntPoint(x: 9, y: 4), IntPoint(x: 11, y: 4), IntPoint(x: 30, y: 30)] {
            let color = image.pixel(p.x, p.y)
            let shown = color == blue.premultiplied ? wide.id : color == green.premultiplied ? small.id : nil
            let picked = pick(d, at: p)
            if let shown { #expect(picked == shown, "\(p)") }
            else { #expect(picked != wide.id && picked != small.id, "\(p) shows \(color)") }
        }
        let expected = [.normal, .zeroFillOfItsOwn, .group, .flagged].contains(kind)
        #expect((image.pixel(4, 4) == blue.premultiplied) == expected, "the fixture draws what its name says")
    }

    @Test func aGroupsOutlineLeavesOutChildrenThatAreNotDrawn() {
        let shown = Self.square("Shown", at: IntPoint(x: 20, y: 20))
        var clear = Self.square("Clear", at: .zero), empty = Self.square("Empty", at: IntPoint(x: 50, y: 50))
        clear.opacity = 0
        empty.fillOpacity = 0
        var clipped = Layer.pixels("Clipped", buffer: PixelBuffer(width: 64, height: 64, fill: .black), at: .zero)
        clipped.isClippingMask = true
        let bounds = IntRect(x: 0, y: 0, width: 64, height: 64)
        let group = Layer.group("Group", children: [clear, shown, clipped, empty])
        #expect(MoveTargeting.contentBounds(of: group, documentBounds: bounds) == CGRect(x: 20, y: 20, width: 8, height: 8))
        let effect = Layer.group("Group", children: [shown, Self.zeroFill(Self.square("Effect", at: .zero))])
        #expect(MoveTargeting.contentBounds(of: effect, documentBounds: bounds) == CGRect(x: 0, y: 0, width: 28, height: 28))
    }

    /// A base at 0% Fill still shows the layers clipped to it if they blend on their own, inside its shape.
    @Test func aGroupsOutlineIncludesClippedLayersThatShowWithoutTheirBase() {
        let bounds = IntRect(x: 0, y: 0, width: 64, height: 64), base = Self.square("Base", at: IntPoint(x: 20, y: 20))
        func outline(_ change: (inout Layer, inout Layer) -> Void = { _, _ in }) -> CGRect? {
            var base = base, clip = Self.square("Clip", at: IntPoint(x: 24, y: 16))
            (base.fillOpacity, base.blendsClippedLayersAsGroup, clip.isClippingMask) = (0, false, true)
            change(&base, &clip)
            var second = Self.square("Second", at: IntPoint(x: 0, y: 0))
            second.isClippingMask = true
            return MoveTargeting.contentBounds(of: .group("Group", children: [base, clip, second]), documentBounds: bounds)
        }
        #expect(outline() == CGRect(x: 24, y: 20, width: 4, height: 4))
        #expect(outline { base, _ in base.fillOpacity = 0.5 } == CGRect(x: 20, y: 20, width: 8, height: 8))
        #expect(outline { base, _ in base.blendsClippedLayersAsGroup = true } == nil)
        #expect(outline { base, _ in base.opacity = 0 } == nil)
        #expect(outline { base, _ in base.isVisible = false } == nil)
        #expect(outline { _, clip in clip.isVisible = false } == nil)
        #expect(outline { _, clip in clip.opacity = 0 } == nil)
        #expect(outline { _, clip in clip = .group("Clip", children: [clip]); clip.isClippingMask = true } == CGRect(x: 24, y: 20, width: 4, height: 4))
    }

    // MARK: Fill 0%

    /// A layer's effects at Fill 0%, and whether the compositor still draws them.
    enum ZeroFillStyle: CaseIterable {
        case none, empty, visible, effectOff, styleOff

        var isDrawn: Bool { self == .visible }

        /// A green stroke inside the shape, wide enough to cover an 8×8 square.
        var style: LayerStyle? {
            if self == .none { return nil }
            var style = LayerStyle()
            if self == .empty { return style }
            var stroke = StrokeEffect()
            stroke.position = .inside
            stroke.size = 8
            stroke.color = RGBA(r: 0, g: 1, b: 0)
            stroke.isEnabled = self != .effectOff
            style.stroke = stroke
            style.isEnabled = self != .styleOff
            return style
        }
    }

    private static func zeroFill(_ layer: Layer, _ style: ZeroFillStyle = .visible) -> Layer {
        var layer = layer
        layer.fillOpacity = 0
        layer.style = style.style
        return layer
    }

    /// `layer` over a white Background.
    private static func document(with layer: Layer) -> Document {
        var d = Document(size: IntSize(width: 64, height: 64), background: .white)
        d.layers.append(layer)
        return d
    }

    private func pick(_ d: Document, at p: IntPoint = MoveTargetingTests.loosePoint, _ mode: AutoSelectTarget = .layer) -> LayerID? {
        MoveTargeting.target(in: d.layers, at: p, mode: mode)?.id
    }

    /// What the compositor draws at the point, compared with the white Background.
    private func draws(_ d: Document, at p: IntPoint = MoveTargetingTests.loosePoint) -> Bool {
        Compositor().flatten(d).pixel(p.x, p.y) != SIMD4(1, 1, 1, 1)
    }

    @Test(arguments: ZeroFillStyle.allCases)
    func aZeroFillLayerIsPickedWhileItsEffectsAreDrawn(style: ZeroFillStyle) {
        let board = Layer.artboard("Board", Artboard(rect: IntRect(x: 0, y: 0, width: 8, height: 8),
                                                     background: .color(RGBA(r: 1, g: 0, b: 0))), children: [])
        for content in [Self.square("Square", at: IntPoint(x: 2, y: 2)),
                        Layer(name: "Color", content: .solidColor(RGBA(r: 1, g: 0, b: 0))), board] {
            let layer = Self.zeroFill(content, style)
            let d = Self.document(with: layer)
            // The point is within 8 px of the canvas edge, where a fill layer's inside stroke is.
            #expect(draws(d) == style.isDrawn, "\(content.name)")
            for mode in AutoSelectTarget.allCases {
                #expect(pick(d, mode) == (style.isDrawn ? layer.id : d.layers[0].id), "\(content.name) \(mode)")
            }
        }
    }

    @Test func aZeroFillLayerIsHitOnItsOwnPixelsNotOnItsEffects() {
        var layer = Self.zeroFill(Self.square("Square", at: IntPoint(x: 2, y: 2)))
        layer.style?.stroke?.position = .outside
        let d = Self.document(with: layer)
        let ring = IntPoint(x: 12, y: 4)
        #expect(draws(d, at: ring) && pick(d, at: ring) == d.layers[0].id, "the stroke outside the square")
        #expect(pick(d) == layer.id, "the square the stroke surrounds")
    }

    @Test func aZeroFillLayersMaskHidesItFromClicksUnlessDisabled() {
        var layer = Self.zeroFill(Self.square("Square", at: IntPoint(x: 2, y: 2)))
        layer.mask = LayerMask(size: IntSize(width: 64, height: 64), fill: 0)
        let hidden = Self.document(with: layer)
        #expect(!draws(hidden) && pick(hidden) == hidden.layers[0].id)
        layer.mask?.isEnabled = false
        let shown = Self.document(with: layer)
        #expect(draws(shown) && pick(shown) == layer.id)
    }

    @Test func aZeroFillLayerInAGroupResolvesToTheLayerOrItsGroup() {
        let child = Self.zeroFill(Self.square("Child", at: IntPoint(x: 2, y: 2)))
        let inner = Layer.group("Inner", children: [child])
        let outer = Layer.group("Outer", children: [inner])
        let d = Self.document(with: outer)
        #expect(MoveTargeting.target(in: d.layers, at: Self.loosePoint, mode: .layer)
            == MoveTargeting.Target(id: child.id, ancestors: [outer.id, inner.id]))
        #expect(MoveTargeting.target(in: d.layers, at: Self.loosePoint, mode: .group)
            == MoveTargeting.Target(id: outer.id, ancestors: []))
    }

    /// Fill 0% on a group hides all of its children, their own effects included. The group's effects still draw,
    /// in the shape its children make together, so a click there picks the child that makes the shape.
    @Test(arguments: ZeroFillStyle.allCases, [ChromaCore.BlendMode.passThrough, .normal])
    func aZeroFillGroupIsHitThroughItsChildrenWhileItsEffectsAreDrawn(style: ZeroFillStyle, blend: ChromaCore.BlendMode) {
        let plain = Self.square("Plain", at: IntPoint(x: 2, y: 2))
        var styled = plain
        styled.style = ZeroFillStyle.visible.style
        for child in [plain, styled] {
            var group = Self.zeroFill(Layer.group("Group", children: [child]), style)
            group.blendMode = blend
            let d = Self.document(with: group)
            #expect(draws(d) == style.isDrawn)
            #expect(pick(d, .layer) == (style.isDrawn ? child.id : d.layers[0].id))
            #expect(pick(d, .group) == (style.isDrawn ? group.id : d.layers[0].id))
            #expect(pick(d, at: IntPoint(x: 30, y: 30), .group) == d.layers[0].id, "outside the children")
        }
        // A child that draws nothing gives the group's effects no shape.
        let empty = Self.document(with: Self.zeroFill(Layer.group("Group", children: [Self.zeroFill(plain, .none)]), style))
        #expect(!draws(empty) && pick(empty, .group) == empty.layers[0].id)
    }

    @Test func aClickSelectsAZeroFillLayerWithAVisibleEffect() {
        withPreferences {
            let (s, ids) = makeSession(target: .layer)
            s.perform("Zero Fill") { $0.updateLayer(ids.loose) { $0 = Self.zeroFill($0) } }
            click(s, at: Self.loosePoint)
            #expect(s.document.activeLayerID == ids.loose)
            s.perform("Hide Effects") { $0.updateLayer(ids.loose) { $0.style?.isEnabled = false } }
            click(s, at: Self.loosePoint)
            #expect(s.document.activeLayerID == ids.background)
        }
    }

    @Test func contentBoundsMatchTheSnapBoundsOfEachLayer() throws {
        let (d, _) = Self.makeDocument()
        for layer in d.allLayers where layer.children == nil {
            #expect(MoveTargeting.contentBounds(of: layer, documentBounds: d.bounds)
                == SnapBoundsCache.bounds(of: layer, documentBounds: d.bounds), "\(layer.name)")
        }
        // A layer straddling tile edges, offset into negative coordinates.
        let wide = Layer.pixels("Wide", buffer: PixelBuffer(width: 700, height: 300, fill: RGBA(r: 0, g: 0, b: 1)),
                                at: IntPoint(x: -37, y: 250))
        let canvas = IntRect(x: 0, y: 0, width: 1000, height: 1000)
        #expect(MoveTargeting.contentBounds(of: wide, documentBounds: canvas) == CGRect(x: -37, y: 250, width: 700, height: 300))
        #expect(MoveTargeting.contentBounds(of: wide, documentBounds: canvas) == SnapBoundsCache.bounds(of: wide, documentBounds: canvas))
    }

    @Test func aGroupModeClickSelectsTheOutermostGroupWithoutAHistoryStep() {
        withPreferences {
            let (s, ids) = makeSession(target: .group)
            let entries = (s.history.entries.count, s.history.currentIndex)
            click(s, at: Self.deepPoint)
            #expect(s.document.activeLayerID == ids.outer)
            #expect(s.document.selectedLayerIDs == [ids.outer])
            #expect((s.history.entries.count, s.history.currentIndex) == entries, "selecting is not an edit")
            click(s, at: Self.boardLeafPoint)
            #expect(s.document.activeLayerID == ids.boardGroup)
            click(s, at: Self.boardLoosePoint)
            #expect(s.document.activeLayerID == ids.boardLoose)
            // Groups stay collapsed with Expand Layer Group on Click off.
            #expect(s.layerRows.rows.contains { $0.id == ids.deep } == false)
        }
    }

    @Test func aDragAfterAGroupModeClickMovesTheWholeGroup() throws {
        try withPreferences {
            let (s, ids) = makeSession(target: .group)
            let start = CGPoint(x: 22.5, y: 4.5)
            s.activeTool.mouseDown(ToolEvent(location: start), s)
            s.activeTool.mouseDragged(ToolEvent(location: CGPoint(x: 32.5, y: 4.5)), s)
            s.activeTool.mouseUp(ToolEvent(location: CGPoint(x: 32.5, y: 4.5)), s)
            #expect(s.document.activeLayerID == ids.outer)
            let deep = try #require(s.document.layer(ids.deep)?.raster)
            // The drag may snap a few pixels; the square left its place and moved right by about 10.
            let xs = (0..<64).filter { deep.pixel(atDocument: IntPoint(x: $0, y: 4)).w > 0 }
            #expect(xs.count == 8 && (28...34).contains(xs.first ?? 0), "the layer inside the group moved: \(xs)")
            #expect(s.historySummary.undoName?.contains("Move") == true)
        }
    }

    // MARK: Expand Layer Group on Click

    @Test func expandOnClickOpensTheCollapsedGroupsAndScrollsTheRowIntoView() throws {
        try withPreferences(expand: true) {
            let (s, ids) = makeSession(target: .layer)
            let list = LayersListController(session: s)
            let view = list.makeView()
            let w = NSWindow(contentRect: NSRect(x: -4000, y: 0, width: 300, height: 90), styleMask: [.titled],
                             backing: .buffered, defer: false)
            w.isReleasedWhenClosed = false
            defer { list.detach(); w.close() }
            w.contentView = view
            view.frame = NSRect(x: 0, y: 0, width: 300, height: 90)
            view.layoutSubtreeIfNeeded()
            #expect(!list.items.contains(.layer(ids.deep)))
            let entries = (s.history.entries.count, s.history.currentIndex)
            click(s, at: Self.deepPoint)
            #expect(s.document.activeLayerID == ids.deep)
            for group in [ids.outer, ids.inner] {
                guard case .group(let g) = s.document.layer(group)?.content else { Issue.record("not a group"); return }
                #expect(g.isExpanded)
            }
            #expect((s.history.entries.count, s.history.currentIndex) == entries, "expanding is not a history step")
            let table = try #require(list.view?.table)
            let row = try #require(list.items.firstIndex(of: .layer(ids.deep)))
            #expect(table.visibleRect.contains(table.rect(ofRow: row)), "the selected row is scrolled into view")
        }
    }

    @Test func expandOnClickStillLetsTheSameClickDrag() throws {
        try withPreferences(expand: true) {
            let (s, ids) = makeSession(target: .layer)
            s.activeTool.mouseDown(ToolEvent(location: CGPoint(x: 22.5, y: 4.5)), s)
            s.activeTool.mouseDragged(ToolEvent(location: CGPoint(x: 26.5, y: 4.5)), s)
            s.activeTool.mouseUp(ToolEvent(location: CGPoint(x: 26.5, y: 4.5)), s)
            let deep = try #require(s.document.layer(ids.deep)?.raster)
            #expect(deep.pixel(atDocument: IntPoint(x: 20, y: 4)).w == 0, "expanding did not end the gesture")
            #expect(s.historySummary.undoName == "Move")
        }
    }

    // MARK: Hover outline

    private func makeCanvas(_ s: EditorSession) -> (CanvasNSView, NSWindow) {
        let canvas = CanvasNSView(session: s)
        let w = NSWindow(contentRect: NSRect(x: -6000, y: 0, width: 600, height: 400), styleMask: [.titled],
                         backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.contentView = canvas
        canvas.frame = CGRect(x: 0, y: 0, width: 600, height: 400)
        canvas.layout()
        s.setViewport(Viewport(zoom: 4, center: CGPoint(x: 32, y: 32)), animated: false)
        return (canvas, w)
    }

    private func hover(_ canvas: CanvasNSView, _ s: EditorSession, at p: IntPoint) {
        let doc = CGPoint(x: Double(p.x) + 0.5, y: Double(p.y) + 0.5)
        canvas.pointerHovered(at: s.viewport.documentToView(doc, viewSize: canvas.bounds.size))
    }

    /// Hovers, waits for the background bounds scan, then hovers again. The wait lets the run loop turn, and the
    /// canvas then clears its pointer because the test window is not key; the second hover reads cached bounds.
    private func hoverSettled(_ canvas: CanvasNSView, _ s: EditorSession, at p: IntPoint) async -> CGRect? {
        hover(canvas, s, at: p)
        await canvas.hoverBounds.settle()
        hover(canvas, s, at: p)
        #expect(canvas.overlay.content.hoverBounds == canvas.hoverBounds.rect, "the overlay shows the outline")
        return canvas.overlay.content.hoverBounds
    }

    private func rect(_ x: Int, _ y: Int, _ w: Int = 8, _ h: Int = 8) -> CGRect {
        CGRect(x: x, y: y, width: w, height: h)
    }

    @Test func hoverOutlinesWhatAClickWouldSelectAndFollowsLayerOrGroup() async {
        let saved = usePreferences()
        defer { MovePreferences.shared = saved }
        let (s, ids) = makeSession(target: .layer)
        let (canvas, w) = makeCanvas(s)
        defer { w.close() }
        #expect(await hoverSettled(canvas, s, at: Self.deepPoint) == rect(20, 2))
        #expect(canvas.hoverBounds.target == ids.deep)
        // Switching Layer/Group while hovering changes the target in place (the options observer refreshes).
        s.options.selection.autoSelectTarget = .group
        canvas.refreshOverlay()
        #expect(canvas.hoverBounds.target == ids.outer)
        #expect(await hoverSettled(canvas, s, at: Self.deepPoint) == rect(20, 2), "a group's bounds are its content's")
        #expect(await hoverSettled(canvas, s, at: Self.boardLeafPoint) == rect(4, 36))
        #expect(canvas.hoverBounds.target == ids.boardGroup)
        #expect(await hoverSettled(canvas, s, at: Self.boardLoosePoint) == rect(40, 40))
        // Hidden layers are not outlined; the background under them is.
        #expect(await hoverSettled(canvas, s, at: Self.hiddenPoint) == rect(0, 0, 64, 64))
        #expect(canvas.hoverBounds.target == ids.background)
        hover(canvas, s, at: Self.lockedPoint)
        #expect(canvas.hoverBounds.target == ids.locked)
        // Auto-Select off, or the setting off: no target, no outline.
        s.options.selection.autoSelectLayer = false
        hover(canvas, s, at: Self.lockedPoint)
        #expect(canvas.hoverBounds.target == nil && canvas.overlay.content.hoverBounds == nil)
        s.options.selection.autoSelectLayer = true
        MovePreferences.shared.showsHoverBounds = false
        hover(canvas, s, at: Self.lockedPoint)
        #expect(canvas.hoverBounds.target == nil && canvas.overlay.content.hoverBounds == nil)
    }

    @Test func hoverOutlineMatchesTheClickTarget() {
        let saved = usePreferences()
        defer { MovePreferences.shared = saved }
        for mode in AutoSelectTarget.allCases {
            let (s, _) = makeSession(target: mode)
            let (canvas, w) = makeCanvas(s)
            defer { w.close() }
            for p in [Self.loosePoint, Self.deepPoint, Self.boardLeafPoint, Self.boardLoosePoint, Self.lockedPoint,
                      Self.hiddenPoint, IntPoint(x: 30, y: 50)] {
                hover(canvas, s, at: p)
                let hovered = canvas.hoverBounds.target
                click(s, at: p)
                #expect(hovered == s.document.activeLayerID, "\(mode) at \(p)")
            }
        }
    }

    @Test func hoverIsHiddenDuringATransformAndADrag() async throws {
        let saved = usePreferences()
        defer { MovePreferences.shared = saved }
        let (s, ids) = makeSession(target: .layer)
        let (canvas, w) = makeCanvas(s)
        defer { w.close() }
        #expect(await hoverSettled(canvas, s, at: Self.loosePoint) == rect(2, 2))
        // A pending Free Transform hides the outline, and hovering while it is pending shows nothing.
        s.selectLayer(ids.loose)
        SelectionTools.beginFreeTransform(s)
        try #require(s.pendingTool(for: .move) != nil)
        #expect(canvas.hoverBounds.target == nil && canvas.overlay.content.hoverBounds == nil)
        hover(canvas, s, at: Self.deepPoint)
        #expect(canvas.hoverBounds.target == nil && canvas.overlay.content.hoverBounds == nil)
        s.activeTool.cancelPending(s)
        #expect(await hoverSettled(canvas, s, at: Self.deepPoint) == rect(20, 2))
        // Mid-drag: a press hides the outline, and nothing shows until the button is released.
        let view = s.viewport.documentToView(CGPoint(x: 22.5, y: 4.5), viewSize: canvas.bounds.size)
        let down = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: canvas.convert(view, to: nil),
                                                   modifierFlags: [], timestamp: 0, windowNumber: w.windowNumber,
                                                   context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        canvas.mouseDown(with: down)
        #expect(canvas.hoverBounds.target == nil && canvas.overlay.content.hoverBounds == nil)
        hover(canvas, s, at: Self.loosePoint)
        canvas.refreshOverlay()
        #expect(canvas.hoverBounds.target == nil && canvas.overlay.content.hoverBounds == nil)
    }

    @Test func undoRemovingTheHoveredLayerMovesTheOutline() async {
        let saved = usePreferences()
        defer { MovePreferences.shared = saved }
        let (s, ids) = makeSession(target: .layer)
        let (canvas, w) = makeCanvas(s)
        defer { w.close() }
        s.perform("Add Square") { $0.layers.append(Self.square("Top", at: IntPoint(x: 1, y: 1))) }
        #expect(await hoverSettled(canvas, s, at: Self.loosePoint) == rect(1, 1))
        let top = canvas.hoverBounds.target
        #expect(top != nil && top != ids.loose)
        hover(canvas, s, at: Self.loosePoint)
        s.undo()
        #expect(canvas.hoverBounds.target == ids.loose, "the outline follows the document after undo")
        #expect(await hoverSettled(canvas, s, at: Self.loosePoint) == rect(2, 2))
    }

    // MARK: Hover bounds from Layers

    @Test func hoveringALayersRowOutlinesItWithAnyTool() async throws {
        let saved = usePreferences()
        defer { MovePreferences.shared = saved }
        do {
            let (s, ids) = makeSession(target: .layer)
            s.setActiveTool(.brush)
            let (canvas, w) = makeCanvas(s)
            defer { w.close() }
            let list = LayersListController(session: s)
            let view = list.makeView()
            let lw = NSWindow(contentRect: NSRect(x: -4000, y: 0, width: 300, height: 600), styleMask: [.titled],
                              backing: .buffered, defer: false)
            lw.isReleasedWhenClosed = false
            defer { list.detach(); lw.close() }
            lw.contentView = view
            view.frame = NSRect(x: 0, y: 0, width: 300, height: 600)
            view.layoutSubtreeIfNeeded()
            let table = try #require(list.view?.table)
            @MainActor func hoverRow(_ id: LayerID) throws {
                let r = table.rect(ofRow: try #require(list.items.firstIndex(of: .layer(id))))
                list.hover(at: NSPoint(x: r.midX, y: r.midY))
            }
            try hoverRow(ids.loose)
            await canvas.hoverBounds.settle()
            #expect(canvas.overlay.content.hoverBounds == rect(2, 2), "the scan's result reaches the overlay by itself")
            #expect(canvas.overlay.hoverMark.isVisible)
            try hoverRow(ids.outer)
            await canvas.hoverBounds.settle()
            #expect(canvas.overlay.content.hoverBounds == rect(20, 2), "a group outlines its content")
            try hoverRow(ids.board)
            await canvas.hoverBounds.settle()
            #expect(canvas.overlay.content.hoverBounds == rect(0, 32, 64, 32), "an artboard outlines the board")
            try hoverRow(ids.empty)
            await canvas.hoverBounds.settle()
            #expect(canvas.overlay.content.hoverBounds == nil, "an empty layer has nothing to outline")
            #expect(!canvas.overlay.hoverMark.isVisible)
            list.hover(at: nil)
            await canvas.hoverBounds.settle()
            #expect(canvas.overlay.content.hoverBounds == nil)
            MovePreferences.shared.showsLayersPanelHoverBounds = false
            try hoverRow(ids.loose)
            await canvas.hoverBounds.settle()
            #expect(canvas.overlay.content.hoverBounds == nil)
        }
    }

    @Test func theOutlineIsHalfPointAlignedUnrotatedAndFollowsARotation() throws {
        let overlay = CanvasOverlayView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        overlay.wantsLayer = true
        var c = CanvasOverlayView.Content()
        c.transform = CGAffineTransform(translationX: 10.3, y: 7.8).scaledBy(x: 2.37, y: 2.37)
        overlay.setContent(c)
        overlay.setHoverBounds(CGRect(x: 3, y: 4, width: 10, height: 6))
        let flat = try #require(overlay.hoverMark.path?.boundingBox)
        for v in [flat.minX, flat.minY, flat.maxX, flat.maxY] {
            #expect(abs(v - v.rounded(.down) - 0.5) < 1e-9, "\(v) sits on a half point")
        }
        c.transform = CGAffineTransform(rotationAngle: .pi / 6).scaledBy(x: 3, y: 3)
        overlay.setContent(c)
        overlay.setHoverBounds(CGRect(x: 3, y: 4, width: 10, height: 6))
        let rotated = try #require(overlay.hoverMark.path)
        let corner = CGPoint(x: 13, y: 4).applying(c.transform)
        #expect(rotated.contains(corner, using: .winding) || rotated.boundingBox.insetBy(dx: -0.01, dy: -0.01).contains(corner))
        #expect(abs(rotated.boundingBox.width - CGRect(x: 3, y: 4, width: 10, height: 6).applying(c.transform).width) < 0.01)
        overlay.setHoverBounds(nil)
        #expect(!overlay.hoverMark.isVisible)
    }

    // MARK: Preferences

    @Test func settingsPersistUnderTheirKeysWithTheirDefaults() {
        let defaults = TestDefaults.make("move-prefs")
        let a = MovePreferences(defaults: defaults)
        #expect(a.showsHoverBounds && !a.expandsGroupsOnClick && a.showsLayersPanelHoverBounds)
        a.showsHoverBounds = false
        a.expandsGroupsOnClick = true
        a.showsLayersPanelHoverBounds = false
        let b = MovePreferences(defaults: defaults)
        #expect(!b.showsHoverBounds && b.expandsGroupsOnClick && !b.showsLayersPanelHoverBounds)
        #expect(defaults.object(forKey: "chroma.move.showLayerBoundsOnHover") as? Bool == false)
        #expect(defaults.object(forKey: "chroma.move.expandLayerGroupOnClick") as? Bool == true)
        #expect(defaults.object(forKey: "chroma.move.showHoverBoundsFromLayers") as? Bool == false)
    }
}
