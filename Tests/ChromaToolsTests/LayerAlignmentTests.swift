import ChromaCore
import ChromaTools
import CoreGraphics
import Testing

@Suite struct LayerAlignmentTests {
    private let size = IntSize(width: 120, height: 100)

    private func pixels(_ rect: IntRect, format: PixelFormat = .rgba16f) -> Layer {
        Layer.pixels("Pixels", buffer: PixelBuffer(width: rect.width, height: rect.height, fill: .white),
                     at: rect.origin, format: format)
    }

    private func document(_ layers: [Layer], selecting ids: [LayerID]? = nil) -> Document {
        var doc = Document(size: size, layers: layers)
        doc.selectedLayerIDs = Set(ids ?? layers.map(\.id))
        return doc
    }

    private func fixture() -> (Document, [LayerID]) {
        let left = pixels(IntRect(x: 10, y: 9, width: 8, height: 12))
        let middle = pixels(IntRect(x: 26, y: 22, width: 20, height: 10))
        let right = pixels(IntRect(x: 70, y: 67, width: 12, height: 18))
        return (document([right, left, middle]), [left.id, middle.id, right.id])
    }

    @Test func availabilityFindsContentAndLocksInsideDeepGroups() {
        for locked in [false, true] {
            var layer = pixels(IntRect(x: 0, y: 0, width: 1, height: 1))
            if locked { layer.locks.insert(.position) }
            for _ in 0..<25 { layer = .group("Group", children: [.pixels("Empty"), layer]) }
            let menu = LayerAlignment.Availability(in: document([layer]))
            let reason = menu.reason(for: .align(.left), reference: .canvas)
            #expect(reason == (locked ? "The selected layers have locked positions." : nil))
        }
    }

    @Test(arguments: LayerAlignment.Anchor.allCases)
    func alignEveryAnchorToLayerUnion(_ anchor: LayerAlignment.Anchor) throws {
        let (doc, ids) = fixture()
        let expected: [Int]
        let horizontal: Bool
        switch anchor {
        case .left: expected = [0, -16, -60]; horizontal = true
        case .horizontalCenter: expected = [32, 10, -30]; horizontal = true
        case .right: expected = [64, 36, 0]; horizontal = true
        case .top: expected = [0, -13, -58]; horizontal = false
        case .verticalCenter: expected = [32, 20, -29]; horizontal = false
        case .bottom: expected = [64, 53, 0]; horizontal = false
        }
        let offsets = try LayerAlignment.offsets(for: .align(anchor), reference: .selection, in: doc)
        for (id, distance) in zip(ids, expected) {
            let offset = horizontal ? IntPoint(x: distance, y: 0) : IntPoint(x: 0, y: distance)
            #expect(offsets[id] == (offset == .zero ? nil : offset))
        }
    }

    @Test(arguments: LayerAlignment.Anchor.allCases)
    func distributeEveryAnchorBetweenOuterAnchors(_ anchor: LayerAlignment.Anchor) throws {
        let (doc, ids) = fixture()
        let expected: IntPoint
        switch anchor {
        case .left: expected = IntPoint(x: 14, y: 0)
        case .horizontalCenter: expected = IntPoint(x: 9, y: 0)
        case .right: expected = IntPoint(x: 4, y: 0)
        case .top: expected = IntPoint(x: 0, y: 16)
        case .verticalCenter: expected = IntPoint(x: 0, y: 19)
        case .bottom: expected = IntPoint(x: 0, y: 21)
        }
        let offsets = try LayerAlignment.offsets(for: .distribute(anchor), reference: .selection, in: doc)
        #expect(offsets == [ids[1]: expected])
    }

    @Test func distributeSpacingOnBothAxes() throws {
        let (doc, ids) = fixture()
        let horizontal = try LayerAlignment.offsets(for: .spacing(.horizontal), reference: .selection, in: doc)
        let vertical = try LayerAlignment.offsets(for: .spacing(.vertical), reference: .selection, in: doc)
        #expect(horizontal == [ids[1]: IntPoint(x: 8, y: 0)])
        #expect(vertical == [ids[1]: IntPoint(x: 0, y: 17)])
    }

