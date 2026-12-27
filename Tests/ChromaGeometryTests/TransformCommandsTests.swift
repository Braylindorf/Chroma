import AppKit
import ChromaCore
import ChromaIO
@testable import ChromaTestSupport
@testable import ChromaTools
@testable import ChromaUI
import CoreGraphics
import SwiftUI
import Testing

@MainActor @Suite struct TransformCommandsTests {
    private let size = IntSize(width: 120, height: 100)
    private let origin = IntPoint(x: 22, y: 18)

    @Test(arguments: [PixelFormat.rgba8, .rgba16u, .rgba16f, .rgba32f], [4, 5])
    func turnsRestoreNativeBytes(format: PixelFormat, height: Int) throws {
        for selected in [false, true] {
            let rect = IntRect(origin: origin, size: IntSize(width: 7, height: height))
            let layer = rasterLayer(format: format, rect: rect)
            var doc = Document(size: size, pixelFormat: format, layers: [layer])
            if selected { doc.selection = Selection(rect: rect, canvas: size) }
            let s = session(doc)
            let before = try #require(s.document.activeLayer?.raster)
            let originalMask = try #require(s.document.activeLayer?.mask)
            for (turn, count) in [(LayerTurn.clockwise90, 4), (.counterClockwise90, 4), (.half, 2)] {
                let entry = s.history.entries.count
                for _ in 0..<count { s.turnActiveLayer(turn) }
                #expect(s.history.entries.count == entry + count)
                let after = try #require(s.document.activeLayer?.raster)
                #expect(after.offset == before.offset)
                #expect(after.planeBounds() == before.planeBounds())
                for (coordinate, tile) in before.surface.tiles {
                    let moved = try #require(after.surface.tiles[coordinate])
                    let equal = tile.withUnsafeBytes { original in moved.withUnsafeBytes { $0.elementsEqual(original) } }
                    #expect(equal)
                }
                let mask = try #require(s.document.activeLayer?.mask)
                #expect(mask.origin == originalMask.origin)
                #expect(mask.wordBuffer == originalMask.wordBuffer)
                #expect(s.document.selection?.mask == doc.selection?.mask)
                s.undo()
                #expect(s.history.current.name == turn.title)
                s.redo()
                #expect(s.document.activeLayer?.raster?.offset == before.offset)
            }
        }
    }

    @Test func aTurnCompositesLiftedFloatPixelsOverUnselectedPixels() throws {
        let source = IntRect(x: 22, y: 18, width: 7, height: 4)
        let destination = IntPoint(x: 26, y: 17)
        let foreground = SIMD4<Float>(0.170012, 0, 0, 0.5)
        let backdrop = SIMD4<Float>(0, 0, 0.25002, 0.75)
        var raster = RasterContent(format: .rgba32f, at: source.origin)
        let single = IntSize(width: 1, height: 1)
        raster.writeFloatPixels([foreground], in: IntRect(origin: source.origin, size: single), selection: nil)
        raster.writeFloatPixels([backdrop], in: IntRect(origin: destination, size: single), selection: nil)
        let layer = Layer(name: "Floating pixels", content: .pixels(raster))
        var doc = Document(size: size, pixelFormat: .rgba32f, layers: [layer])
        doc.selection = Selection(rect: source, canvas: size)
        let s = session(doc)
        s.turnActiveLayer(.clockwise90)
        let moved = try #require(s.document.activeLayer?.raster)
        #expect(moved.pixel(atDocument: destination) == foreground + backdrop * (1 - foreground.w))
        #expect(moved.pixel(atDocument: source.origin) == .zero)
        s.undo()
        #expect(s.document.activeLayer?.raster?.pixel(atDocument: destination) == backdrop)
    }

    @Test(arguments: CMYKFormat.allCases)
    func turnsPreserveHiddenInks(format: CMYKFormat) throws {
        let rect = IntRect(x: 24, y: 20, width: 7, height: 4)
        let sample = CMYKSample(ink: SIMD4(11, 23, format.maximum, 31), alpha: 0)
        for selected in [false, true] {
            var doc = Document(size: size, inkFormat: format, profile: try .generic())
            let id = try #require(doc.activeLayerID)
            doc.updateLayer(id) { $0.withInks { $0.edit(rect) { p, _ in
                p == rect.origin ? sample : .black(format)
            } } }
            if selected { doc.selection = Selection(rect: rect, canvas: size) }
            let s = session(doc)
            let original = try #require(s.document.activeLayer?.inkRaster)
            for mode in TransformMode.allCases {
                #expect(s.layerTransformReason(mode) == "Free Transform is unavailable for native CMYK plates.")
            }
            for (turn, count) in [(LayerTurn.clockwise90, 4), (.half, 2)] {
                for _ in 0..<count { s.turnActiveLayer(turn) }
                let result = try #require(s.document.activeLayer?.inkRaster)
                #expect(result.offset == original.offset)
                #expect(result.losslessBounds() == rect)
                let tile = try #require(result.tiles[TileCoord(x: 0, y: 0)])
                let baseline = try #require(original.tiles[TileCoord(x: 0, y: 0)])
                let equal = tile.storage.withBytes { bytes in baseline.storage.withBytes { $0.elementsEqual(bytes) } }
                #expect(equal)
                #expect(s.document.selection?.mask == doc.selection?.mask)
            }
        }
    }

    @Test(arguments: TransformMode.allCases.filter { $0 != .warp })
    func modeMatchesTheCorrespondingFreeTransformGesture(_ mode: TransformMode) throws {
        let rect = IntRect(origin: origin, size: IntSize(width: 40, height: 28))
        let first = rasterLayer(format: .rgba8, rect: rect)
        let shift = IntPoint(x: 56, y: 23)
        let second = rasterLayer(format: .rgba8, rect: rect.offset(by: shift))
        var doc = Document(size: size, layers: [first, second])
        doc.setActiveLayer(first.id)
        let plain = session(doc), legacy = session(doc)
        let corner = CGPoint(x: rect.maxX, y: rect.maxY)
        let edge = CGPoint(x: rect.x + rect.width / 2, y: rect.maxY)
        let rotation = TransformPreview.rotationHandle(for: rect.cgRect.corners, zoom: 1)
        let start = mode == .skew ? edge : mode == .rotate ? rotation : corner
        let end = CGPoint(x: start.x + 8, y: start.y + 3)
        let oldModifiers: ToolModifiers = switch mode {
        case .scale, .rotate, .warp: []
        case .skew, .distort: .command
        case .perspective: [.command, .option, .shift]
        }
        plain.beginLayerTransform(mode)
        SelectionTools.beginFreeTransform(legacy)
        drag(plain, from: start, to: end)
        drag(legacy, from: start, to: end, modifiers: oldModifiers)
        let sample = try #require(plain.transformPreview)
        #expect(sample.quad == legacy.transformPreview?.quad)
        plain.beginLayerTransform(.rotate)
        #expect(plain.freeTransformMode == .rotate)
        #expect(plain.transformPreview?.quad == sample.quad)
        plain.activeTool.commitPending(plain)
        let committed = try #require(plain.document.activeLayer?.raster?.planeBounds())
        plain.selectLayer(second.id)
        plain.transformAgain()
        #expect(plain.history.current.name == "Transform Again")
        #expect(plain.document.activeLayer?.raster?.planeBounds() == committed.offset(by: shift))
        #expect(session(plain.document).transformAgainReason != nil)
    }

