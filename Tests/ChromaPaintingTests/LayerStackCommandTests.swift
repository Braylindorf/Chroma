import ChromaCore
@testable import ChromaUI
import Testing

/// Group, ungroup, merge and delete leave the stack, the pixels and the active layer as a person expects.
@MainActor
@Suite(.serialized) struct LayerStackCommandTests {
    private let size = IntSize(width: 32, height: 32)

    private func layer(_ name: String, _ color: RGBA = .black, format: PixelFormat = .rgba8) -> Layer {
        .pixels(name, buffer: PixelBuffer(width: size.width, height: size.height, fill: color), format: format)
    }

    private func session(_ layers: [Layer], active: LayerID, format: PixelFormat = .rgba8, mode: ColorMode = .rgb) -> EditorSession {
        var doc = Document(size: size, pixelFormat: format, layers: layers)
        doc.colorMode = mode
        doc.setActiveLayer(active)
        return EditorSession(document: doc, name: "Stack", app: AppModel())
    }

    private func group(_ name: String, _ children: [Layer]) -> Layer {
        var group = Layer.group(name)
        group.withChildren { $0 = children }
        return group
    }

    @Test func removingActiveLayerSelectsTheNearestRowInPanelOrder() throws {
        for _ in 0..<12 {
            let bottom = layer("Bottom"), middle = layer("Middle"), top = layer("Top")
            let s = session([bottom, middle, top], active: bottom.id)
            let original = s.history.current.id
            s.selectLayer(middle.id, extend: true)
            s.selectLayer(top.id, extend: true)
            s.selectLayer(top.id, extend: true)
            #expect(s.document.selectedLayerIDs == [bottom.id, middle.id])
            #expect(s.document.activeLayerID == middle.id)
            #expect(s.history.current.id == original)
            let active = try #require(s.document.activeLayerID)
            s.renameLayer(active, "Target")
            #expect(s.document.layer(middle.id)?.name == "Target")
            #expect(s.document.layer(bottom.id)?.name == "Bottom")
        }
    }

    @Test func removingGroupMemberBreaksTiesUpwardAndPreservesOtherActiveRows() {
        let bottom = layer("Bottom"), inner = layer("Inner"), outer = layer("Outer")
        let folder = group("Folder", [inner])
        let s = session([bottom, folder, outer], active: bottom.id)
        s.selectLayer(outer.id, extend: true)
        s.selectLayer(folder.id, extend: true)
        s.selectLayer(inner.id, extend: true)
        s.selectLayer(inner.id, extend: true)
        // Folder and Bottom are each one row away. Folder is above Inner.
        #expect(s.document.activeLayerID == folder.id)
        s.selectLayer(bottom.id, extend: true)
        #expect(s.document.activeLayerID == folder.id)
        #expect(s.document.selectedLayerIDs == [folder.id, outer.id])
        #expect(s.history.entries.count == 1)
    }

    @Test func removingVisibleActiveLayerKeepsASelectionInsideACollapsedGroup() {
        let first = layer("First"), second = layer("Second"), top = layer("Top")
        let folder = group("Folder", [first, second])
        let s = session([folder, top], active: first.id)
        s.selectLayer(second.id, extend: true)
        s.selectLayer(top.id, extend: true)
        s.setGroupDisclosure(folder.id, expanded: false)
        s.selectLayer(top.id, extend: true)
        #expect(s.document.activeLayerID == first.id)
        #expect(s.document.selectedLayerIDs == [first.id, second.id])
        #expect(s.history.entries.count == 1)
    }

