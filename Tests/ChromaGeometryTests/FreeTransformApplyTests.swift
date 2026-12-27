import ChromaCore
@testable import ChromaRender
@testable import ChromaTestSupport
@testable import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Dispatch
import Metal
import Observation
import Synchronization
import Testing

/// Return on a transform that resamples a lot of pixels: the event ends at once, the pixels are made on a worker, and
/// whatever happens in the meantime either works with the finished transform or drops it.
@MainActor
@Suite(.serialized) struct FreeTransformApplyTests {
    private static let canvas = IntSize(width: 760, height: 640)
    private static let rect = IntRect(x: 60, y: 50, width: 520, height: 430)

    // MARK: Scenes

    private func pixels(_ name: String = "Photo", format: PixelFormat = .rgba8, in rect: IntRect = Self.rect) -> Layer {
        var picture = PixelBuffer(size: rect.size)
        for y in 0..<rect.height {
            for x in 0..<rect.width {
                let color = RGBA(r: Float(x % 97) / 96, g: Float(y % 61) / 60, b: Float((x + y) % 13) / 12, a: x % 29 < 4 ? 0.4 : 1)
                picture.setPixel(x, y, color.premultiplied)
            }
        }
        return Layer.pixels(name, buffer: picture, at: rect.origin, format: format)
    }

    private func session(_ layers: [Layer], format: PixelFormat = .rgba8, mode: ColorMode = .rgb, selection: Selection? = nil,
                         selected: [Layer]? = nil) -> EditorSession {
        let defaults = TestDefaults.make("free-transform-apply")
        let app = AppModel(swatchDefaults: defaults)
        app.openWindow = nil
        app.toolOptions.selection.interpolation = .bilinear
        var document = Document(size: Self.canvas, pixelFormat: format, layers: layers)
        document.colorMode = mode
        document.setActiveLayer((selected ?? [layers[layers.count - 1]])[0].id)
        document.selectedLayerIDs = Set((selected ?? [layers[layers.count - 1]]).map(\.id))
        document.selection = selection
        let session = EditorSession(document: document, name: "Apply", app: app, viewDefaults: defaults)
        session.viewport = Viewport(zoom: 1)
        return session
    }

    private func drag(_ s: EditorSession, from: CGPoint, to: CGPoint, modifiers: ToolModifiers = .control) {
        s.activeTool.mouseDown(ToolEvent(location: from, modifiers: modifiers), s)
        s.activeTool.mouseDragged(ToolEvent(location: to, modifiers: modifiers, timestamp: 1), s)
        s.activeTool.mouseUp(ToolEvent(location: to, modifiers: modifiers, timestamp: 2), s)
    }

    /// Opens the box and drags its last corner in, as the person who reported the wait did.
    private func scale(_ s: EditorSession, _ rect: IntRect = Self.rect) {
        s.beginLayerTransform()
        let corner = CGPoint(x: rect.maxX, y: rect.maxY)
        drag(s, from: corner, to: corner - CGPoint(x: 41, y: 35), modifiers: [.control, .shift])
    }

    private func press(_ key: ToolKey, _ s: EditorSession) -> Bool { s.activeTool.keyDown(key, modifiers: [], s) }
    private func steps(_ s: EditorSession) -> [String] { s.history.entries.dropFirst().map(\.name) }
    private func raster(_ s: EditorSession, _ layer: Layer) -> RasterContent? { s.document.layer(layer.id)?.raster }

    // MARK: Return

    @Test func returnGivesBackControlBeforeTheLayerIsResampled() async throws {
        let photo = pixels()
        let s = session([photo]), reference = session([photo])
        scale(s)
        scale(reference)
        reference.activeTool.commitPending(reference)
        try #require(steps(reference) == ["Free Transform"] && !reference.activeTool.hasPendingState)

        let shown = try #require(s.transformPreview)
        #expect(press(.return, s))
        // Only the main actor publishes, so nothing can have landed since the key.
        #expect(steps(s).isEmpty, "Return made the pixels before it gave back control")
        #expect(s.activeTool.hasPendingState && !s.isFreeTransforming, "the box is closed and its result is on the way")
        #expect(raster(s, photo)?.surface.storageRevision == photo.raster?.surface.storageRevision)
        #expect(s.transformPreview?.source.id == shown.source.id && s.transformPreview?.quad == shown.quad, "the preview stays")

        #expect(await eventually { !s.activeTool.hasPendingState })
        #expect(steps(s) == ["Free Transform"])
        #expect(s.transformPreview == nil)
        #expect(DocPrint(s.document) == DocPrint(reference.document))
        s.undo()
        #expect(raster(s, photo)?.surface.storageRevision == photo.raster?.surface.storageRevision && steps(s) == ["Free Transform"])
    }

    @Test func pixelsAreMadeOffTheMainActorOneMemberAtATime() async throws {
        let layers = [pixels("A"), pixels("B", in: Self.rect.offset(by: IntPoint(x: 21, y: 9)))]
        let s = session(layers, selected: layers)
        scale(s, Self.rect.union(Self.rect.offset(by: IntPoint(x: 21, y: 9))))
        withWorkerHeld {
            // Waiting for the held worker here would never return.
            #expect(press(.return, s))
            #expect(press(.return, s), "a second Return is taken and waits for nothing either")
            #expect(s.activeTool.overlay(s).isEmpty && steps(s).isEmpty)
        }
        #expect(await landed(s))
        #expect(steps(s) == ["Free Transform"])
    }

    /// The canvas shows the preview or the finished layers at every turn of the main actor, never the layers as they were.
    @Test func thePreviewLosesItsHandlesAndStaysUntilTheResultReplacesIt() async throws {
        let photo = pixels()
        let s = session([photo])
        scale(s)
        let open = try #require(s.transformPreview)
        #expect(open.showsHandles)
        var cleared: [Bool] = []
        s.onTransformPreview = { [unowned s] in if $0 == nil { cleared.append(s.activeTool.hasPendingState) } }
        #expect(press(.return, s))
        let applying = try #require(s.transformPreview)
        #expect(!applying.showsHandles && applying.revision != open.revision)
        #expect(applying.source.id == open.source.id && applying.bounds == open.bounds && applying.nearest == open.nearest)
        #expect(await landed(s) { (s.transformPreview != nil) == self.steps(s).isEmpty })
        #expect(cleared.count == 1 && s.transformPreview == nil)
    }