    @Test func turnDuringADragAndRepeatAfterChangingLayers() throws {
        let rect = IntRect(origin: origin, size: IntSize(width: 23, height: 22))
        let first = rasterLayer(format: .rgba8, rect: rect)
        let second = rasterLayer(format: .rgba8, rect: rect.offset(by: IntPoint(x: 44, y: 30)))
        var doc = Document(size: size, layers: [first, second])
        doc.setActiveLayer(first.id)
        doc.selectedLayerIDs = [first.id, second.id]
        let s = session(doc)
        #expect(s.transformAgainReason != nil)
        s.beginLayerTransform(.scale)
        let tool = s.activeTool
        let start = CGPoint(x: rect.x + 11, y: rect.y + 11)
        tool.mouseDown(ToolEvent(location: start, modifiers: .control), s)
        tool.mouseDragged(ToolEvent(location: CGPoint(x: start.x + 3, y: start.y + 2), modifiers: .control), s)
        s.turnActiveLayer(.clockwise90)
        let turned = try #require(s.transformPreview?.quad)
        tool.mouseUp(ToolEvent(location: start, modifiers: .control), s)
        #expect(s.transformPreview?.quad == turned)
        #expect(s.history.entries.count == 1)
        tool.commitPending(s)
        #expect(s.history.entries.count == 2)
        #expect(s.document.layer(second.id)?.raster?.planeBounds() != second.raster?.planeBounds())
        s.selectLayer(second.id)
        s.transformAgain()
        #expect(s.history.current.name == "Transform Again")
        #expect(s.history.entries.count == 3)
        #expect(s.document.activeLayer?.raster?.planeBounds()?.width == rect.width)
    }