    @Test func adjustmentsUseTheFirstFreeNameAcrossTheStack() throws {
        let base = layer("Base"), named = layer("Invert 1")
        let s = session([group("Group", [named]), base], active: base.id)
        s.addAdjustmentLayer(.invert)
        let second = try #require(s.document.activeLayerID)
        #expect(s.document.activeLayer?.name == "Invert 2")
        s.selectLayer(base.id)
        s.addAdjustmentLayer(.invert, clipToBelow: true)
        #expect(s.document.activeLayer?.name == "Invert 3")
        #expect(s.document.activeLayer?.isClippingMask == true)
        s.undo()
        #expect(s.document.layer(second)?.name == "Invert 2")
        #expect(s.document.layers.count == 3)
        s.redo()
        #expect(s.document.activeLayer?.name == "Invert 3")
        #expect(s.document.activeLayer?.isClippingMask == true)

        s.renameLayer(second, "Custom")
        s.addAdjustmentLayer(.invert)
        #expect(s.document.activeLayer?.name == "Invert 2")
        s.addAdjustmentLayer(.levels(.init()))
        #expect(s.document.activeLayer?.name == "Levels 1")
        s.addLayer(Layer(name: "Imported", content: .adjustment(.invert)), name: "Add")
        #expect(s.document.activeLayer?.name == "Imported")
        #expect(s.document.layer(second)?.name == "Custom")
        #expect(s.document.layer(named.id)?.name == "Invert 1")
    }

    // MARK: Group and ungroup

    /// A selected child goes wherever its selected group goes.
    @Test func groupingAGroupWithItsOwnChildKeepsItsPlaceAndContents() throws {
        let bottom = layer("Bottom"), child = layer("Child"), sibling = layer("Sibling"), top = layer("Top")
        let inner = group("Inner", [child, sibling])
        let s = session([bottom, inner, top], active: inner.id)
        s.selectLayer(inner.id)
        s.selectLayer(child.id, extend: true)
        s.groupSelectedLayers()
        #expect(s.document.layers.count == 3)
        #expect(s.document.layers.map(\.id).first == bottom.id && s.document.layers.map(\.id).last == top.id)
        let made = try #require(s.document.layers[safe: 1])
        #expect(s.document.activeLayerID == made.id && made.id != inner.id)
        #expect(made.children?.map(\.id) == [inner.id])
        #expect(made.children?.first?.children?.map(\.id) == [child.id, sibling.id])
        s.undo()
        #expect(s.document.layers.map(\.id) == [bottom.id, inner.id, top.id])
    }

    @Test(arguments: [0, 1, 2]) func ungroupingAnEmptyGroupLeavesAnActiveLayer(_ position: Int) {
        let a = layer("A"), b = layer("B"), empty = group("Empty", [])
        var layers = [a, b]
        layers.insert(empty, at: position)
        let s = session(layers, active: empty.id)
        s.ungroup(empty.id)
        #expect(s.document.layers.map(\.id) == [a.id, b.id])
        #expect(s.document.activeLayerID == (position == 2 ? b.id : a.id))
        #expect(s.document.selectedLayerIDs == Set([s.document.activeLayerID].compactMap { $0 }))
    }

    // MARK: Merge

    @Test(arguments: [PixelFormat.rgba8, .rgba16u, .rgba32f], [255, 256])
    func mergeAndFlattenAtGroupLimit(_ format: PixelFormat, depth: Int) throws {
        let bottom = layer("Bottom", .black, format: format)
        let paint = layer("Paint", RGBA(r: 1, g: 0, b: 0), format: format)
        var stack = paint
        for _ in 0..<depth { stack = group("Group", [stack]) }
        for command in ["Flatten Image", "Merge Visible", "Merge Down"] {
            let s = session([bottom, stack], active: stack.id, format: format)
            s.markSavedAtCurrentState()
            s.renameLayer(bottom.id, "Renamed")
            s.undo()
            let before = s.history.current.id
            #expect(!s.isDirty && s.history.canRedo)
            switch command {
            case "Flatten Image": s.flattenImage()
            case "Merge Visible": s.mergeVisible()
            default: s.mergeDown()
            }
            if depth == 255 {
                #expect(s.document.layers.count == 1, "\(command)")
                #expect(s.document.activeLayer?.raster?.pixel(atDocument: .zero) == SIMD4<Float>(1, 0, 0, 1), "\(command)")
                #expect(s.isDirty && !s.history.canRedo)
                s.undo()
                #expect(s.history.current.id == before)
            } else {
                #expect(s.statusMessage?.contains("255") == true, "\(command): \(s.statusMessage ?? "no warning")")
                #expect(s.history.current.id == before && !s.isDirty && s.history.canRedo, "\(command)")
                #expect(s.document.layers.map(\.id) == [bottom.id, stack.id])
                #expect(s.document.activeLayerID == stack.id)
                #expect(s.document.layer(paint.id)?.raster?.pixel(atDocument: .zero) == SIMD4<Float>(1, 0, 0, 1))
                s.redo()
                #expect(s.document.layer(bottom.id)?.name == "Renamed")
            }
        }
    }

