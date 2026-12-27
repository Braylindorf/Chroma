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