    @Test(arguments: [PixelFormat.rgba8, .rgba16u, .rgba32f], [ColorMode.rgb, .grayscale, .lab])
    func selectedLayersShareOneMappingAndHistoryStep(format: PixelFormat, mode: ColorMode) throws {
        let first = rasterLayer(format: format, rect: IntRect(x: 12, y: 14, width: 19, height: 15))
        let second = rasterLayer(format: format, rect: IntRect(x: 40, y: 30, width: 23, height: 20))
        var doc = Document(size: size, pixelFormat: format, layers: [first, second])
        doc.selectedLayerIDs = [first.id, second.id]
        doc.colorMode = mode
        let s = session(doc)
        let before = s.document
        s.beginLayerTransform(.scale)
        let source = IntRect(x: 12, y: 14, width: 51, height: 36)
        drag(s, from: CGPoint(x: 63, y: 50), to: CGPoint(x: 74, y: 60), modifiers: [.control, .shift])
        let preview = try #require(s.transformPreview)
        #expect(preview.quad.first == source.cgRect.origin)
        #expect(preview.quad[2] == CGPoint(x: 74, y: 60))
        #expect(s.history.entries.count == 1)
        s.activeTool.commitPending(s)
        #expect(s.history.entries.count == 2)
        var expected = before
        for id in [first.id, second.id] {
            let original = try #require(before.layer(id)?.raster)
            let raster = ImageOps.transform(original, sourceRect: source, to: preview.quad,
                                            interpolation: s.options.selection.interpolation)
            expected.updateLayer(id) { $0.withPixels { $0 = raster } }
        }
        _ = expected.constrainEdits(since: before)
        for id in [first.id, second.id] {
            checkRaster(try #require(s.document.layer(id)?.raster), try #require(expected.layer(id)?.raster))
        }
        let after = s.document
        s.undo()
        s.redo()
        for layer in [first, second] {
            checkRaster(try #require(s.document.layer(layer.id)?.raster), try #require(after.layer(layer.id)?.raster))
        }
        s.undo()
        for layer in [first, second] {
            checkRaster(try #require(s.document.layer(layer.id)?.raster), try #require(before.layer(layer.id)?.raster))
            #expect(s.document.layer(layer.id)?.mask?.wordBuffer == layer.mask?.wordBuffer)
        }
    }

    @Test(arguments: [LayerLocks.position, .pixels, []])
    func refusesTheWholeSetWhenAMemberCannotTransform(locks: LayerLocks) {
        let rect = IntRect(x: 12, y: 14, width: 19, height: 15)
        let first = rasterLayer(format: .rgba8, rect: rect)
        var second = rasterLayer(format: .rgba8, rect: rect)
        second.name = "Protected member"
        second.locks = locks
        second.isVisible = !locks.isEmpty
        var doc = Document(size: size, layers: [first, second])
        doc.setActiveLayer(first.id)
        doc.selectedLayerIDs = [first.id, second.id]
        let s = session(doc)
        #expect(s.layerTransformReason()?.contains(second.name) == true)
        #expect(s.menuFacts.layerTurn?.contains(second.name) == true)
        #expect(s.menuFacts.layerFlip?.contains(second.name) == true)
        SelectionTools.beginFreeTransform(s)
        SelectionTools.applyLayerTransform(.turn(.half), named: "Rotate 180°", in: s)
        #expect(!s.isFreeTransforming)
        #expect(s.history.entries.count == 1)
    }

    /// A hidden layer stays in register with the group it is in, without widening the group's box.
    @Test func hiddenLayersInAGroupComeAlong() throws {
        let shown = rasterLayer(format: .rgba8, rect: IntRect(x: 12, y: 14, width: 48, height: 44))
        var hidden = rasterLayer(format: .rgba8, rect: IntRect(x: 40, y: 30, width: 23, height: 20))
        hidden.name = "Hidden member"
        hidden.isVisible = false
        let group = Layer.group("Group", children: [shown, hidden])
        var doc = Document(size: size, layers: [group])
        doc.setActiveLayer(group.id)
        let s = session(doc)
        #expect(s.layerTransformReason() == nil)
        s.beginLayerTransform()
        let delta = IntPoint(x: 9, y: 5)
        drag(s, from: CGPoint(x: 36, y: 36), to: CGPoint(x: 45, y: 41), modifiers: .control)
        #expect(s.transformPreview?.quad == IntRect(x: 21, y: 19, width: 48, height: 44).cgRect.corners, "the box is around what shows")
        s.activeTool.commitPending(s)
        for layer in [shown, hidden] {
            #expect(s.document.layer(layer.id)?.raster?.offset == layer.raster.map { $0.offset + delta }, "\(layer.name)")
        }
        s.undo()
        s.flipActiveLayer(horizontal: true)
        var seen = doc
        seen.updateLayer(hidden.id) { $0.isVisible = true }
        for layer in [shown, hidden] {
            let expected = ImageOps.flipLayer(seen, layer.id, horizontal: true)
            checkRaster(try #require(s.document.layer(layer.id)?.raster), try #require(expected.layer(layer.id)?.raster))
        }
        s.undo()
        // Selected itself, or with nothing showing around it, it can't be seen to change.
        s.selectLayer(hidden.id)
        #expect(s.layerTransformReason() == "“Hidden member” is hidden.")
        s.setVisibility(shown.id, false)
        s.selectLayer(group.id)
        #expect(s.layerTransformReason() == "The group has no content to transform.")
    }

    @Test(arguments: [false, true])
    func commandDuringDragResolvesBothMembers(deleting: Bool) {
        let first = rasterLayer(format: .rgba8, rect: IntRect(x: 12, y: 14, width: 19, height: 15))
        let second = rasterLayer(format: .rgba8, rect: IntRect(x: 40, y: 30, width: 23, height: 20))
        var doc = Document(size: size, layers: [first, second])
        doc.selectedLayerIDs = [first.id, second.id]
        let s = session(doc)
        s.beginLayerTransform()
        let tool = s.activeTool
        tool.mouseDown(ToolEvent(location: CGPoint(x: 30, y: 26), modifiers: .control), s)
        let destination = ToolEvent(location: CGPoint(x: 40, y: 34), modifiers: .control)
        tool.mouseDragged(destination, s)
        #expect(s.transformPreview != nil)
        if deleting {
            s.deleteLayers([second.id])
            #expect(s.history.entries.map(\.name).suffix(1) == ["Delete Layer"])
            #expect(s.history.entries.count == 2)
            #expect(s.document.layer(first.id)?.raster?.offset == first.raster?.offset)
            #expect(s.document.layer(second.id) == nil)
        } else {
            s.setOpacity(second.id, 0.5, commit: true)
            #expect(Array(s.history.entries.map(\.name).suffix(2)) == ["Free Transform", "Opacity"])
            let delta = IntPoint(x: 10, y: 8)
            #expect(s.document.layer(first.id)?.raster?.offset == first.raster.map { $0.offset + delta })
            #expect(s.document.layer(second.id)?.raster?.offset == second.raster.map { $0.offset + delta })
            #expect(s.document.layer(second.id)?.opacity == 0.5)
        }
        tool.mouseUp(destination, s)
        #expect(!s.isFreeTransforming)
        #expect(s.transformPreview == nil)
    }

    @Test func exactTurnsFlipsAndRepeatUseTheSelectedSet() throws {
        let first = rasterLayer(format: .rgba16u, rect: IntRect(x: 12, y: 14, width: 19, height: 15))
        let second = rasterLayer(format: .rgba16u, rect: IntRect(x: 40, y: 30, width: 23, height: 20))
        var doc = Document(size: size, pixelFormat: .rgba16u, layers: [first, second])
        doc.selectedLayerIDs = [first.id, second.id]
        let s = session(doc)
        s.turnActiveLayer(.half)
        let union = IntRect(x: 12, y: 14, width: 51, height: 36)
        let mapping = ImageMapping(LayerTurn.half.affine(in: union))
        let permutation = try #require(PixelPermutation(mapping))
        for layer in [first, second] {
            let expected = try #require(ImageOps.permuteLayer(doc, id: layer.id, with: permutation, selection: nil))
            checkRaster(try #require(s.document.layer(layer.id)?.raster), try #require(expected.layer(layer.id)?.raster))
        }
        s.transformAgain()
        for layer in [first, second] {
            checkRaster(try #require(s.document.layer(layer.id)?.raster), try #require(layer.raster))
        }
        s.flipActiveLayer(horizontal: true)
        for layer in [first, second] {
            let expected = ImageOps.flipLayer(doc, layer.id, horizontal: true)
            checkRaster(try #require(s.document.layer(layer.id)?.raster), try #require(expected.layer(layer.id)?.raster))
        }
        #expect(s.history.entries.count == 4)
    }

    /// The layer is centered on the canvas, so the box and the canvas have the same middle.
    @Test(arguments: PixelFormat.allCases, [false, true])
    func aFlipFromTheMenuStoresWhatTheBoxStores(format: PixelFormat, horizontal: Bool) throws {
        let rect = IntRect(x: 22, y: 18, width: 76, height: 64)
        var raster = RasterContent(format: format, at: IntPoint(x: -9, y: 5))
        let bytes = format.bytesPerPixel
        _ = raster.surface.editTileBytes(at: TileCoord(x: 0, y: 0)) { output in
            for y in rect.minY..<rect.maxY {
                for x in rect.minX..<rect.maxX {
                    let i = (y - raster.offset.y) * Tile.size + x - raster.offset.x
                    let v = Float((x &* 7 &+ y &* 13) % 64 + 1) / 64
                    PixelConversion.write(SIMD4(v * 0.5, v * 0.25, 0, v), to: output, at: i, format: format)
                }
            }
            // Color under zero alpha, inside the picture and at two opposite corners, as exact 16-bit bounds count it.
            for index in [40 * Tile.size + 60, 2 * Tile.size + 3, 87 * Tile.size + 134] {
                (output + index * bytes).storeBytes(of: 0x21, as: UInt8.self)
                for n in 1..<bytes { (output + index * bytes + n).storeBytes(of: 0, as: UInt8.self) }
            }
            return true
        }
        let layer = Layer(name: "Centered", content: .pixels(raster))
        func made(_ flip: (EditorSession) -> Void) throws -> RasterContent {
            var doc = Document(size: size, pixelFormat: format, layers: [layer])
            doc.setActiveLayer(layer.id)
            let s = session(doc)
            flip(s)
            #expect(s.history.entries.count == 2)
            return try #require(s.document.layer(layer.id)?.raster)
        }
        let menu = try made { $0.flipActiveLayer(horizontal: horizontal) }
        let box = try made { s in
            s.options.selection.linksTransformSize = false
            s.beginLayerTransform()
            guard let box = SelectionTools.transformReadout(s)?.box else { return }
            SelectionTools.enterTransformNumber(-100, for: horizontal ? .width : .height, box: box, in: s)
            _ = s.activeTool.keyDown(.return, modifiers: [], s)
        }
        checkRaster(menu, box)
        let hidden = menu.surface.tiles.values.reduce(0) { sum, tile in
            sum + tile.withUnsafeBytes { data in
                stride(from: 0, to: data.count, by: bytes).count { data[$0] == 0x21 && data[($0 + 1)..<($0 + bytes)].allSatisfy { $0 == 0 } }
            }
        }
        #expect(hidden == 3, "color under zero alpha comes along")
    }

    private func checkRaster(_ lhs: RasterContent, _ rhs: RasterContent) {
        #expect(lhs.offset == rhs.offset)
        #expect(lhs.surface.format == rhs.surface.format)
        #expect(lhs.surface.tiles.keys == rhs.surface.tiles.keys)
        for (coordinate, tile) in lhs.surface.tiles {
            let other = rhs.surface.tiles[coordinate]
            #expect(other.map { expected in
                tile.withUnsafeBytes { bytes in expected.withUnsafeBytes { bytes.elementsEqual($0) } }
            } == true)
        }
    }

    @Test(arguments: [LayerLocks.position, .pixels, []])
    func unavailableLayersRefuseAllNewCommands(locks: LayerLocks) {
        var layer = rasterLayer(format: .rgba8, rect: IntRect(origin: origin, size: IntSize(width: 12, height: 10)))
        layer.locks = locks
        layer.isVisible = !locks.isEmpty
        let s = session(Document(size: size, layers: [layer]))
        for mode in TransformMode.allCases {
            #expect(s.layerTransformReason(mode) != nil)
            SelectionTools.beginFreeTransform(s, mode: mode)
            #expect(!s.isFreeTransforming)
        }
        s.turnActiveLayer(.half)
        #expect(s.history.entries.count == 1)
    }

    @Test(arguments: [ColorMode.grayscale, .lab])
    func managedModesKeepNativeWords(_ mode: ColorMode) throws {
        let rect = IntRect(origin: origin, size: IntSize(width: 7, height: 4))
        var layer = rasterLayer(format: .rgba16u, rect: rect)
        let sample = SIMD4<UInt16>(531, 531, 531, 63_249)
        layer.withPixels { $0.editExact16(in: IntRect(origin: origin, size: IntSize(width: 1, height: 1))) { _, _ in sample } }
        var doc = Document(size: size, pixelFormat: .rgba16u, layers: [layer])
        doc.colorMode = mode
        let s = session(doc)
        s.turnActiveLayer(.half)
        let opposite = IntPoint(x: rect.maxX - 1, y: rect.maxY - 1)
        #expect(s.document.activeLayer?.raster?.exact16Pixel(at: opposite) == sample)
        s.transformAgain()
        #expect(s.document.activeLayer?.raster?.exact16Pixel(at: origin) == sample)
        #expect(s.document.colorMode == mode)
    }

    @Test(arguments: [false, true])
    func rightAngleTurnsKeepEditableVectorContent(isText: Bool) throws {
        let space = ColorProfile.sRGB.cgColorSpace
        let text = TextContent(string: "Rotate", fontSize: 17, origin: CGPoint(x: 20, y: 40))
        let shape = ShapeContent(kind: .ellipse, rect: CGRect(x: 35, y: 34, width: 21, height: 12), fill: .black)
        var layer = isText
            ? Layer(name: "Type", content: .text(text, rendered: TextRenderer.render(text, colorSpace: space)))
            : Layer(name: "Shape", content: .shape(shape, rendered: ShapeRenderer.render(shape, colorSpace: space)))
        var style = LayerStyle()
        style.isEnabled = false
        layer.style = style
        let s = session(Document(size: size, layers: [layer]))
        #expect(s.layerTransformReason(.perspective) == (isText
            ? "Convert “Type” to a shape or rasterize it to use perspective." : nil))
        s.turnActiveLayer(.clockwise90)
        #expect(s.history.current.name == "Rotate 90° Clockwise")
        #expect(s.document.activeLayer?.kind == layer.kind)
        #expect(s.document.activeLayer?.style?.isEnabled == false)
        for _ in 0..<3 { s.turnActiveLayer(.clockwise90) }
        let after = try #require(s.document.activeLayer)
        switch after.content {
        case .text(let actual, _): #expect(actual == text)
        case .shape(let actual, _): #expect(actual == shape)
        default: Issue.record("The transform rasterized an editable layer")
        }
    }

    @Test(arguments: [
        (ColorMode.rgb, PixelFormat.rgba8), (.rgb, .rgba16f), (.rgb, .rgba16u), (.rgb, .rgba32f),
        (.grayscale, .rgba8), (.grayscale, .rgba16u), (.grayscale, .rgba32f), (.lab, .rgba16u)
    ])
    func shapePerspectivePreviewsAndCommitsInNativeStorage(mode: ColorMode, format: PixelFormat) throws {
        let rect = CGRect(x: 15, y: 16, width: 40, height: 30)
        let shape = ShapeContent(kind: .ellipse, rect: rect, fill: .white)
        let secondShape = ShapeContent(kind: .ellipse, rect: rect.offsetBy(dx: 50, dy: 15), fill: .white)
        var doc = Document(size: size, pixelFormat: format)
        doc.colorMode = mode
        func layer(_ shape: ShapeContent) -> Layer {
            Layer(name: "Ellipse", content: .shape(shape, rendered: ShapeRenderer.render(
                shape, colorSpace: doc.colorSpace, format: format)))
        }
        let first = layer(shape), second = layer(secondShape)
        doc.layers = [first, second]
        doc.setActiveLayer(first.id)
        let s = session(doc)

        s.beginLayerTransform(.distort)
        drag(s, from: CGPoint(x: 55, y: 46), to: CGPoint(x: 64, y: 50), modifiers: .control)
        let preview = try #require(s.transformPreview)
        #expect(preview.vectorAffine == nil)
        #expect(s.document.layer(first.id)?.raster?.surface.maxVersion == first.raster?.surface.maxVersion)
        #expect(s.history.entries.count == 1)
        s.activeTool.commitPending(s)
        let (projected, cache) = try shapeAndCache(s.document, id: first.id)
        #expect(projected.kind.isCubicPath)
        #expect(cache.surface.format == format)
        #expect(!cache.surface.isEmpty)
        #expect(s.history.entries.count == 2)
        s.undo()
        #expect(try shapeAndCache(s.document, id: first.id).0 == shape)
        s.redo()
        #expect(try shapeAndCache(s.document, id: first.id).0 == projected)
        s.selectLayer(second.id)
        s.transformAgain()
        #expect(try shapeAndCache(s.document, id: second.id).0.kind.isCubicPath)
        #expect(s.history.current.name == "Transform Again")

        if mode == .rgb, format == .rgba16u {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".chroma")
            defer { try? FileManager.default.removeItem(at: url) }
            try DocumentIO.writeNative(s.document, to: url)
            let reopened = try DocumentIO.read(from: url)
            let (saved, savedCache) = try shapeAndCache(reopened, id: first.id)
            #expect(saved == projected)
            #expect(savedCache.surface.format == format)
            #expect(savedCache.read(documentRect: doc.bounds) == cache.read(documentRect: doc.bounds))
        }
    }

    @Test func projectiveModesNameTheTypeMemberOfAGroup() {
        let shape = ShapeContent(kind: .ellipse, rect: CGRect(x: 15, y: 16, width: 40, height: 30))
        let vector = Layer(name: "Ellipse", content: .shape(shape, rendered: RasterContent()))
        let text = TextContent(string: "Hello", fontSize: 16, origin: CGPoint(x: 20, y: 30))
        let type = Layer(name: "Headline", content: .text(text, rendered: RasterContent()))
        let group = Layer.group("Group", children: [vector, type])
        let s = session(Document(size: size, layers: [group]))
        let reason = "Convert “Headline” to a shape or rasterize it to use perspective."
        for mode in [TransformMode.perspective, .distort] {
            #expect(s.layerTransformReason(mode) == reason)
            SelectionTools.beginFreeTransform(s, mode: mode)
            #expect(!s.isFreeTransforming)
        }
        #expect(s.history.entries.count == 1)
        var mixed = Document(size: size, layers: [vector, type])
        mixed.selectedLayerIDs = [vector.id, type.id]
        let selection = session(mixed)
        #expect(selection.layerTransformReason(.perspective) == reason)
        selection.beginLayerTransform(.perspective)
        #expect(!selection.isFreeTransforming)
        #expect(selection.history.entries.count == 1)
    }

    @Test func shapeTransformNumbersPreserveAffineAndProjectiveGeometry() throws {
        let rect = CGRect(x: 20, y: 20, width: 40, height: 30)
        let shape = ShapeContent(kind: .rectangle(cornerRadius: 5), rect: rect)
        let layer = Layer(name: "Shape", content: .shape(shape, rendered: RasterContent()))
        let s = session(Document(size: size, layers: [layer]))
        s.beginLayerTransform(.perspective)
        let affineBox = try #require(SelectionTools.transformReadout(s)?.box)
        SelectionTools.enterTransformNumber(120, for: .width, box: affineBox, in: s)
        #expect(s.transformPreview?.vectorAffine != nil)
        s.activeTool.commitPending(s)
        #expect(try shapeAndCache(s.document, id: layer.id).0.kind == shape.kind)
        s.undo()
        s.beginLayerTransform(.distort)
        drag(s, from: CGPoint(x: 60, y: 50), to: CGPoint(x: 68, y: 55), modifiers: .control)
        let distorted = try #require(s.transformPreview)
        let projectiveBox = try #require(SelectionTools.transformReadout(s)?.box)
        SelectionTools.enterTransformNumber(130, for: .width, box: projectiveBox, in: s)
        let resized = try #require(s.transformPreview)
        #expect(resized.quad != distorted.quad)
        #expect(resized.vectorAffine == nil)
        s.activeTool.commitPending(s)
        #expect(try shapeAndCache(s.document, id: layer.id).0.kind.isCubicPath)
    }

    @Test func projectiveShapeHonorsPositionLockAndVisibility() {
        let shape = ShapeContent(kind: .ellipse, rect: CGRect(x: 15, y: 16, width: 40, height: 30))
        var vector = Layer(name: "Ellipse", content: .shape(shape, rendered: RasterContent()))
        for locked in [false, true] {
            vector.locks = locked ? .position : []
            vector.isVisible = locked
            let s = session(Document(size: size, layers: [vector]))
            #expect(s.layerTransformReason(.perspective) == (locked ? "“Ellipse” is position-locked." : "“Ellipse” is hidden."))
            s.beginLayerTransform(.perspective)
            #expect(!s.isFreeTransforming)
            #expect(s.history.entries.count == 1)
        }
    }

    @Test(arguments: [false, true])
    func groupShapePerspectiveCarriesLinkedMasksAndClipping(linked: Bool) throws {
        let rect = IntRect(x: 22, y: 18, width: 40, height: 30)
        let shape = ShapeContent(kind: .ellipse, rect: rect.cgRect, fill: .white)
        let hiddenShape = Layer(name: "Hidden ellipse", content: .shape(shape, rendered: RasterContent()))
        var hidden = hiddenShape
        hidden.isVisible = false
        var pixels = rasterLayer(format: .rgba8, rect: rect)
        let originalPixels = try #require(pixels.raster)
        pixels.mask?.isLinked = linked
        let originalLayerMask = try #require(pixels.mask)
        let vectorMask = try vectorClip(x: 28, y: 23, width: 20, height: 16, linked: linked)
        var vector = Layer(name: "Ellipse", content: .shape(shape, rendered: RasterContent()))
        vector.vectorMask = vectorMask
        vector.isClippingMask = true
        let group = Layer.group("Group", children: [pixels, vector, hidden])
        let s = session(Document(size: size, layers: [group]))

        s.beginLayerTransform(.perspective)
        drag(s, from: CGPoint(x: 62, y: 48), to: CGPoint(x: 74, y: 48), modifiers: .control)
        let preview = try #require(s.transformPreview)
        #expect(preview.additionalLayers.count == 2)
        s.activeTool.commitPending(s)
        #expect(s.history.entries.count == 2)
        #expect(try shapeAndCache(s.document, id: vector.id).0.kind.isCubicPath)
        #expect(try shapeAndCache(s.document, id: hidden.id).0.kind.isCubicPath)
        #expect(s.document.layer(hidden.id)?.isVisible == false)
        #expect(s.document.layer(vector.id)?.isClippingMask == true)
        #expect(s.document.layer(vector.id)?.vectorMask?.path == vectorMask.path)
        #expect((s.document.layer(vector.id)?.vectorMask == vectorMask) == !linked)
        let movedMask = try #require(s.document.layer(pixels.id)?.mask)
        let sameMask = movedMask.origin == originalLayerMask.origin && movedMask.wordBuffer == originalLayerMask.wordBuffer
        #expect(sameMask == !linked)
        #expect(s.document.layer(pixels.id)?.raster?.planeBounds() != originalPixels.planeBounds())
        s.undo()
        #expect(s.document.layer(vector.id)?.vectorMask == vectorMask)
        #expect(s.document.layer(pixels.id)?.mask?.wordBuffer == originalLayerMask.wordBuffer)
    }

    @Test(arguments: ["escape", "undo", "tool"])
    func interruptingAShapePerspectiveDragResolvesItsPreview(_ action: String) throws {
        let rect = CGRect(x: 20, y: 20, width: 40, height: 30)
        let shape = ShapeContent(kind: .rectangle(cornerRadius: 5), rect: rect)
        let layer = Layer(name: "Shape", content: .shape(shape, rendered: RasterContent()))
        let s = session(Document(size: size, layers: [layer]))
        s.beginLayerTransform(.distort)
        let move = s.activeTool
        move.mouseDown(ToolEvent(location: CGPoint(x: 60, y: 50), modifiers: .control), s)
        move.mouseDragged(ToolEvent(location: CGPoint(x: 68, y: 55), modifiers: .control), s)
        #expect(s.transformPreview != nil)
        switch action {
        case "escape": #expect(move.keyDown(.escape, modifiers: [], s))
        case "undo": s.undo()
        default: s.selectTool(.brush)
        }
        #expect(s.transformPreview == nil)
        #expect(!s.isFreeTransforming)
        #expect(s.history.entries.count == (action == "tool" ? 2 : 1))
        if action == "tool" {
            #expect(try shapeAndCache(s.document, id: layer.id).0.kind.isCubicPath)
            s.undo()
        }
        #expect(try shapeAndCache(s.document, id: layer.id).0 == shape)
    }

    private func shapeAndCache(_ doc: ChromaCore.Document, id: LayerID) throws -> (ShapeContent, RasterContent) {
        let content = try #require(doc.layer(id)?.content)
        return try #require({
            if case .shape(let shape, let cache) = content { return (shape, cache) }
            return nil as (ShapeContent, RasterContent)?
        }())
    }