    @Test(arguments: [PixelFormat.rgba8, .rgba16u, .rgba32f])
    func mergeVisibleKeepsClipsOfAHiddenBase(_ format: PixelFormat) {
        let bottom = layer("Bottom", .black, format: format), upper = layer("Upper", .white, format: format)
        var base = layer("Hidden", .white, format: format)
        var first = layer("First", .black, format: format), second = layer("Second", .black, format: format)
        base.isVisible = false
        first.isClippingMask = true
        second.isClippingMask = true
        let s = session([base, first, second, bottom, upper], active: second.id, format: format)
        let before = s.history.current.id
        #expect(s.availability.mergeVisible == nil)
        s.mergeVisible()
        let kept = [base.id, first.id, second.id, bottom.id]
        #expect(s.document.layers.map(\.id) == kept)
        #expect(s.document.activeLayerID == bottom.id)
        #expect(s.document.layer(bottom.id)?.raster?.pixel(atDocument: .zero) == SIMD4<Float>(repeating: 1))
        s.undo()
        #expect(s.history.current.id == before && s.document.layers.map(\.id) == kept + [upper.id])
        s.redo()
        #expect(s.document.layers.map(\.id) == kept)
        let merged = s.history.current.id
        #expect(s.availability.mergeVisible != nil)
        s.mergeVisible()
        #expect(s.history.current.id == merged)
        s.setVisibility(base.id, true)
        #expect(s.document.layer(first.id)?.isClippingMask == true && s.document.layer(second.id)?.isClippingMask == true)
        #expect(s.availability.mergeVisible == nil)
    }

    @Test(arguments: [true, false])
    func mergeVisibleProtectsHiddenClippingRunsInsideGroups(innerVisible: Bool) throws {
        let bottom = layer("Bottom"), upper = layer("Upper")
        var base = layer("Hidden"), clip = layer("Clip")
        base.isVisible = false
        clip.isClippingMask = true
        var inner = group("Inner", [base, clip])
        inner.isVisible = innerVisible
        let outer = group("Outer", [layer("Visible"), inner])
        let s = session([bottom, outer, upper], active: upper.id)
        let before = s.history.current.id
        let reason = s.availability.mergeVisible
        try #require(reason?.contains(clip.name) == true)
        #expect(s.menuFacts.mergeVisibleReason == reason)
        s.mergeVisible()
        #expect(s.statusMessage == reason && s.history.current.id == before)
        #expect(s.document.layer(clip.id)?.isClippingMask == true)
        s.setVisibility(outer.id, false)
        #expect(s.menuFacts.mergeVisibleReason == nil)
        #expect(s.availability.mergeVisible == nil)
        s.mergeVisible()
        #expect(s.document.layers.map(\.id) == [bottom.id, outer.id])
        #expect(s.document.layer(clip.id)?.isClippingMask == true)
        s.undo()
        s.setVisibility(outer.id, true)
        s.setVisibility(base.id, true)
        #expect(s.availability.mergeVisible == nil)
    }