    @Test func canvasDrawsNoHandlesWhileApplying() throws {
        let s = session([pixels()])
        scale(s)
        let open = try #require(s.transformPreview)
        let view = Self.canvas.cgSize
        let viewport = Viewport(zoom: 1, center: CGPoint(x: view.width / 2, y: view.height / 2))
        func frame(_ sample: TransformPreview) throws -> PixelBuffer {
            let compositor = Compositor()
            try compositor.renderViewportFrame(s.document, viewport: viewport, viewSize: view, backingScale: 1, dirty: nil, transform: sample)
            return try read(try #require(compositor.benchmarkDrawable))
        }
        let shown = try frame(open), applying = try frame(open.hidingHandles())
        let corner = open.quad[0].intPoint, inside = open.quad[0].intPoint + IntPoint(x: 60, y: 40)
        #expect(shown.pixel(corner.x, corner.y) == SIMD4(1, 1, 1, 1))
        #expect(applying.pixel(corner.x, corner.y) != SIMD4(1, 1, 1, 1))
        #expect(shown.pixel(inside.x, inside.y) == applying.pixel(inside.x, inside.y), "the pixels are the same")
    }

    @Test func turningTheCheckboxOffAppliesLikeReturn() async throws {
        let s = session([pixels()])
        scale(s)
        let bar = HostedPanel(OptionsBar().environment(s).environment(s.app), size: CGSize(width: 2400, height: OptionMetrics.barHeight),
                              hasKeyboard: true)
        defer { bar.close() }
        func checkbox() -> HostedPanel.Element? { bar.elements.first { $0.label == "Free Transform" && $0.isChecked == true } }
        try #require(bar.wait { checkbox() != nil })
        withWorkerHeld {
            #expect(checkbox()?.node.value(forKey: "accessibilityPerformPress") as? Bool == true)
            #expect(SelectionTools.isApplyingTransform(in: s) && !s.isFreeTransforming && steps(s).isEmpty)
        }
        #expect(await landed(s))
        #expect(steps(s) == ["Free Transform"])
    }

    // MARK: Inside the event

    @Test func smallTransformsApplyInsideTheEvent() throws {
        // 260 × 250 read and about as many written.
        let small = IntRect(x: 60, y: 50, width: 260, height: 250)
        let s = session([pixels(in: small)])
        scale(s, small)
        #expect(press(.return, s) && !s.activeTool.hasPendingState && steps(s) == ["Free Transform"] && s.transformPreview == nil)
    }

    /// The CPU makes the pixels of a bent box, which takes long for a small one too.
    @Test func aSmallWarpGivesBackControlFirst() async throws {
        let s = session([pixels(in: IntRect(x: 60, y: 50, width: 80, height: 80))])
        try apply(.warp, to: s)
        #expect(press(.return, s) && SelectionTools.isApplyingTransform(in: s) && steps(s).isEmpty)
        #expect(await landed(s))
        #expect(steps(s) == ["Warp"])
        // Without a bend the same box is applied like any other.
        s.beginLayerTransform(.warp)
        SelectionTools.transformReadout(s)?.box.map { SelectionTools.enterTransformNumber(80, for: .width, box: $0, in: s) }
        #expect(press(.return, s) && !s.activeTool.hasPendingState && steps(s) == ["Warp", "Free Transform"])
    }

    @Test func movesAndTurnsOfALargeLayerApplyInsideTheEvent() throws {
        let photo = pixels()
        let s = session([photo])
        s.beginLayerTransform()
        drag(s, from: CGPoint(x: 200, y: 200), to: CGPoint(x: 231, y: 188))
        #expect(press(.return, s) && !s.activeTool.hasPendingState && steps(s) == ["Free Transform"])
        #expect(raster(s, photo)?.offset == Self.rect.origin + IntPoint(x: 31, y: -12))
        s.beginLayerTransform()
        s.turnActiveLayer(.clockwise90)
        #expect(press(.return, s) && !s.activeTool.hasPendingState && steps(s).count == 2)
        #expect(raster(s, photo)?.contentBounds()?.size == IntSize(width: Self.rect.height, height: Self.rect.width))
        // Nothing changed: no worker, no step.
        s.beginLayerTransform()
        #expect(press(.return, s) && !s.activeTool.hasPendingState && steps(s).count == 2)
    }

    /// 8-bit and Float32 shapes are drawn again where they land, 16-bit ones keep their pixels.
    @Test func movesOfShapesAreMadeInsideTheEventWhenTheyAreQuick() throws {
        let small = IntRect(x: 60, y: 50, width: 260, height: 250)
        for (rect, kind, others) in [(small, Kind.rgb8, []), (small, .rgb8, [pixels()]), (Self.rect, .rgb16, [])] {
            let layer = shape(in: rect, kind)
            let s = session(others + [layer], format: kind.format, selected: [layer] + others)
            s.beginLayerTransform()
            moveByWholePixels(s)
            #expect(press(.return, s) && !s.activeTool.hasPendingState && steps(s) == ["Free Transform"], "\(rect) \(kind)")
            #expect(raster(s, layer)?.contentBounds() == layer.raster?.contentBounds()?.offset(by: IntPoint(x: 31, y: -12)))
        }
    }

    // MARK: The same bytes

    enum Edit: CaseIterable { case scale, rotate, perspective, warp }
    enum Kind: CaseIterable {
        case rgb8, rgb16, rgb32, lab16, gray8, gray16, bitmap
        var format: PixelFormat { [.rgb16, .lab16, .gray16].contains(self) ? .rgba16u : self == .rgb32 ? .rgba32f : .rgba8 }
        var mode: ColorMode {
            switch self {
            case .rgb8, .rgb16, .rgb32: .rgb
            case .lab16: .lab
            case .gray8, .gray16: .grayscale
            case .bitmap: .bitmap
            }
        }
    }

    private func apply(_ edit: Edit, to s: EditorSession) throws {
        s.beginLayerTransform([.scale: .scale, .rotate: .rotate, .perspective: .perspective, .warp: .warp][edit])
        let readout = try #require(SelectionTools.transformReadout(s)), box = try #require(readout.box)
        switch edit {
        case .scale:
            SelectionTools.enterTransformNumber(91, for: .width, box: box, in: s)
            SelectionTools.enterTransformNumber(83, for: .height, box: box, in: s)
        case .rotate: SelectionTools.enterTransformNumber(7, for: .angle, box: box, in: s)
        case .perspective:
            let corner = try #require(s.transformPreview?.quad.first ?? corners(s).first)
            drag(s, from: corner, to: corner + CGPoint(x: 38, y: 0))
        case .warp: SelectionTools.setWarpStyle(.arc, box: box, in: s)
        }
        try #require(s.transformPreview?.isIdentity == false)
    }

    private func corners(_ s: EditorSession) -> [CGPoint] {
        for case .handles(let points) in s.activeTool.overlay(s) { return points }
        return []
    }

    /// Applies one edit twice, on the worker and by the barrier that commands use, and compares everything it writes.
    private func compare(_ edit: Edit, _ comment: Comment, _ make: () throws -> EditorSession) async throws {
        try await compare(comment, step: edit == .warp ? "Warp" : "Free Transform", make) { try apply(edit, to: $0) }
    }

    private func compare(_ comment: Comment, step: String = "Free Transform", _ make: () throws -> EditorSession,
                         edit: (EditorSession) throws -> Void) async throws {
        let s = try make(), reference = try make()
        try edit(s)
        try edit(reference)
        reference.activeTool.commitPending(reference)
        #expect(press(.return, s))
        #expect(s.activeTool.hasPendingState && steps(s).isEmpty, comment)
        #expect(await landed(s))
        #expect(steps(s) == steps(reference) && steps(s) == [step], comment)
        for (made, expected) in [(s.document, reference.document), (s.committedDocument, reference.committedDocument)] {
            #expect(DocPrint(made) == DocPrint(expected), comment)
            #expect(made.selection?.mask == expected.selection?.mask, comment)
            for (a, b) in zip(made.allLayers, expected.allLayers) {
                #expect(a.raster?.offset == b.raster?.offset && a.raster?.declaredExtent == b.raster?.declaredExtent, comment)
                #expect(a.mask?.wordBuffer == b.mask?.wordBuffer && a.mask?.adjustments == b.mask?.adjustments, comment)
                #expect(a.vectorMask?.path.subpaths == b.vectorMask?.path.subpaths, comment)
                #expect(a.vectorMask?.adjustments == b.vectorMask?.adjustments && a.style == b.style, comment)
            }
        }
    }

    private func moveByWholePixels(_ s: EditorSession) {
        drag(s, from: CGPoint(x: 200, y: 200), to: CGPoint(x: 231, y: 188))
    }

    private func shape(in rect: IntRect, _ kind: Kind) -> Layer {
        let shape = ShapeContent(kind: .ellipse, rect: rect.cgRect, fill: RGBA(r: 0.8, g: 0.2, b: 0.1), stroke: .black, strokeWidth: 5)
        return Layer(name: "Shape", content: .shape(shape, rendered: ShapeRenderer.render(shape, colorSpace: ColorProfile.sRGB.cgColorSpace,
                                                                                          format: kind.format)))
    }

    private func mask(words: Bool) -> LayerMask {
        let size = IntSize(width: 480, height: 400)
        var mask = LayerMask(size: size, fill: 255, origin: IntPoint(x: 75, y: 62))
        if words {
            mask.setWordBuffer(GrayMask16(size: size, data: (0..<size.area).map { UInt16(truncatingIfNeeded: $0 &* 40503) }))
        } else {
            mask.buffer = GrayBuffer(width: size.width, height: size.height, data: (0..<size.area).map { UInt8(truncatingIfNeeded: $0 &* 37) })
        }
        mask.adjustments = MaskAdjustments(density: 0.8, feather: 6)
        return mask
    }

    private func vectorMask() throws -> VectorMask {
        let points = [CGPoint(x: 90, y: 80), CGPoint(x: 540, y: 95), CGPoint(x: 500, y: 450), CGPoint(x: 110, y: 420)]
        return try #require(VectorMask(path: VectorPath(name: "Clip", subpaths: [
            Subpath(anchors: points.map { PathAnchor($0) }, isClosed: true)
        ])))
    }

    @Test(arguments: Kind.allCases, Edit.allCases)
    func aMaskedLayerIsTheSameToTheByte(_ kind: Kind, _ edit: Edit) async throws {
        var photo = pixels(format: kind.format)
        photo.mask = mask(words: kind.format == .rgba16u)
        photo.vectorMask = try vectorMask()
        var style = LayerStyle()
        style.dropShadow = DropShadowEffect()
        photo.style = style
        try await compare(edit, "\(kind) \(edit)") { session([photo], format: kind.format, mode: kind.mode) }
    }

    @Test(arguments: [Edit.scale, .rotate, .perspective], [Kind.rgb8, .gray16, .rgb32])
    func aSetOfLayersIsTheSameToTheByte(_ edit: Edit, _ kind: Kind) async throws {
        let space = ColorProfile.sRGB.cgColorSpace
        let shape = ShapeContent(kind: .ellipse, rect: CGRect(x: 90, y: 90, width: 300, height: 220), fill: RGBA(r: 0.8, g: 0.2, b: 0.1),
                                 stroke: .black, strokeWidth: 5)
        var layers = [pixels("A", format: kind.format), pixels("B", format: kind.format, in: IntRect(x: 100, y: 120, width: 330, height: 300)),
                      Layer(name: "Shape", content: .shape(shape, rendered: ShapeRenderer.render(shape, colorSpace: space, format: kind.format)))]
        layers[1].mask = mask(words: kind.format == .rgba16u)
        if edit != .perspective {
            let text = TextContent(string: "Type", fontSize: 70, color: .black, origin: CGPoint(x: 120, y: 130))
            layers.append(Layer(name: "Type", content: .text(text, rendered: TextRenderer.render(text, colorSpace: space, format: kind.format))))
        }
        let group = Layer.group("Group", children: layers), backdrop = pixels("Backdrop", format: kind.format)
        try await compare(edit, "\(kind) \(edit)") {
            session([backdrop, group], format: kind.format, mode: kind.mode, selected: [group])
        }
    }

    @Test(arguments: [Edit.rotate, .warp], [Kind.rgb8, .rgb16, .rgb32])
    func aLiftedSelectionIsTheSameToTheByte(_ edit: Edit, _ kind: Kind) async throws {
        var coverage = GrayBuffer(size: Self.canvas)
        for y in 90..<420 { for x in 100..<500 { coverage[x, y] = UInt8(min(255, 40 + (x - 100) * 2)) } }
        let photo = pixels(format: kind.format)
        try await compare(edit, "\(kind) \(edit)") { session([photo], format: kind.format, selection: Selection(mask: coverage)) }
    }

    enum Redrawn: CaseIterable { case shape, text, hardSelection, softSelection }

    /// These are drawn or composited again even where every sample moves by whole pixels.
    @Test(arguments: Redrawn.allCases, [Kind.rgb8, .rgb16, .rgb32])
    func aWholePixelMoveThatMakesPixelsIsTheSameToTheByte(_ content: Redrawn, _ kind: Kind) async throws {
        // Stored 16-bit pixels of a shape or text move as they are.
        if kind == .rgb16, content == .shape || content == .text { return }
        let layer: Layer, selection: Selection?
        switch content {
        case .shape: (layer, selection) = (shape(in: Self.rect, kind), nil)
        case .text:
            let text = TextContent(string: "Type", fontSize: 330, color: .black, origin: CGPoint(x: 40, y: 60))
            let raster = TextRenderer.render(text, colorSpace: ColorProfile.sRGB.cgColorSpace, format: kind.format)
            (layer, selection) = (Layer(name: "Type", content: .text(text, rendered: raster)), nil)
        case .hardSelection, .softSelection:
            var coverage = GrayBuffer(size: Self.canvas)
            for y in 90..<420 { for x in 100..<500 { coverage[x, y] = content == .hardSelection ? 255 : UInt8(min(255, 40 + (x - 100) * 2)) } }
            (layer, selection) = (pixels(format: kind.format), Selection(mask: coverage))
        }
        try await compare("\(content) \(kind)") { session([layer], format: kind.format, selection: selection) } edit: { s in
            s.beginLayerTransform()
            moveByWholePixels(s)
            try #require(s.transformPreview?.isIdentity == false)
        }
    }

    // MARK: What comes before it lands

    /// Presses Return and does `next` while the worker still has the job.
    private func applied(_ layers: [Layer]? = nil, selected: [Layer]? = nil, then next: (EditorSession) throws -> Void) async throws -> EditorSession {
        let s = session(layers ?? [pixels("Under"), pixels()], selected: selected)
        scale(s)
        try #require(press(.return, s) && steps(s).isEmpty && SelectionTools.isApplyingTransform(in: s))
        try next(s)
        return s
    }

    /// Lets anything still queued for the main actor arrive.
    private func settle() async {
        for _ in 0..<2 {
            await withCheckedContinuation { done in
                TransformWorker.queue.async { DispatchQueue.main.async { done.resume() } }
            }
        }
    }

    @Test func undoTakesTheTransformBackAndRedoBringsIt() async throws {
        let photo = pixels()
        let s = try await applied([photo]) { $0.undo() }
        #expect(steps(s) == ["Free Transform"] && s.history.canRedo && !s.history.canUndo)
        #expect(raster(s, photo)?.surface.storageRevision == photo.raster?.surface.storageRevision && s.transformPreview == nil)
        await settle()
        #expect(s.history.canRedo && !s.activeTool.hasPendingState, "a late result changes nothing")
        s.redo()
        #expect(raster(s, photo)?.contentBounds()?.width == Self.rect.width - 41)
    }

    @Test func redoFindsNothingAfterTheTransform() async throws {
        let photo = pixels()
        let s = session([photo])
        s.newLayer()
        s.undo()
        scale(s)
        try #require(press(.return, s) && s.history.canRedo)
        s.redo()
        #expect(steps(s) == ["Free Transform"] && s.document.layers.count == 1)
        await settle()
        #expect(steps(s) == ["Free Transform"])
    }

    @Test func commandsReadTheFinishedTransform() async throws {
        let width = Self.rect.width - 41
        let photo = pixels()
        let commands: [(String, [String], @MainActor (EditorSession) -> Void)] = [
            ("save", [], { $0.endPendingToolEdits() }),
            ("new layer", ["New Layer"], { $0.newLayer() }),
            ("guide", ["New Guide"], { $0.addGuide(.vertical, at: 30) }),
            ("tool", [], { $0.selectTool(.brush) }),
            ("focus", [], { s in s.selectLayer(s.document.layers[0].id) }),
        ]
        for (name, more, command) in commands {
            let s = try await applied([pixels("Under"), photo], then: command)
            #expect(steps(s) == ["Free Transform"] + more, "\(name)")
            #expect(raster(s, photo)?.contentBounds()?.width == width, "\(name)")
            #expect(s.committedDocument.layer(photo.id)?.raster?.contentBounds()?.width == width, "\(name)")
            #expect(s.pendingTool(for: .move) == nil && s.transformPreview == nil, "\(name)")
            await settle()
            #expect(steps(s) == ["Free Transform"] + more, "\(name), later")
        }
    }

    @Test func openingAGroupKeepsTheTransform() async throws {
        let photo = pixels(), group = Layer.group("Group", children: [photo])
        let s = try await applied([pixels("Under"), group], selected: [photo]) { $0.setGroupDisclosure(group.id, expanded: false) }
        #expect(steps(s) == ["Free Transform"] && raster(s, photo)?.contentBounds()?.width == Self.rect.width - 41)
        guard case .group(let content)? = s.document.layer(group.id)?.content else { Issue.record("no group"); return }
        #expect(!content.isExpanded)
    }

    @Test func aNewDragMovesTheFinishedTransform() async throws {
        let photo = pixels()
        let s = try await applied([photo]) { s in
            self.drag(s, from: CGPoint(x: 200, y: 200), to: CGPoint(x: 217, y: 206))
            _ = self.press(.right, s)
        }
        #expect(steps(s) == ["Free Transform", "Move", "Move"])
        let bounds = try #require(raster(s, photo)?.contentBounds())
        #expect(bounds == IntRect(x: 78, y: 56, width: Self.rect.width - 41, height: Self.rect.height - 35))
        await settle()
        #expect(raster(s, photo)?.contentBounds() == bounds)
    }

    @Test func aNudgeAndANewBoxStartFromTheFinishedTransform() async throws {
        let photo = pixels()
        let nudged = try await applied([photo]) { #expect(self.press(.down, $0)) }
        #expect(steps(nudged) == ["Free Transform", "Move"] && raster(nudged, photo)?.contentBounds()?.y == Self.rect.y + 1)
        let boxed = try await applied([photo]) { $0.beginLayerTransform() }
        #expect(steps(boxed) == ["Free Transform"] && boxed.isFreeTransforming)
        #expect(corners(boxed).first == Self.rect.origin.cgPoint && corners(boxed)[safe: 4] == CGPoint(x: 539, y: 445))
        #expect(press(.escape, boxed) && steps(boxed) == ["Free Transform"])
    }

    @Test func againRepeatsTheTransformThatIsLanding() async throws {
        let photo = pixels()
        let s = session([photo])
        s.beginLayerTransform()
        drag(s, from: CGPoint(x: 200, y: 200), to: CGPoint(x: 210, y: 200))
        try #require(press(.return, s) && steps(s) == ["Free Transform"])
        s.undo()
        scale(s)
        try #require(press(.return, s) && SelectionTools.isApplyingTransform(in: s))
        s.transformAgain()
        #expect(steps(s) == ["Free Transform", "Transform Again"])
        let width = Double(Self.rect.width), once = width - 41
        #expect(abs(Double(raster(s, photo)?.contentBounds()?.width ?? 0) - once * once / width) <= 1, "it scales again instead of moving")
    }

    @Test func againIsAvailableWhileTheFirstTransformIsApplied() async throws {
        let s = session([pixels()])
        let none = "Apply a transform first."
        #expect(s.transformAgainReason == none)
        // The menu follows what it has read.
        let changed = Mutex(false)
        withObservationTracking { _ = s.transformAgainReason } onChange: { changed.withLock { $0 = true } }
        scale(s)
        #expect(s.transformAgainReason == nil && changed.withLock { $0 }, "an open box can be repeated")
        withWorkerHeld {
            #expect(press(.return, s))
            #expect(s.transformAgainReason == nil)
            changed.withLock { $0 = false }
            withObservationTracking { _ = s.transformAgainReason } onChange: { changed.withLock { $0 = true } }
            #expect(press(.escape, s))
            #expect(s.transformAgainReason == none && changed.withLock { $0 }, "nothing was applied")
            scale(s)
            #expect(press(.return, s) && s.transformAgainReason == nil)
        }
        #expect(await landed(s))
        #expect(steps(s) == ["Free Transform"] && s.transformAgainReason == nil)

        let early = try await applied { #expect($0.transformAgainReason == nil); $0.transformAgain() }
        #expect(steps(early) == ["Free Transform", "Transform Again"] && early.transformAgainReason == nil)
    }

    /// The box that is open is the one to repeat, whatever was applied before it.
    @Test(arguments: [false, true])
    func againAppliesTheOpenBoxAndRepeatsIt(hasEarlier: Bool) throws {
        let photo = pixels()
        let s = session([photo])
        if hasEarlier { try moveAndUndo(s) }
        scale(s)
        #expect(s.transformAgainReason == nil)
        s.transformAgain()
        #expect(steps(s) == ["Free Transform", "Transform Again"])
        #expect(!s.isFreeTransforming && s.transformPreview == nil)
        let width = Double(Self.rect.width), once = width - 41
        #expect(abs(Double(raster(s, photo)?.contentBounds()?.width ?? 0) - once * once / width) <= 1, "it scales twice")
        s.undo()
        #expect(raster(s, photo)?.contentBounds()?.width == Self.rect.width - 41)
    }

    @Test func againTakesANumberStillInItsField() throws {
        let photo = pixels()
        let s = session([photo])
        s.beginLayerTransform()
        let readout = try #require(SelectionTools.transformReadout(s)), box = try #require(readout.box)
        SelectionTools.typeTransformNumber(readout.numbers.x + 12, for: .x, box: box, in: s)
        #expect(s.transformAgainReason == nil)
        s.transformAgain()
        #expect(steps(s) == ["Free Transform", "Transform Again"])
        #expect(raster(s, photo)?.contentBounds() == Self.rect.offset(by: IntPoint(x: 24, y: 0)))
    }

    /// Again moves selected pixels again only while some are selected. Once the open box has taken all of them off the
    /// canvas, the rest of the layer isn't what the person was transforming.
    @Test(arguments: [PixelFormat.rgba8, .rgba16u, .rgba32f], [20.0, 740])
    func againNeverMovesPixelsThatWereNotSelected(format: PixelFormat, distance: Double) throws {
        let area = IntRect(x: 10, y: 10, width: 30, height: 30)
        let layer = Layer.pixels("Paint", buffer: PixelBuffer(width: 30, height: 30, fill: .black), at: area.origin, format: format)
        let s = session([layer], format: format,
                        selection: Selection(rect: IntRect(x: 30, y: 10, width: 10, height: 30), canvas: Self.canvas))
        s.beginLayerTransform()
        let readout = try #require(SelectionTools.transformReadout(s)), box = try #require(readout.box)
        SelectionTools.enterTransformNumber(readout.numbers.x + distance, for: .x, box: box, in: s)
        s.transformAgain()
        let leaves = distance > 700
        #expect(steps(s) == (leaves ? ["Free Transform"] : ["Free Transform", "Transform Again"]))
        #expect((s.document.selection == nil) == leaves && !s.isFreeTransforming)
        #expect(s.statusMessage == (leaves ? "The transform left nothing selected on the canvas, so it wasn't repeated." : nil))
        func alpha(_ x: Int) -> Float? { raster(s, layer)?.pixel(atDocument: IntPoint(x: x, y: 15)).w }
        #expect(alpha(15) == 1 && alpha(29) == 1, "pixels that weren't selected stay")
        #expect(alpha(35) == 0 && alpha(75) == (leaves ? 0 : 1))
        s.undo()
        if leaves { #expect(alpha(35) == 1 && s.document.selection != nil && !s.history.canUndo) }
    }

    /// An untouched box has nothing to repeat, so Again does what it would after Return.
    @Test func againWithAnUntouchedBoxRepeatsTheEarlierTransform() throws {
        let photo = pixels()
        let s = session([photo])
        s.beginLayerTransform()
        s.transformAgain()
        #expect(s.statusMessage == "Apply a transform first.")
        #expect(steps(s).isEmpty && s.isFreeTransforming, "a refused command leaves the box open")
        #expect(press(.escape, s))
        try moveAndUndo(s)
        s.beginLayerTransform()
        s.transformAgain()
        #expect(steps(s) == ["Transform Again"] && !s.isFreeTransforming)
        #expect(raster(s, photo)?.contentBounds() != Self.rect)
    }

    /// Numbers no box takes: no width, a skew that leaves nothing to see and a size past the limits.
    nonisolated static let refusedNumbers: [(field: TransformField, value: Double)] = [(.width, 0), (.horizontalSkew, 90), (.width, 1e11)]

    /// A number the box refuses isn't an untouched box. Again stops with what the field said, for as long as it is there.
    @Test(arguments: refusedNumbers.indices, [(false, false), (false, true), (true, false), (true, true)])
    func againStopsAtANumberTheBoxRefuses(number: Int, state: (hasEarlier: Bool, isChanged: Bool)) throws {
        let photo = pixels(), typed = Self.refusedNumbers[number]
        let s = session([photo])
        if state.hasEarlier { try moveAndUndo(s) }
        let before = steps(s)
        if state.isChanged { scale(s) } else { s.beginLayerTransform() }
        let quad = corners(s), readout = try #require(SelectionTools.transformReadout(s)), box = try #require(readout.box)
        SelectionTools.typeTransformNumber(typed.value, for: typed.field, box: box, in: s)
        for _ in 0..<2 {
            s.statusMessage = nil
            s.transformAgain()
            #expect(s.statusMessage?.isEmpty == false && s.statusMessage != "Apply a transform first.", "\(s.statusMessage ?? "no message")")
            #expect(s.isFreeTransforming && readout.box == box && corners(s) == quad, "the box stays as it was")
            #expect(steps(s) == before && raster(s, photo)?.contentBounds() == Self.rect)
        }
        // Escape in the field takes the number back, and the box is what it was without it.
        SelectionTools.typeTransformNumber(nil, for: typed.field, box: box, in: s)
        s.transformAgain()
        let expected = state.isChanged ? ["Free Transform", "Transform Again"] : state.hasEarlier ? ["Transform Again"] : []
        #expect(steps(s) == expected && s.isFreeTransforming == expected.isEmpty)
    }

    /// Turning the box or changing its options doesn't make a refused number acceptable while its field still shows it, and
    /// nothing but the field enters it.
    @Test func aRefusedNumberIsNeitherForgottenNorAppliedLater() throws {
        let photo = pixels(), s = session([photo])
        s.beginLayerTransform()
        let readout = try #require(SelectionTools.transformReadout(s)), box = try #require(readout.box)
        s.options.selection.linksTransformSize = true
        SelectionTools.typeTransformNumber(1e11, for: .width, box: box, in: s)
        s.transformAgain()
        s.turnActiveLayer(.clockwise90)
        SelectionTools.setTransformReference(.topLeft, box: box, in: s)
        s.options.selection.linksTransformSize = false
        // Scrubbing another label leaves the field alone.
        SelectionTools.enterTransformNumber(readout.numbers.height, for: .height, box: box, in: s)
        let turned = corners(s)
        s.statusMessage = nil
        s.transformAgain()
        #expect(s.statusMessage == "The box can't take the number in the options bar. Change it, or press Escape there.")
        #expect(steps(s).isEmpty && s.isFreeTransforming && corners(s) == turned)
        // Leaving the field ends that. The number doesn't go in, and Again applies and repeats the turn.
        SelectionTools.enterTransformNumber(1e11, for: .width, box: box, in: s)
        #expect(corners(s) == turned)
        s.transformAgain()
        #expect(steps(s) == ["Free Transform", "Transform Again"] && !s.isFreeTransforming)
        #expect(raster(s, photo)?.contentBounds()?.size == Self.rect.size)
    }

    /// Escape takes a refused number back. The same number typed or stepped to later is a new one.
    @Test func aRefusedNumberCanBeEnteredAgainAfterEscape() throws {
        let s = session([pixels()])
        s.beginLayerTransform()
        let box = try #require(SelectionTools.transformReadout(s)?.box)
        SelectionTools.typeTransformNumber(0, for: .width, box: box, in: s)
        s.transformAgain()
        SelectionTools.typeTransformNumber(nil, for: .width, box: box, in: s)
        s.statusMessage = nil
        SelectionTools.enterTransformNumber(0, for: .width, box: box, in: s)
        #expect(s.statusMessage == "Width and height must be at least 0.1%. A negative number flips.")
        // Two half turns come back to where the box began, which nothing refuses.
        s.statusMessage = nil
        s.turnActiveLayer(.half)
        s.turnActiveLayer(.half)
        #expect(s.statusMessage == nil && SelectionTools.transformReadout(s)?.numbers.angle == 0)
    }

    /// A box around pixels this far apart can open, but is too large to be drawn anywhere else.
    @Test(arguments: [90.0, 180, -90, 91]) func anExactAngleTheBoxRefusesSaysWhy(angle: Double) throws {
        var sparse = TiledSurface(format: .rgba8)
        sparse.write(PixelBuffer(width: 1, height: 1, fill: .black), at: IntPoint(x: 1, y: 1))
        sparse.write(PixelBuffer(width: 1, height: 1, fill: .black), at: IntPoint(x: 9000, y: 9000))
        let s = session([Layer(name: "Sparse", content: .pixels(RasterContent(surface: sparse)))])
        s.beginLayerTransform()
        let box = try #require(SelectionTools.transformReadout(s)?.box), quad = corners(s)
        s.statusMessage = nil
        SelectionTools.typeTransformNumber(angle, for: .angle, box: box, in: s)
        s.transformAgain()
        #expect(s.statusMessage == "The transform exceeds the supported raster dimensions.")
        #expect(steps(s).isEmpty && s.isFreeTransforming && corners(s) == quad)
    }

    /// The earlier perspective can't go to a type layer, so its open box stays.
    @Test func aRefusedAgainLeavesTheBoxOpen() throws {
        let photo = pixels()
        let text = TextContent(string: "Type", fontSize: 90, color: .black, origin: CGPoint(x: 40, y: 60))
        let type = Layer(name: "Type", content: .text(text, rendered: TextRenderer.render(text, colorSpace: ColorProfile.sRGB.cgColorSpace)))
        let s = session([type, photo])
        s.beginLayerTransform(.distort)
        let corner = try #require(corners(s).first)
        drag(s, from: corner, to: corner + CGPoint(x: 15, y: 9))
        s.activeTool.commitPending(s)
        try #require(steps(s) == ["Free Transform"])
        s.selectLayer(type.id)
        s.beginLayerTransform()
        s.statusMessage = nil
        s.transformAgain()
        #expect(s.statusMessage == "Convert “Type” to a shape or rasterize it to use perspective.")
        #expect(steps(s) == ["Free Transform"] && s.isFreeTransforming)
    }

    /// The box can be shown, but applying it is refused. Again says so and doesn't fall back to an earlier transform.
    @Test(arguments: [false, true])
    func againDoesNothingAfterARefusedBox(hasEarlier: Bool) throws {
        let layer = try outline(), photo = pixels()
        let s = session([photo, layer], selected: [layer, photo])
        if hasEarlier { try moveAndUndo(s) }
        let before = steps(s)
        try openRefused(s)
        s.transformAgain()
        #expect(s.statusMessage?.contains("horizon") == true, "\(s.statusMessage ?? "no message")")
        #expect(steps(s) == before && !s.history.canUndo && raster(s, photo)?.contentBounds() == Self.rect)
        #expect(!s.activeTool.hasPendingState && s.transformPreview == nil)
    }

    @Test func aHistoryJumpAndASnapshotFindTheFinishedTransform() async throws {
        let photo = pixels(), width = Self.rect.width - 41
        let jumped = try await applied([photo]) { $0.jumpToHistory(0) }
        #expect(steps(jumped) == ["Free Transform"] && jumped.history.canRedo && !jumped.history.canUndo)
        #expect(raster(jumped, photo)?.surface.storageRevision == photo.raster?.surface.storageRevision)
        await settle()
        #expect(jumped.history.canRedo && jumped.pendingTool(for: .move) == nil && jumped.transformPreview == nil)
        jumped.redo()
        #expect(raster(jumped, photo)?.contentBounds()?.width == width)

        var id: HistorySnapshot.ID?
        let kept = try await applied([photo]) { id = $0.takeSnapshot() }
        let snapshot = try #require(id.flatMap { kept.snapshots[$0] })
        #expect(snapshot.document.layer(photo.id)?.raster?.contentBounds()?.width == width)
        #expect(steps(kept) == ["Free Transform"] && raster(kept, photo)?.contentBounds()?.width == width)
        await settle()
        #expect(steps(kept) == ["Free Transform"])
    }

    /// Return during a drag closes the box while the button is down.
    @Test func theReleaseAfterReturnWaitsForNothing() async throws {
        let photo = pixels()
        let s = session([photo])
        s.beginLayerTransform()
        let corner = CGPoint(x: Self.rect.maxX, y: Self.rect.maxY)
        s.activeTool.mouseDown(ToolEvent(location: corner, modifiers: [.control, .shift]), s)
        s.activeTool.mouseDragged(ToolEvent(location: corner - CGPoint(x: 41, y: 35), modifiers: [.control, .shift]), s)
        try withWorkerHeld {
            try #require(press(.return, s))
            s.activeTool.mouseDragged(ToolEvent(location: corner, modifiers: .control), s)
            s.activeTool.modifiersChanged(.shift, s)
            s.activeTool.mouseUp(ToolEvent(location: corner, modifiers: .control), s)
            #expect(steps(s).isEmpty && SelectionTools.isApplyingTransform(in: s))
        }
        #expect(await landed(s))
        #expect(steps(s) == ["Free Transform"] && raster(s, photo)?.contentBounds()?.width == Self.rect.width - 41)
    }

    // MARK: No result

    /// The tool has nothing left and takes the next box from open to applied.
    private func expectReady(_ s: EditorSession, after before: [String], _ comment: Comment) async {
        #expect(s.pendingTool(for: .move) == nil && s.transformPreview == nil && !s.isFreeTransforming, comment)
        await settle()
        #expect(steps(s) == before && s.transformPreview == nil, comment)
        s.beginLayerTransform()
        #expect(s.isFreeTransforming, comment)
        SelectionTools.transformReadout(s)?.box.map { SelectionTools.enterTransformNumber(80, for: .width, box: $0, in: s) }
        #expect(press(.return, s) && s.activeTool.hasPendingState, comment)
        #expect(await landed(s), comment)
        #expect(steps(s) == before + ["Free Transform"], comment)
    }

    @Test func escapeDropsTheSubmittedTransform() async throws {
        let photo = pixels()
        let s = session([photo])
        let revision = s.document.activeLayer?.raster?.surface.storageRevision
        scale(s)
        withWorkerHeld {
            #expect(press(.return, s) && press(.escape, s))
            #expect(!s.activeTool.hasPendingState && s.transformPreview == nil && !s.isFreeTransforming)
        }
        #expect(raster(s, photo)?.offset == Self.rect.origin && raster(s, photo)?.surface.storageRevision == revision)
        await expectReady(s, after: [], "Escape")
    }

    @Test func theLateEndOfACancelledTransformLeavesTheNextOneAlone() async throws {
        let photo = pixels()
        let s = session([photo])
        scale(s)
        #expect(press(.return, s) && press(.escape, s))
        // The cancelled job has ended and its callback waits for the main actor.
        TransformWorker.queue.sync {}
        scale(s)
        let shown = try #require(s.transformPreview)
        // Comes after that callback and before the one of the job that Return submits.
        var between: [Bool] = []
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                between = [SelectionTools.isApplyingTransform(in: s), self.steps(s).isEmpty, s.transformPreview?.source.id == shown.source.id]
            }
        }
        #expect(press(.return, s) && SelectionTools.isApplyingTransform(in: s))
        #expect(await landed(s))
        #expect(between == [true, true, true])
        #expect(steps(s) == ["Free Transform"] && raster(s, photo)?.contentBounds()?.width == Self.rect.width - 41)
        await expectReady(s, after: ["Free Transform"], "after a cancelled one")
    }

    enum Deletion: CaseIterable { case panel, key, group }

    @Test(arguments: Deletion.allCases)
    func deletingALayerBeingTransformedDropsTheTransform(_ deletion: Deletion) async throws {
        let photo = pixels(), other = pixels("Other"), group = Layer.group("Group", children: [photo, other])
        let s = session([pixels("Under"), group], selected: [photo, other])
        scale(s)
        withWorkerHeld {
            #expect(press(.return, s) && steps(s).isEmpty)
            // Waiting for the held worker would never return.
            switch deletion {
            case .panel: s.deleteLayers([photo.id])
            case .key: #expect(s.deleteSelectedPixelsIfPossible())
            case .group: s.deleteLayers([group.id])
            }
        }
        #expect(s.document.layer(photo.id) == nil && steps(s).count == 1 && steps(s) != ["Free Transform"])
        if deletion == .panel { #expect(raster(s, other)?.contentBounds() == Self.rect) }
        await settle()
        #expect(s.document.layer(photo.id) == nil && s.committedDocument.layer(photo.id) == nil)
        // The group went or is empty.
        if deletion != .panel { s.selectLayer(s.document.layers[0].id) }
        await expectReady(s, after: steps(s), "\(deletion)")
    }

    @Test func deletingAnotherLayerAppliesTheTransformFirst() async throws {
        let under = pixels("Under"), photo = pixels()
        let s = try await applied([under, photo], selected: [photo]) { $0.deleteLayers([under.id]) }
        #expect(steps(s) == ["Free Transform", "Delete Layer"] && raster(s, photo)?.contentBounds()?.width == Self.rect.width - 41)
    }

    @Test func aRefusedDeleteLeavesTheTransformToLand() async throws {
        let photo = pixels()
        let s = try await applied([photo]) {
            #expect(!$0.deleteSelectedPixelsIfPossible() || $0.statusMessage != nil)
            #expect(SelectionTools.isApplyingTransform(in: $0) && self.steps($0).isEmpty, "it waited for the transform")
        }
        #expect(await landed(s))
        #expect(steps(s) == ["Free Transform"] && s.document.layers.count == 1)
    }

    /// Everything in the session settles tools before it writes. This writes past that boundary.
    @Test(arguments: [false, true])
    func aNewerDocumentIsNeverReplaced(committed: Bool) async throws {
        let photo = pixels()
        let s = try await applied([photo]) { s in
            s.document.updateLayer(photo.id) { $0.opacity = 0.25 }
            if committed { s.commit("Elsewhere") }
        }
        #expect(await landed(s))
        #expect(s.document.layer(photo.id)?.opacity == 0.25 && raster(s, photo)?.contentBounds() == Self.rect)
        await expectReady(s, after: committed ? ["Elsewhere"] : [], "stale")
    }

    /// A press on the canvas finds the stale job before its result arrives.
    @Test func aGestureOverAStaleTransformStartsFromTheNewerDocument() async throws {
        let photo = pixels()
        let s = try await applied([photo]) { s in
            s.document.updateLayer(photo.id) { $0.opacity = 0.25 }
            s.commit("Elsewhere")
            self.drag(s, from: CGPoint(x: 200, y: 200), to: CGPoint(x: 210, y: 200))
        }
        #expect(steps(s) == ["Elsewhere", "Move"] && s.document.layer(photo.id)?.opacity == 0.25)
        #expect(raster(s, photo)?.contentBounds() == Self.rect.offset(by: IntPoint(x: 10, y: 0)))
        await expectReady(s, after: ["Elsewhere", "Move"], "stale gesture")
    }

    /// An outline whose far control point crosses the horizon of the box that `applyRefused` makes.
    private func outline() throws -> Layer {
        let curve = Subpath(anchors: [
            PathAnchor(CGPoint(x: 200, y: 300), out: CGPoint(x: 200, y: -900)),
            PathAnchor(CGPoint(x: 560, y: 560), in: CGPoint(x: 500, y: 600))
        ], isClosed: true)
        let shape = ShapeContent(kind: .cubicPath(try #require(CubicOutline(subpaths: [curve]))), rect: IntRect(size: Self.canvas).cgRect,
                                 fill: .black)
        let raster = ShapeRenderer.render(shape, colorSpace: ColorProfile.sRGB.cgColorSpace, format: .rgba8)
        return Layer(name: "Outline", content: .shape(shape, rendered: raster))
    }

    /// Opens a perspective that can be shown, but that the commit refuses for the selected `outline`.
    private func openRefused(_ s: EditorSession) throws {
        s.beginLayerTransform(.perspective)
        let corner = try #require(corners(s).first)
        drag(s, from: corner, to: corner - CGPoint(x: 600, y: 0))
        try #require(s.transformPreview?.isIdentity == false)
    }

    private func applyRefused(_ s: EditorSession) throws {
        try openRefused(s)
        try #require(press(.return, s) && SelectionTools.isApplyingTransform(in: s) && s.statusMessage == nil)
    }

    @Test(arguments: [false, true])
    func aRefusedTransformLeavesTheLayersAndSaysWhy(barrier: Bool) async throws {
        let layer = try outline(), photo = pixels()
        let s = session([photo, layer], selected: [layer, photo])
        try applyRefused(s)
        if barrier { s.endPendingToolEdits() } else { #expect(await landed(s)) }
        #expect(s.statusMessage?.contains("horizon") == true, "\(s.statusMessage ?? "no message")")
        #expect(steps(s).isEmpty && self.raster(s, photo)?.contentBounds() == Self.rect)
        guard case .shape(let kept, _)? = s.document.layer(layer.id)?.content, case .shape(let shape, _) = layer.content
        else { Issue.record("no shape"); return }
        #expect(kept == shape)
        await expectReady(s, after: [], "refused")
    }

    /// Again would repeat the transform that is landing, not the one before it.
    @Test(arguments: [false, true])
    func againDoesNothingAfterARefusedTransform(hasEarlier: Bool) async throws {
        let layer = try outline(), photo = pixels()
        let s = session([photo, layer], selected: [layer, photo])
        if hasEarlier { try moveAndUndo(s) }
        let before = steps(s)
        try applyRefused(s)
        s.transformAgain()
        #expect(s.statusMessage?.contains("horizon") == true, "\(s.statusMessage ?? "no message")")
        #expect(steps(s) == before && !s.history.canUndo && raster(s, photo)?.contentBounds() == Self.rect)
        #expect(!s.activeTool.hasPendingState && s.transformPreview == nil)
        #expect(s.transformAgainReason == (hasEarlier ? nil : "Apply a transform first."))
    }

    /// A fill started from the Edit menu can be done, but not on the canvas yet, when Again finishes the transform. The step
    /// it records is not the transform's.
    @Test(arguments: [false, true])
    func aFinishedFillIsNotTakenForTheRefusedTransform(hasEarlier: Bool) async throws {
        let layer = try outline(), photo = pixels()
        let area = Selection(rect: IntRect(x: 300, y: 250, width: 14, height: 12), canvas: Self.canvas)
        let s = session([photo, layer], selection: area, selected: [photo, layer])
        if hasEarlier { try moveAndUndo(s) }
        let before = steps(s)
        try applyRefused(s)
        let fill = try finishedFill(s)
        s.transformAgain()
        #expect(s.statusMessage?.contains("horizon") == true, "\(s.statusMessage ?? "no message")")
        #expect(steps(s) == before && !s.history.canUndo && raster(s, photo)?.contentBounds() == Self.rect)
        #expect(await eventually { !fill.hasPendingState })
        #expect(steps(s) == ["Content-Aware Fill"], "the fill still lands")
        #expect(raster(s, photo)?.contentBounds() == Self.rect)
    }

    /// Fills the selection and waits for the pixels. The result lands when the main actor is free, so not before the caller
    /// suspends.
    private func finishedFill(_ s: EditorSession) throws -> any Tool {
        ContentAwareTools.fillSelection(in: s)
        let fill = try #require(s.pendingTool(for: .remove) as? RemoveTool)
        let work = Mirror(reflecting: fill).superclassMirror?.descendant("job", "some", "worker", "some", "tasks")
        try #require(work as? DispatchGroup).wait()
        try #require(fill.hasPendingState)
        return fill
    }

    @Test func againDoesNothingAfterAStaleTransform() async throws {
        let photo = pixels()
        let s = session([photo])
        try moveAndUndo(s)
        scale(s)
        try #require(press(.return, s) && SelectionTools.isApplyingTransform(in: s))
        s.document.updateLayer(photo.id) { $0.opacity = 0.25 }
        s.commit("Elsewhere")
        s.transformAgain()
        #expect(steps(s) == ["Elsewhere"] && raster(s, photo)?.contentBounds() == Self.rect)
        #expect(!s.activeTool.hasPendingState && s.transformPreview == nil)
    }

    /// Leaves a transform for Again to repeat and the layers where they were.
    private func moveAndUndo(_ s: EditorSession) throws {
        s.beginLayerTransform()
        moveByWholePixels(s)
        #expect(press(.return, s))
        s.activeTool.commitPending(s)
        try #require(steps(s) == ["Free Transform"] && s.lastLayerTransform != nil)
        s.undo()
    }

    // MARK: Waiting

    /// Runs `body` while the transform worker can't start anything. It must not suspend: another test could be waiting for
    /// the worker on the main actor.
    private func withWorkerHeld(_ body: () throws -> Void) rethrows {
        TransformWorker.queue.suspend()
        defer { TransformWorker.queue.resume() }
        try body()
    }

    /// Waits for the transform to end. `always` has to hold whenever the main actor is free in between.
    private func landed(_ s: EditorSession, always: () -> Bool = { true }) async -> Bool {
        await eventually(step: { #expect(always()) }) { s.pendingTool(for: .move) == nil }
    }

    private func read(_ source: any MTLTexture) throws -> PixelBuffer {
        let context = MetalContext.shared
        let texture = try context.makeTexture(width: source.width, height: source.height)
        let command = try context.makeFrameCommand(label: "Read a transform frame")
        let blit = try #require(command.makeBlitCommandEncoder())
        blit.copy(from: source, origin: .init(), size: .init(width: texture.width, height: texture.height, depth: 1),
                  to: texture, origin: .init())
        blit.endEncoding()
        try command.complete()
        return context.readback(texture)
    }
}