    @Test func alignOneLayerToPixelSelectionOrCanvas() throws {
        var (doc, ids) = fixture()
        doc.selectedLayerIDs = [ids[0]]
        #expect(throws: (any Error).self) {
            try LayerAlignment.offsets(for: .align(.right), reference: .selection, in: doc)
        }
        let canvas = try LayerAlignment.offsets(for: .align(.right), reference: .canvas, in: doc)
        #expect(canvas == [ids[0]: IntPoint(x: 102, y: 0)])
        doc.selection = Selection(rect: IntRect(x: 30, y: 30, width: 35, height: 35), canvas: size)
        let selection = try LayerAlignment.offsets(for: .align(.right), reference: .selection, in: doc)
        #expect(selection == [ids[0]: IntPoint(x: 47, y: 0)])
    }

    @Test func distributeToCanvasWithTwoLayersOrToPixelSelectionWithThree() throws {
        var (doc, ids) = fixture()
        doc.selectedLayerIDs = [ids[0], ids[2]]
        for operation: LayerAlignment.Operation in [.distribute(.left), .distribute(.horizontalCenter),
                                                    .distribute(.right), .spacing(.horizontal)] {
            #expect(throws: (any Error).self) {
                try LayerAlignment.offsets(for: operation, reference: .selection, in: doc)
            }
            let offsets = try LayerAlignment.offsets(for: operation, reference: .canvas, in: doc)
            #expect(offsets == [ids[0]: IntPoint(x: -10, y: 0), ids[2]: IntPoint(x: 38, y: 0)])
        }
        doc.selectedLayerIDs.insert(ids[1])
        doc.selection = Selection(rect: IntRect(x: 40, y: 20, width: 70, height: 60), canvas: size)
        let spacing = try LayerAlignment.offsets(for: .spacing(.horizontal), reference: .selection, in: doc)
        #expect(spacing == [ids[0]: IntPoint(x: 30, y: 0), ids[1]: IntPoint(x: 37, y: 0),
                            ids[2]: IntPoint(x: 28, y: 0)])
        let anchors = try LayerAlignment.offsets(for: .distribute(.horizontalCenter), reference: .selection, in: doc)
        #expect(anchors == [ids[0]: IntPoint(x: 30, y: 0), ids[1]: IntPoint(x: 38, y: 0),
                            ids[2]: IntPoint(x: 28, y: 0)])
    }

    @Test func artboardReferenceRequiresACommonContainingBoard() throws {
        let a = pixels(IntRect(x: 30, y: 25, width: 4, height: 3))
        let b = pixels(IntRect(x: 18, y: 46, width: 6, height: 3))
        let board = Layer.artboard("Board", Artboard(rect: IntRect(x: 12, y: 18, width: 30, height: 50)),
                                   children: [.group("Nested", children: [a]), b])
        let c = pixels(IntRect(x: 80, y: 36, width: 3, height: 3))
        var doc = document([board, c], selecting: [a.id, b.id])
        #expect(try LayerAlignment.offsets(for: .align(.left), reference: .canvas, in: doc)
                == [a.id: IntPoint(x: -18, y: 0), b.id: IntPoint(x: -6, y: 0)])
        doc.selectedLayerIDs.insert(c.id)
        #expect(try LayerAlignment.offsets(for: .align(.left), reference: .canvas, in: doc)
                == [a.id: IntPoint(x: -30, y: 0), b.id: IntPoint(x: -18, y: 0), c.id: IntPoint(x: -80, y: 0)])
    }

    @Test func groupUnionSkipsEmptyLayersAndDeduplicatesSelectedChildren() throws {
        let empty = Layer.pixels("Empty", at: IntPoint(x: -70, y: -30))
        let a = pixels(IntRect(x: 10, y: 5, width: 4, height: 5))
        let b = pixels(IntRect(x: 45, y: 19, width: 4, height: 5))
        let group = Layer.group("Group", children: [empty, a, b])
        let c = pixels(IntRect(x: 70, y: 20, width: 6, height: 8))
        var doc = document([group, c], selecting: [group.id, a.id, empty.id, c.id])
        let offsets = try LayerAlignment.offsets(for: .align(.right), reference: .selection, in: doc)
        #expect(offsets == [group.id: IntPoint(x: 27, y: 0)])
        #expect(LayerAlignment.Availability(in: doc).reason(for: .spacing(.horizontal), reference: .selection) != nil)
        try LayerAlignment.apply(.align(.right), reference: .selection, to: &doc)
        #expect(doc.layer(a.id)?.raster?.offset == IntPoint(x: 37, y: 5))
        #expect(doc.layer(b.id)?.raster?.offset == IntPoint(x: 72, y: 19))
        #expect(doc.layer(c.id)?.raster?.offset == c.raster?.offset)
    }

    @Test func positionLockedContentCanAnchorButNeverMoves() throws {
        var guide = pixels(IntRect(x: 7, y: 10, width: 5, height: 10))
        guide.locks = .position
        let b = pixels(IntRect(x: 40, y: 20, width: 7, height: 10))
        let group = Layer.group("Group with locked child", children: [guide])
        let doc = document([group, b])
        let offsets = try LayerAlignment.offsets(for: .align(.left), reference: .selection, in: doc)
        #expect(offsets == [b.id: IntPoint(x: -33, y: 0)])

        var onlyLocked = doc
        onlyLocked.selectedLayerIDs = [group.id]
        let reason = LayerAlignment.Availability(in: onlyLocked).reason(for: .align(.right), reference: .canvas)
        #expect(reason?.contains("locked") == true)
        #expect(throws: (any Error).self) {
            try LayerAlignment.apply(.align(.right), reference: .canvas, to: &onlyLocked)
        }
        #expect(onlyLocked.layer(guide.id)?.raster?.offset == guide.raster?.offset)
    }

    @Test func nativeRasterBoundsUseAlphaAndIgnoreTransparentPadding() throws {
        var padded = Layer.pixels("Padded", at: IntPoint(x: 25, y: 12), format: .rgba16u)
        let visible = IntRect(x: 29, y: 19, width: 1, height: 1)
        let hidden = IntRect(x: 49, y: 21, width: 1, height: 1)
        padded.withPixels { raster in
            let samples: [UInt16] = [128, 256, 512, 1]
            samples.withUnsafeBytes { bytes in
                if let address = bytes.baseAddress { raster.writeExact16Words(in: visible, from: address) }
            }
            let hiddenSamples: [UInt16] = [128, 256, 512, 0]
            hiddenSamples.withUnsafeBytes { bytes in
                if let address = bytes.baseAddress {
                    raster.writeExact16Words(in: hidden, from: address)
                }
            }
        }
        let doc = document([padded])
        let offsets = try LayerAlignment.offsets(for: .align(.right), reference: .canvas, in: doc)
        #expect(offsets == [padded.id: IntPoint(x: 90, y: 0)])
    }
}