    /// A hidden layer isn't in the composite, so merging one would throw its pixels away.
    @Test(arguments: [PixelFormat.rgba8, .rgba16u, .rgba32f], [true, false])
    func mergeDownRefusesAHiddenLayer(_ format: PixelFormat, _ hidesLower: Bool) {
        var lower = layer("Lower", RGBA(r: 1, g: 0, b: 0), format: format)
        var upper = layer("Upper", RGBA(r: 0, g: 0, b: 1), format: format)
        if hidesLower { lower.isVisible = false } else { upper.isVisible = false }
        let s = session([lower, upper], active: upper.id, format: format)
        let steps = s.history.entries.count
        let reason = "Show both layers to merge them."
        #expect(s.availability.mergeDown == reason)
        s.mergeDown()
        #expect(s.statusMessage == reason)
        #expect(s.document.layers.map(\.id) == [lower.id, upper.id] && s.history.entries.count == steps)
        #expect(s.document.layer(lower.id)?.raster?.pixel(atDocument: IntPoint(x: 4, y: 4)).x == 1)
        s.setVisibility(hidesLower ? lower.id : upper.id, true)
        #expect(s.availability.mergeDown == nil)
        s.mergeDown()
        #expect(s.document.layers.map(\.id) == [lower.id])
        #expect(s.document.layer(lower.id)?.raster?.pixel(atDocument: IntPoint(x: 4, y: 4)).z == 1)
    }

    @Test(arguments: [false, true])
    func flattenChecksBothDenseBuffers(locked: Bool) {
        var paint = layer("Partial", RGBA(r: 0, g: 0, b: 0, a: 0.5))
        if locked { paint.locks = [.position] }
        let s = session([paint], active: paint.id)
        s.renameLayer(paint.id, "Changed")
        s.undo()
        let before = s.history.current.id
        let bytes = UInt64(2 * PixelBuffer.bytesPerPixel * size.area)
        EditorSession.$flattenMemory.withValue(bytes - 1) {
            #expect(s.availability.flatten?.contains("memory") == true)
            s.flattenImage()
            #expect(s.history.current.id == before && s.history.canRedo)
            #expect(s.document.activeLayerID == paint.id)
        }
        EditorSession.$flattenMemory.withValue(bytes) {
            #expect(s.availability.flatten == nil)
            s.flattenImage()
            #expect(s.history.current.id != before && !s.history.canRedo)
        }
    }

    /// Flattening one layer still bakes its opacity, its effects and the white behind it.
    @Test func flattenIsRefusedOnlyWhenNothingIsLeftToFlatten() {
        var faded = layer("Faded", .black)
        faded.opacity = 0.5
        let s = session([faded], active: faded.id)
        #expect(s.availability.flatten == nil)
        s.flattenImage()
        let pixel = s.document.activeLayer?.raster?.pixel(atDocument: IntPoint(x: 4, y: 4))
        #expect(pixel.map { abs($0.x - 0.5) < 0.01 && $0.w == 1 } == true)
        #expect(s.document.activeLayer?.opacity == 1)
        let steps = s.history.entries.count
        #expect(s.availability.flatten == "The image is already flat.")
        s.flattenImage()
        #expect(s.statusMessage == "The image is already flat." && s.history.entries.count == steps)
    }

    @Test(arguments: [PixelFormat.rgba8, .rgba16u, .rgba32f], [true, false])
    func flattenMattesLockedPixels(_ format: PixelFormat, shifted: Bool) throws {
        var paint = layer("Paint", shifted ? .black : .black.withAlpha(0.5), format: format)
        if shifted { paint.withPixels { $0.offset.x = size.width / 2 } }
        paint.locks = .position
        let s = session([paint], active: paint.id, format: format)
        let before = s.history.current.id
        let left = IntPoint(x: 0, y: 0), right = IntPoint(x: size.width - 1, y: 0)
        #expect(s.availability.flatten == nil)
        s.flattenImage()
        let background = try #require(s.document.activeLayer?.raster)
        for point in [left, right] {
            let pixel = background.pixel(atDocument: point)
            let expected: Float = shifted ? (point == left ? 1 : 0) : 0.5
            #expect(pixel.w == 1 && abs(pixel.x - expected) < 0.01)
            #expect(pixel.x == pixel.y && pixel.y == pixel.z)
        }
        #expect(s.availability.flatten == "The image is already flat.")
        s.undo()
        #expect(s.history.current.id == before && s.document.activeLayerID == paint.id)
        #expect(s.document.activeLayer?.locks == .position)
        #expect(s.document.activeLayer?.raster?.pixel(atDocument: left) == paint.raster?.pixel(atDocument: left))
        #expect(s.availability.flatten == nil)
    }