    @Test func targetReasonsAndNoOpApply() {
        let rect = IntRect(origin: origin, size: IntSize(width: 16, height: 13))
        let pixels = rasterLayer(format: .rgba8, rect: rect)
        let group = Layer.group("Group")
        let adjustment = Layer(name: "Invert", content: .adjustment(.invert))
        let s = session(Document(size: size, layers: [pixels, group, adjustment]))
        for (id, reason) in [(nil as LayerID?, "Select a layer to transform."),
                             (group.id, "The group has no content to transform."),
                             (adjustment.id, "Adjustment layers have no content to transform.")] {
            s.modifyWithoutHistory { $0.setActiveLayer(id) }
            #expect(s.layerTransformReason() == reason)
            #expect(s.menuFacts.layerTurn == reason)
            s.turnActiveLayer(.half)
            #expect(s.history.entries.count == 1)
        }
        s.selectLayer(pixels.id)
        s.beginLayerTransform()
        for _ in 0..<4 { s.turnActiveLayer(.clockwise90) }
        s.activeTool.commitPending(s)
        #expect(s.history.entries.count == 1)
        #expect(s.transformAgainReason != nil)
    }

    /// Adding a mask selects it. The layer still transforms, and its linked mask goes with it.
    @Test func aSelectedMaskLeavesTheLayerTransformable() throws {
        let rect = IntRect(origin: origin, size: IntSize(width: 16, height: 12))
        var unmasked = rasterLayer(format: .rgba8, rect: rect)
        unmasked.mask = nil
        let s = session(Document(size: size, layers: [unmasked]))
        let id = try #require(s.document.activeLayerID)
        s.modifyWithoutHistory { $0.selection = Selection(rect: rect, canvas: $0.size) }
        s.addMask(id, .revealSelection)
        s.modifyWithoutHistory { $0.selection = nil }
        s.paintTarget = .mask
        #expect(s.layerTransformReason() == nil && s.menuFacts.layerTurn == nil && s.menuFacts.layerFlip == nil)
        let steps = s.history.entries.count
        s.turnActiveLayer(.clockwise90)
        let layer = try #require(s.document.layer(id)), bounds = try #require(layer.raster?.contentBounds())
        #expect(bounds.size == IntSize(width: 12, height: 16) && s.history.entries.count == steps + 1)
        #expect(layer.mask?.coverage(atDocument: bounds.origin) == 1)
        #expect(layer.mask?.coverage(atDocument: IntPoint(x: bounds.maxX, y: bounds.y)) == 0)
        s.flipActiveLayer(horizontal: true)
        #expect(s.history.entries.count == steps + 2)
        s.beginLayerTransform()
        #expect(s.isFreeTransforming)
    }

