import ChromaCore
import Testing

@Suite struct PixelStoragePipelineTests {
    @Test func workingBufferByteConversionPreservesReferenceRounding() {
        let alphas: [Float16] = [0, .leastNonzeroMagnitude, 0.001, 0.123, 0.5, 0.991, 1]
        var pixels: [SIMD4<Float16>] = [SIMD4(-0.25, 0.5, 1.25, 0)]
        for alpha in alphas {
            for level in 0..<256 {
                let red = Float16(Float(level) / 255) * alpha
                pixels.append(SIMD4(red, alpha - red, 0.5 * alpha, alpha))
            }
        }
        let buffer = PixelBuffer(width: pixels.count, height: 1, data: pixels.flatMap { [$0.x, $0.y, $0.z, $0.w] })
        for straight in [true, false] {
            let expected = pixels.flatMap { pixel in
                let alpha = Float(pixel.w)
                let scale = straight && alpha > 0 ? 1 / alpha : 1
                return [Float(pixel.x) * scale, Float(pixel.y) * scale, Float(pixel.z) * scale, alpha]
                    .map { UInt8(clamp($0, 0, 1) * 255 + 0.5) }
            }
            #expect(buffer.rgba8(straight: straight) == expected)
        }
        #expect(PixelBuffer(size: .zero).rgba8().isEmpty)
    }

    @Test func straightAlphaRoundTripsForEveryByteLevel() {
        let pixels = (0..<256).flatMap { alpha in
            (0..<256).map { level in
                UInt32(level) | (UInt32(255 - level) << 8) | (UInt32(alpha) << 24)
            }
        }
        var working = [Float16](repeating: 0, count: pixels.count * 4)
        pixels.withUnsafeBytes { src in
            working.withUnsafeMutableBufferPointer { dst in
                PixelConversion.toFloat16(src.baseAddress!, format: .rgba8, dst.baseAddress!, count: pixels.count)
            }
        }
        var encoded = [UInt32](repeating: 0, count: pixels.count)
        working.withUnsafeBufferPointer { src in
            encoded.withUnsafeMutableBytes { dst in
                PixelConversion.fromFloat16(src.baseAddress!, dst.baseAddress!, format: .rgba8, count: pixels.count)
            }
        }
        #expect(encoded.prefix(256).allSatisfy { $0 == 0 })
        #expect(encoded.dropFirst(256).elementsEqual(pixels.dropFirst(256)))
    }

    @Test func tinyAlphaClearsAllChannelsAndOddUnalignedSlicesWork() {
        let working: [Float16] = [0, 0.001, 0.001, 0.001, 0.001, 0.5, 0, 0.25, 0.5, 0, 0.4, 0.2, 0.6]
        var encoded = [UInt8](repeating: 222, count: 14)
        working.withUnsafeBufferPointer { src in
            encoded.withUnsafeMutableBytes { dst in
                PixelConversion.fromFloat16(src.baseAddress! + 1, dst.baseAddress! + 1, format: .rgba8, count: 3)
            }
        }
        #expect(encoded[0] == 222 && encoded[13] == 222)
        #expect(encoded[1...4].allSatisfy { $0 == 0 })
        #expect(encoded[5...8].elementsEqual([255, 0, 128, 128]))
        var read = [Float16](repeating: 17, count: 14)
        encoded.withUnsafeBytes { src in
            read.withUnsafeMutableBufferPointer { dst in
                PixelConversion.toFloat16(src.baseAddress! + 1, format: .rgba8, dst.baseAddress! + 1, count: 3)
            }
        }
        #expect(read[0] == 17 && read[13] == 17)
        #expect(read[1...4].allSatisfy { $0 == 0 })
        #expect(read[5] == read[8] && read[6] == 0)
    }

    @Test(arguments: PixelFormat.allCases)
    func parallelReadAndWriteKeepNegativeOffsetsAndSnapshots(_ format: PixelFormat) throws {
        let origin = IntPoint(x: -259, y: -133)
        let size = IntSize(width: 513, height: 517)
        var input = PixelBuffer(size: size)
        for y in stride(from: 0, to: size.height, by: 17) {
            for x in stride(from: 0, to: size.width, by: 19) {
                input.setPixel(x, y, SIMD4(1, 0, 1, 1))
            }
        }
        var surface = TiledSurface(buffer: input, origin: origin, format: format)
        let saved = surface
        let rect = IntRect(origin: origin, size: size)
        #expect(saved.read(rect) == input)
        #expect(saved.tiles.values.allSatisfy { $0.format == format })
        let initialRevision = surface.maxVersion
        let after = PixelBuffer(width: size.width, height: size.height, fill: .black)
        surface.write(after, at: origin)
        #expect(surface.read(rect) == after)
        #expect(surface.maxVersion > initialRevision)
        #expect(saved.read(rect) == input)
        #expect(surface.pixel(at: IntPoint(x: origin.x - 1, y: origin.y)) == .zero)
    }

    @Test func modeConversionVisitsHiddenVectorAndNestedRastersAndPreservesUndo() throws {
        let size = IntSize(width: 12, height: 12)
        let offset = IntPoint(x: -11, y: 8)
        let buffer = PixelBuffer(width: 18, height: 28, fill: RGBA(r: 0.64, g: 0.3, b: 0.2, a: 0.31))
        let raster = RasterContent(buffer: buffer, at: offset, format: .rgba16f)
        var text = Layer(name: "Hidden Type", content: .text(TextContent(string: "Sample"), rendered: raster))
        text.isVisible = false
        text.mask = LayerMask(size: size, fill: 117)
        let shape = Layer(name: "Shape", content: .shape(ShapeContent(kind: .ellipse, rect: .zero), rendered: raster))
        let group = Layer.group("Group", children: [text, Layer.group("Nested", children: [shape])])
        var doc = Document(size: size, pixelFormat: .rgba16f, layers: [group])
        doc.selection = Selection(rect: IntRect(x: 2, y: 2, width: 3, height: 4), canvas: size)
        let original = doc
        var history = History(initial: original)
        doc.convertPixelFormat(to: .rgba8)
        #expect(doc.pixelFormat == .rgba8)
        #expect(doc.layer(text.id)?.isVisible == false)
        #expect(doc.layer(text.id)?.mask?.buffer == text.mask?.buffer)
        #expect(doc.selection?.mask == original.selection?.mask)
        #expect(doc.activeLayerID == original.activeLayerID)
        for id in [text.id, shape.id] {
            let converted = try #require(doc.layer(id)?.raster)
            #expect(converted.offset == offset)
            #expect(converted.surface.format == .rgba8)
            #expect(converted.surface.storageBytes * 2 == raster.surface.storageBytes)
        }
        history.record("Convert Mode", doc)
        doc.convertPixelFormat(to: .rgba16f)
        #expect(doc.pixelFormat == .rgba16f)
        let restored = try #require(doc.layer(text.id)?.raster)
        let expected = RGBA(premultiplied: raster.pixel(atDocument: offset))
        let actual = RGBA(premultiplied: restored.pixel(atDocument: offset))
        #expect(abs(expected.a - actual.a) < 1 / 255)
        #expect(abs(expected.r - actual.r) < 1 / 255)
        history.record("Convert Mode", doc)
        #expect(history.undoName == "Convert Mode")
        #expect(history.undo()?.layer(text.id)?.raster?.surface.format == .rgba8)
        #expect(history.undo()?.layer(text.id)?.raster?.surface.format == .rgba16f)
        #expect(history.redo()?.pixelFormat == .rgba8)
    }
}