    @Test func flattenRechecksCoverageAfterEditingTheSameLayer() throws {
        var paint = layer("Background")
        paint.locks = .position
        let s = session([paint], active: paint.id)
        #expect(s.availability.flatten == "The image is already flat.")
        let hole = IntPoint(x: 13, y: 22)
        s.perform("Erase") { document in
            document.updateLayer(paint.id) { layer in
                layer.withPixels { $0.write(PixelBuffer(width: 1, height: 1), atDocument: hole) }
            }
        }
        #expect(s.availability.flatten == nil)
        s.flattenImage()
        let background = try #require(s.document.activeLayer)
        #expect(background.raster?.pixel(atDocument: hole) == SIMD4<Float>(repeating: 1))
        #expect(s.availability.flatten == "The image is already flat.")
        s.perform("Offset") { document in
            document.updateLayer(background.id) { $0.withPixels { $0.offset.x += 1 } }
        }
        #expect(s.availability.flatten == nil)
        s.undo()
        #expect(s.availability.flatten == "The image is already flat.")
        s.perform("Extend Canvas") { $0.size.width += 1 }
        #expect(s.availability.flatten == nil)
    }

    @Test(arguments: CMYKFormat.allCases)
    func flattenChecksNativeCoverage(_ format: CMYKFormat) throws {
        var doc = Document(size: size, inkFormat: format, profile: try .generic(), background: .black(format))
        let id = try #require(doc.activeLayerID)
        let spot = IntPoint(x: 11, y: 13)
        doc.updateLayer(id) { layer in
            layer.locks = .position
            layer.withInks { $0.fill(IntRect(x: spot.x, y: spot.y, width: 1, height: 1), with: .clear) }
        }
        let s = EditorSession(document: doc, name: "Stack", app: AppModel())
        #expect(s.availability.flatten == nil)
        s.flattenImage()
        #expect(s.document.activeLayer?.inkRaster?.sample(at: spot) == .paper(format))
        #expect(s.availability.flatten == "The image is already flat.")
        s.undo()
        #expect(s.document.activeLayer?.inkRaster?.sample(at: spot) == .clear)
    }

    @Test func flattenRecognizesItsMatteAcrossTiles() throws {
        let size = IntSize(width: Tile.size + 1, height: Tile.size)
        let paint = layer("Small")
        let doc = Document(size: size, layers: [paint])
        let s = EditorSession(document: doc, name: "Stack", app: AppModel())
        s.flattenImage()
        #expect(s.availability.flatten == "The image is already flat.")
        let id = try #require(s.document.activeLayerID)
        s.perform("Erase") { document in
            document.updateLayer(id) { layer in
                layer.withPixels { $0.write(PixelBuffer(width: 1, height: 1), atDocument: IntPoint(x: Tile.size, y: 0)) }
            }
        }
        #expect(s.availability.flatten == nil)
        s.undo()
        #expect(s.availability.flatten == "The image is already flat.")
    }

    // MARK: Delete

    /// The layer below the lowest deleted one becomes active, whatever order the selection holds them in.
    @Test func deletingSeveralLayersActivatesTheLayerBelowThem() {
        for _ in 0..<12 {
            let layers = (0..<6).map { layer("\($0)") }
            let s = session(layers, active: layers[2].id)
            s.deleteLayers(Set(layers[2...4].map(\.id)))
            #expect(s.document.activeLayerID == layers[1].id)
        }
        let layers = (0..<3).map { layer("\($0)") }
        let s = session(layers, active: layers[0].id)
        s.deleteLayers(Set(layers[0...1].map(\.id)))
        #expect(s.document.activeLayerID == layers[2].id)
    }
}