    @Test(arguments: [ColorScheme.light, .dark])
    func moveOptionsShowThePendingTransformMode(_ scheme: ColorScheme) {
        _ = NSApplication.shared
        let rect = IntRect(origin: origin, size: IntSize(width: 40, height: 32))
        let s = session(Document(size: size, layers: [rasterLayer(format: .rgba8, rect: rect)]))
        let panel = HostedPanel(
            HStack { MoveTransformControls() }.environment(s).environment(\.colorScheme, scheme),
            size: CGSize(width: 630, height: 42)
        )
        defer { panel.close() }
        panel.window.appearance = NSAppearance(named: scheme == .light ? .aqua : .darkAqua)
        let mode = { panel.elements.first { $0.label == "Mode" && $0.role != .staticText } }
        #expect(mode() == nil)
        s.beginLayerTransform(.skew)
        #expect(panel.wait { mode()?.isEnabled == true && mode()?.value == "Skew" })
        s.beginLayerTransform(.rotate)
        #expect(panel.wait { mode()?.value == "Rotate" })
        s.activeTool.cancelPending(s)
        #expect(panel.wait { mode() == nil })
    }

    private func rasterLayer(format: PixelFormat, rect: IntRect) -> Layer {
        var buf = PixelBuffer(width: rect.width, height: rect.height, fill: .black)
        buf.setPixel(0, 0, SIMD4(0.01, 0.16, 0.24, 0.48))
        var layer = Layer.pixels("Pixels", buffer: buf, at: rect.origin, format: format)
        layer.withPixels { raster in
            _ = raster.surface.editTileBytes(at: TileCoord(x: 0, y: 0)) { bytes in
                let index = (Tile.size + 1) * format.bytesPerPixel
                switch format {
                case .rgba8: bytes.storeBytes(of: UInt32(0x00_DA_17_BB), toByteOffset: index, as: UInt32.self)
                case .rgba16u: bytes.storeBytes(of: SIMD4<UInt16>(65_533, 9, 491, 0), toByteOffset: index, as: SIMD4<UInt16>.self)
                case .rgba16f: bytes.storeBytes(of: SIMD4<UInt16>(0x2452, 0x3132, 0x0007, 0x3791), toByteOffset: index, as: SIMD4<UInt16>.self)
                case .rgba32f:
                    bytes.storeBytes(of: SIMD4<Float>(-0.0000137, 1.211203, 0.012341, 0.771092),
                                     toByteOffset: index, as: SIMD4<Float>.self)
                }
                return true
            }
        }
        var mask = LayerMask(size: .zero, origin: rect.origin)
        mask.setWordBuffer(GrayMask16(size: IntSize(width: 2, height: 3), data: [3, 47, 42_984, 16, 39, 7]))
        layer.mask = mask
        return layer
    }

    @Test(arguments: [false, true], [false, true])
    func vectorMasksFollowMoveAndFreeTransform(linked: Bool, multiple: Bool) throws {
        let rect = IntRect(origin: origin, size: IntSize(width: 20, height: 16))
        var first = rasterLayer(format: .rgba8, rect: rect)
        let second = rasterLayer(format: .rgba8, rect: rect.offset(by: IntPoint(x: 40, y: 0)))
        let points = [CGPoint(x: 24, y: 20), CGPoint(x: 32, y: 20), CGPoint(x: 32, y: 28), CGPoint(x: 24, y: 28)]
        let path = VectorPath(name: "Clip", subpaths: [Subpath(anchors: points.map { PathAnchor($0) }, isClosed: true)])
        let mask = try #require(VectorMask(path: path, isLinked: linked))
        first.vectorMask = mask
        var doc = ChromaCore.Document(size: size, layers: [first, second])
        doc.setActiveLayer(first.id)
        if multiple { doc.selectedLayerIDs = [first.id, second.id] }
        let editor = session(doc)
        editor.selectTool(.move)
        #expect(editor.activeTool.keyDown(.right, modifiers: [], editor))
        let moved = try #require(editor.document.layer(first.id)?.vectorMask)
        #expect(moved.bounds == (linked ? mask.bounds.offset(by: IntPoint(x: 1, y: 0)) : mask.bounds))
        editor.undo()
        #expect(editor.document.layer(first.id)?.vectorMask == mask)
        editor.redo()
        #expect(editor.document.layer(first.id)?.vectorMask == moved)

        SelectionTools.beginFreeTransform(editor)
        drag(editor, from: CGPoint(x: 32, y: 26), to: CGPoint(x: 36, y: 29), modifiers: [.control])
        let sample = try #require(editor.transformPreview)
        #expect(editor.document.layer(first.id)?.vectorMask == moved)
        #expect(!sample.isIdentity)
        editor.activeTool.commitPending(editor)
        let transformed = try #require(editor.document.layer(first.id)?.vectorMask)
        #expect(transformed.path == path)
        #expect(transformed.bounds == (linked ? moved.bounds.offset(by: IntPoint(x: 4, y: 3)) : moved.bounds))
        if multiple {
            #expect(editor.document.layer(second.id)?.raster?.offset == (second.raster?.offset ?? .zero) + IntPoint(x: 5, y: 3))
        }
        editor.undo()
        #expect(editor.document.layer(first.id)?.vectorMask == moved)
    }

    @Test(arguments: [true, false])
    func shapePropertiesCarryOnlyLinkedVectorMasks(linked: Bool) throws {
        let shape = ShapeContent(kind: .rectangle(cornerRadius: 0),
                                 rect: CGRect(x: 10, y: 12, width: 20, height: 24), fill: .black)
        let rendered = ShapeRenderer.render(shape, colorSpace: ColorProfile.sRGB.cgColorSpace)
        var layer = Layer(name: "Rectangle", content: .shape(shape, rendered: rendered))
        layer.vectorMask = try vectorClip(x: 14, y: 18, width: 6, height: 8, linked: linked)
        let editor = session(Document(size: size, layers: [layer]))
        var changed = shape
        for (edge, value) in [(ShapeFrameEdge.x, 20.0), (.y, 18.0), (.width, 40.0), (.height, 48.0)] {
            changed = changed.settingFrame(edge, to: value)
        }
        editor.updateShape(layer.id, changed, commit: "Edit Shape")
        let expected = linked ? IntRect(x: 28, y: 30, width: 12, height: 16) : IntRect(x: 14, y: 18, width: 6, height: 8)
        #expect(editor.document.layer(layer.id)?.vectorMask?.bounds == expected)
        editor.undo()
        #expect(editor.document.layer(layer.id)?.vectorMask == layer.vectorMask)
    }

    @Test(arguments: [true, false])
    func nativeCMYKMoveCarriesOnlyLinkedVectorMasks(linked: Bool) throws {
        let format = CMYKFormat.cmyk8
        var doc = Document(size: size, inkFormat: format, profile: try .generic(), background: .black(format))
        let id = try #require(doc.activeLayerID)
        let mask = try vectorClip(x: 10, y: 12, width: 6, height: 8, linked: linked)
        doc.updateLayer(id) { $0.locks = []; $0.vectorMask = mask }
        let editor = session(doc)
        editor.selectTool(.move)
        drag(editor, from: CGPoint(x: 12, y: 13), to: CGPoint(x: 19, y: 17), modifiers: .control)
        #expect(editor.document.layer(id)?.inkRaster?.offset == IntPoint(x: 7, y: 4))
        let expected = IntRect(x: linked ? 17 : 10, y: linked ? 16 : 12, width: 6, height: 8)
        #expect(editor.document.layer(id)?.vectorMask?.bounds == expected)
        editor.undo()
        #expect(editor.document.layer(id)?.vectorMask == mask)
    }

    @Test func ungroupPreservesTheMaskOrRefusesTheOperation() throws {
        let child = Layer(name: "Child", content: .solidColor(.white))
        var group = Layer.group("Group", children: [child])
        let mask = try vectorClip(x: 0, y: 0, width: 4, height: 4)
        group.vectorMask = mask
        let editor = session(Document(size: size, layers: [group]))
        editor.ungroup(group.id)
        #expect(editor.document.layers.map(\.id) == [child.id])
        #expect(editor.document.layer(child.id)?.vectorMask == mask)
        editor.undo()
        #expect(editor.document.layer(group.id)?.vectorMask == mask)

        let other = Layer(name: "Other", content: .solidColor(.white))
        for children in [[child, other], [maskedChild(child, mask: mask)]] {
            let grouped = Layer(id: group.id, name: "Group", content: .group(GroupContent(children: children)))
            var clipped = grouped
            clipped.vectorMask = mask
            let refused = session(Document(size: size, layers: [clipped]))
            refused.ungroup(group.id)
            #expect(refused.document.layers.map(\.id) == [group.id])
            #expect(refused.document.layer(group.id)?.children?.map(\.id) == children.map(\.id))
        }
    }

    enum VectorMaskBake: CaseIterable { case mergeDown, mergeVisible, flatten, rasterizeStyle }

    @Test(arguments: VectorMaskBake.allCases)
    func destructiveCommandsBakeVectorCoverageOnce(_ command: VectorMaskBake) throws {
        let size = IntSize(width: 12, height: 8)
        var paint = Layer.pixels("Background", buffer: PixelBuffer(width: 12, height: 8, fill: .black), format: .rgba16u)
        paint.vectorMask = try vectorClip(x: 2.5, y: 0, width: 7.5, height: 8)
        if command == .flatten { paint.locks = [.position] }
        if command == .rasterizeStyle {
            var stroke = StrokeEffect()
            stroke.color = .black
            stroke.position = .inside
            stroke.size = 1
            paint.style = LayerStyle()
            paint.style?.stroke = stroke
        }
        var doc = Document(size: size, pixelFormat: .rgba16u, layers: [paint])
        if command == .mergeDown || command == .mergeVisible {
            let empty = Layer.pixels("Upper", format: .rgba16u)
            doc.layers.append(empty)
            doc.setActiveLayer(empty.id)
        }
        let editor = session(doc)
        switch command {
        case .mergeDown: editor.mergeDown()
        case .mergeVisible: editor.mergeVisible()
        case .flatten: editor.flattenImage()
        case .rasterizeStyle: editor.rasterizeLayer(paint.id)
        }
        #expect(editor.document.layers.count == 1)
        let baked = try #require(editor.document.activeLayer)
        #expect(baked.vectorMask == nil)
        let visible = editor.compositor.flatten(editor.document)
        #expect(visible.pixel(4, 4) == RGBA.black.premultiplied)
        let edge = visible.pixel(2, 4)
        if command == .flatten {
            #expect(visible.pixel(0, 4) == RGBA.white.premultiplied)
            #expect(edge.w == 1 && abs(edge.x - 0.5) < 0.08)
        } else {
            #expect(visible.pixel(0, 4) == .zero)
            #expect(abs(edge.w - 0.5) < 0.08)
        }
    }

    @Test(arguments: VectorMaskBake.allCases)
    func destructiveCommandsPreserveMaskShapedShadow(_ command: VectorMaskBake) throws {
        let size = IntSize(width: 48, height: 40)
        var layer = Layer.pixels("Cutout", buffer: PixelBuffer(width: size.width, height: size.height, fill: .white), format: .rgba16u)
        layer.vectorMask = try vectorClip(x: 9, y: 10, width: 12, height: 12)
        layer.mask = LayerMask(size: size)
        layer.layerMaskHidesEffects = true
        var shadow = DropShadowEffect()
        shadow.useGlobalLight = false
        shadow.angle = 180
        shadow.distance = 8
        shadow.size = 0
        shadow.opacity = 1
        layer.style = LayerStyle()
        layer.style?.dropShadow = shadow
        var doc = Document(size: size, pixelFormat: .rgba16u, layers: [layer])
        if command == .mergeDown || command == .mergeVisible {
            let empty = Layer.pixels("Upper", format: .rgba16u)
            doc.layers.append(empty)
            doc.setActiveLayer(empty.id)
        }
        let editor = session(doc)
        let point = IntRect(x: 23, y: 15, width: 1, height: 1)
        let before = try editor.compositor.samplePrecise(editor.document, in: point).colors
        #expect(before.first == RGBA.black.premultiplied)
        switch command {
        case .mergeDown: editor.mergeDown()
        case .mergeVisible: editor.mergeVisible()
        case .flatten: editor.flattenImage()
        case .rasterizeStyle: editor.rasterizeLayer(layer.id)
        }
        let baked = try #require(editor.document.activeLayer)
        #expect(baked.mask == nil && baked.vectorMask == nil && baked.style == nil)
        #expect(try editor.compositor.samplePrecise(editor.document, in: point).colors == before)
        editor.undo()
        #expect(editor.document.layer(layer.id)?.layerMaskHidesEffects == true)
    }

    private func maskedChild(_ child: Layer, mask: VectorMask) -> Layer {
        var result = child
        result.vectorMask = mask
        return result
    }

    private func vectorClip(x: Double, y: Double, width: Double, height: Double, linked: Bool = true) throws -> VectorMask {
        let points = [CGPoint(x: x, y: y), CGPoint(x: x + width, y: y),
                      CGPoint(x: x + width, y: y + height), CGPoint(x: x, y: y + height)]
        return try #require(VectorMask(path: VectorPath(name: "Clip", subpaths: [
            Subpath(anchors: points.map { PathAnchor($0) }, isClosed: true)
        ]), isLinked: linked))
    }

    private func session(_ document: ChromaCore.Document) -> EditorSession {
        let defaults = TestDefaults.make("transform-commands")
        let app = AppModel(swatchDefaults: defaults)
        app.openWindow = nil
        app.profileLibrary = ProfileLibrary(settings: ColorSettings(defaults: defaults), files: [])
        let session = EditorSession(document: document, name: "Transform Commands", app: app, viewDefaults: defaults)
        session.viewport = Viewport(zoom: 1)
        return session
    }

    private func drag(_ session: EditorSession, from: CGPoint, to: CGPoint, modifiers: ToolModifiers = []) {
        let tool = session.activeTool
        tool.mouseDown(ToolEvent(location: from, modifiers: modifiers), session)
        tool.mouseDragged(ToolEvent(location: to, modifiers: modifiers), session)
        tool.mouseUp(ToolEvent(location: to, modifiers: modifiers), session)
    }
}
