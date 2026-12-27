import ChromaCore
import ChromaRender
@testable import ChromaTestSupport
@testable import ChromaUI
import Testing

@MainActor @Suite struct MaskFilterWorkflowTests {
    private let size = IntSize(width: 15, height: 13)

    @Test func adjustmentSourceScalesLargeMaskHistogramWithoutLosingTheCanvasCount() async throws {
        let canvas = IntSize(width: 131_072, height: 65_536)
        var layer = Layer(name: "Masked layer", content: .solidColor(.white))
        var mask = LayerMask(size: IntSize(width: 4, height: 1), fill: 0)
        mask.defaultValue = 255
        layer.mask = mask
        let app = AppModel()
        let session = EditorSession(document: Document(size: canvas, layers: [layer]), name: "Mask", app: app)
        session.paintTarget = .mask
        let source = AdjustmentSource(.activeLayer)
        defer { source.stop() }
        source.refresh(session)
        try #require(await eventually { source.histogram != nil || source.problem != nil })
        let histogram = try #require(source.histogram)
        #expect(histogram.pixelCount == canvas.area)
        #expect(histogram.luminosity[255] == UInt32.max)
        #expect(histogram.luminosity[0] == 2)
        #expect(histogram.red == histogram.luminosity && histogram.green == histogram.red && histogram.blue == histogram.red)
    }

    @Test func filterAndLastFilterFollowTheSelectedTarget() throws {
        let session = makeSession()
        let original = try #require(session.document.activeLayer?.mask)
        let pixels = session.document.activeLayer?.raster?.surface.storageRevision
        let count = session.history.entries.count
        session.runFilter(.solarize)
        let filtered = try #require(session.document.activeLayer?.mask)
        #expect(filtered.code(atDocument: original.origin) != original.code(atDocument: original.origin))
        #expect(session.document.activeLayer?.raster?.surface.storageRevision == pixels)
        #expect(session.history.entries.count == count + 1)
        #expect(session.history.current.name == "Solarize")
        session.undo()
        #expect(session.document.activeLayer?.mask?.revision == original.revision)
        session.redo()
        #expect(session.document.activeLayer?.mask?.revision == filtered.revision)
        session.paintTarget = .pixels
        session.applyLastFilter()
        #expect(session.document.activeLayer?.mask?.revision == filtered.revision)
        #expect(session.document.activeLayer?.raster?.surface.storageRevision != pixels)
        session.paintTarget = .mask
        session.applyLastFilter()
        #expect(session.document.activeLayer?.mask?.revision == filtered.revision)
    }

    @Test func adjustmentInvertsTheSelectedMask() throws {
        let session = makeSession()
        let original = try #require(session.document.activeLayer?.mask)
        let pixels = session.document.activeLayer?.raster?.surface.storageRevision
        session.runAdjustment(.invert)
        #expect(session.document.activeLayer?.mask?.code(atDocument: original.origin) == 65535 - original.code(atDocument: original.origin))
        #expect(session.document.activeLayer?.raster?.surface.storageRevision == pixels)
        #expect(session.history.current.name == "Invert")
    }

    nonisolated private static let grayFilters = FilterKind.allCases.filter { $0 != .colorHalftone }

    @Test(arguments: grayFilters, [false, true])
    func filterMatchesGrayRaster(kind: FilterKind, word: Bool) throws {
        let filter: Filter = kind == .offset ? .offset(dx: 4, dy: -2, wrap: true) : kind.defaultValue()
        for outside: UInt8 in [0, 255] {
            for selection: UInt8? in [nil, 255, 127] {
                let session = makeSession(word: word, outside: outside, selection: selection)
                let original = try #require(session.document.activeLayer?.mask)
                let pixels = session.document.activeLayer?.raster?.surface.storageRevision
                var expected = grayRaster(original)
                try session.filterEngine.apply(filter, to: &expected, canvas: size, selection: session.document.selection, mode: .grayscale)
                session.applyFilter(filter)
                let result = try #require(session.document.activeLayer?.mask)
                #expect(session.statusMessage == nil)
                #expect(session.document.activeLayer?.raster?.surface.storageRevision == pixels)
                #expect(result.identity == original.identity && result.is16Bit == word)
                #expect(result.defaultValue == outside)
                assertMatches(result, expected, message: "\(kind), outside \(outside), selection \(String(describing: selection))")
            }
        }
    }

    @Test(arguments: [AdjustmentKind.brightnessContrast, .levels, .curves, .exposure, .invert, .posterize, .threshold], [false, true])
    func adjustmentMatchesGrayRaster(kind: AdjustmentKind, word: Bool) throws {
        let adjustment: Adjustment = switch kind {
        case .brightnessContrast: .brightnessContrast(.init(brightness: 33, contrast: 22))
        case .levels: {
            var params = LevelsParams()
            params.rgb.inputBlack = 0.07
            params.rgb.outputWhite = 0.86
            return .levels(params)
        }()
        case .curves: {
            var params = CurvesParams()
            params.rgb = [.init(0, 0), .init(0.53, 0.7), .init(1, 1)]
            return .curves(params)
        }()
        case .exposure: {
            var params = ExposureParams()
            params.exposure = 0.5
            params.offset = -0.02
            params.gamma = 1.25
            return .exposure(params)
        }()
        default: kind.defaultValue
        }
        let session = makeSession(word: word, outside: 0, selection: 127)
        let original = try #require(session.document.activeLayer?.mask)
        var expected = grayRaster(original)
        try session.filterEngine.applyAdjustment(adjustment.resolved(for: .genericGray()), to: &expected, canvas: size,
                                                 selection: session.document.selection, mode: .grayscale)
        session.applyAdjustment(adjustment)
        let result = try #require(session.document.activeLayer?.mask)
        assertMatches(result, expected, message: "\(kind)")
    }

    @Test(arguments: [LayerKind.adjustment, .text, .shape, .solidColor, .group])
    func maskOnEachLayerKind(kind: LayerKind) throws {
        let session = makeSession(kind: kind)
        let original = try #require(session.document.activeLayer?.mask)
        session.runFilter(.gaussianBlur)
        #expect(session.activeDialog == .filter(.gaussianBlur))
        session.activeDialog = nil
        session.runAdjustment(.levels)
        #expect(session.activeDialog == .adjustment(.levels))
        session.activeDialog = nil
        session.applyFilter(.gaussianBlur(radius: 2))
        let blurred = try #require(session.document.activeLayer?.mask)
        #expect(blurred.revision != original.revision && session.history.current.name == "Gaussian Blur")
        session.runAdjustment(.invert)
        #expect(session.document.activeLayer?.kind == kind)
        #expect(session.document.activeLayer?.mask?.code(atDocument: original.origin) == 65535 - blurred.code(atDocument: original.origin))
    }

    @Test(arguments: [CMYKFormat.cmyk8, .cmyk16], [false, true])
    func editsMaskCoveringNativeInks(format: CMYKFormat, group: Bool) throws {
        let session = try inkSession(format, group: group)
        let original = try #require(session.document.activeLayer?.mask)
        let inkLayer = try #require(session.document.allLayers.first { $0.inkRaster != nil }).id
        let ink = session.document.layer(inkLayer)?.inkRaster?.sample(at: original.origin)
        session.runFilter(.gaussianBlur)
        #expect(session.activeDialog == .filter(.gaussianBlur))
        session.activeDialog = nil
        session.runAdjustment(.posterize)
        #expect(session.activeDialog == .adjustment(.posterize))
        session.activeDialog = nil
        session.applyFilter(.gaussianBlur(radius: 2))
        let blurred = try #require(session.document.activeLayer?.mask)
        #expect(blurred.revision != original.revision)
        session.runAdjustment(.invert)
        #expect(session.document.activeLayer?.mask?.code(atDocument: original.origin) == 65535 - blurred.code(atDocument: original.origin))
        #expect(session.document.layer(inkLayer)?.inkRaster?.sample(at: original.origin) == ink)
        #expect(session.history.entries.map(\.name) == ["Open", "Gaussian Blur", "Invert"])
    }

    @Test(arguments: [true, false])
    func lockedAndHiddenMasksRefuseCommands(locked: Bool) throws {
        let session = makeSession(locks: locked ? .pixels : [], visible: locked)
        let before = try #require(session.document.activeLayer?.mask)
        let reason = locked ? "“Masked layer” is locked." : "The layer is hidden."
        #expect(session.filterReason(.gaussianBlur, observed: true) == reason)
        #expect(session.adjustmentReason(.invert, observed: true) == reason)
        session.runFilter(.gaussianBlur)
        #expect(session.activeDialog == nil && session.statusMessage == reason)
        session.statusMessage = nil
        session.applyFilter(.sharpen)
        #expect(session.statusMessage == reason)
        session.statusMessage = nil
        session.runAdjustment(.invert)
        #expect(session.statusMessage == reason)
        #expect(session.history.entries.count == 1)
        #expect(session.document.activeLayer?.mask?.revision == before.revision)
    }

    @Test func colorCommandsRefuseMasksAtEveryBoundary() throws {
        let session = makeSession()
        let original = try #require(session.document.activeLayer?.mask)
        var mask = original
        let reason = "This command requires color pixels."
        func refuses(_ action: () -> Void) {
            session.statusMessage = nil
            action()
            #expect(session.activeDialog == nil)
            #expect(session.statusMessage == reason)
        }
        func engineRefuses(_ action: () throws -> Void) {
            do { try action(); Issue.record("The mask engine accepted a color command.") }
            catch { #expect(String(describing: error) == reason) }
        }
        let filter = Filter.colorHalftone(maxRadius: 8)
        #expect(session.filterReason(filter.kind, observed: true) == reason)
        refuses { session.runFilter(filter.kind) }
        refuses { session.activeDialog = .filter(filter.kind) }
        refuses { session.applyFilter(filter) }
        engineRefuses { try session.filterEngine.apply(filter, to: &mask, canvas: size, selection: nil) }
        session.recordLastFilter(filter)
        refuses { session.applyLastFilter() }
        let refused: [AdjustmentKind] = [.vibrance, .hueSaturation, .colorBalance, .blackAndWhite, .photoFilter,
                                         .channelMixer, .selectiveColor, .gradientMap, .desaturate]
        for kind in refused {
            #expect(session.adjustmentReason(kind, observed: true) == reason)
            refuses { session.runAdjustment(kind) }
            refuses { session.activeDialog = .adjustment(kind) }
            refuses { session.applyAdjustment(kind.defaultValue) }
            engineRefuses { try session.filterEngine.applyAdjustment(kind.defaultValue, to: &mask, canvas: size, selection: nil) }
        }
        #expect(session.history.entries.count == 1)
        #expect(session.document.activeLayer?.mask?.revision == original.revision)
        #expect(mask.revision == original.revision)
    }

    @Test(arguments: [false, true], [UInt8(0), 255])
    func unwrappedOffsetFillsWithTheOutsideValue(word: Bool, outside: UInt8) throws {
        let session = makeSession(word: word, outside: outside)
        let mask = try #require(session.document.activeLayer?.mask)
        session.applyFilter(.offset(dx: 2, dy: -1, wrap: false))
        let shifted = try #require(session.document.activeLayer?.mask)
        let step = word ? 1 : 257
        for y in 0..<size.height {
            for x in 0..<size.width {
                let result = shifted.code(atDocument: IntPoint(x: x, y: y))
                let expected = mask.code(atDocument: IntPoint(x: x - 2, y: y + 1))
                #expect(abs(Int(result) - Int(expected)) <= step)
            }
        }
    }

    @Test(arguments: [false, true], [UInt8(0), 255])
    func featheredOffsetBlendsWithOutsideCoverage(word: Bool, outside: UInt8) throws {
        let session = makeSession(word: word, outside: outside, selection: 127)
        let mask = try #require(session.document.activeLayer?.mask)
        session.applyFilter(.offset(dx: 6, dy: 0, wrap: false))
        let shifted = try #require(session.document.activeLayer?.mask)
        let p = mask.origin
        let old = Float(mask.code(atDocument: p))
        let expected = old + (Float(outside) * 257 - old) * (127.0 / 255)
        let step: Float = word ? 1 : 257
        #expect(abs(Float(shifted.code(atDocument: p)) - expected) <= step)
    }

    @Test(arguments: [false, true])
    func visibleAndOffCanvasCoverageUseTheSameDomain(word: Bool) throws {
        let session = makeSession(word: word, origin: IntPoint(x: -3, y: 2))
        let mask = try #require(session.document.activeLayer?.mask)
        session.runAdjustment(.invert)
        let adjusted = try #require(session.document.activeLayer?.mask)
        #expect(adjusted.code(atDocument: mask.origin) == 65535 - mask.code(atDocument: mask.origin))
        #expect(adjusted.code(atDocument: IntPoint(x: 14, y: 0)) == 0)
        #expect(adjusted.origin.x == -3 && adjusted.size.width == 18)
    }

    @Test(arguments: [(ColorMode.rgb, PixelFormat.rgba8), (.rgb, .rgba16u), (.rgb, .rgba32f),
                      (.grayscale, .rgba8), (.grayscale, .rgba16u), (.lab, .rgba16u)])
    func switchingThumbnailKeepsRasterCommandsInTheirNativeFormat(mode: ColorMode, format: PixelFormat) throws {
        let session = makeSession(word: format == .rgba16u, mode: mode, pixelFormat: format)
        let original = try #require(session.document.activeLayer?.raster)
        let mask = try #require(session.document.activeLayer?.mask)
        let coord = TileCoord(x: 0, y: 0)
        session.paintTarget = .pixels
        session.runFilter(.solarize)
        let filtered = try #require(session.document.activeLayer?.raster)
        #expect(filtered.surface.format == original.surface.format)
        #expect(filtered.pixel(atDocument: mask.origin) == SIMD4<Float>(0, 0, 0, 1))
        session.runAdjustment(.invert)
        let result = try #require(session.document.activeLayer?.raster)
        #expect(result.surface.tiles[coord]?.withUnsafeBytes { Array($0) } ==
                original.surface.tiles[coord]?.withUnsafeBytes { Array($0) })
        #expect(session.document.activeLayer?.mask?.revision == mask.revision)
    }

    @Test func wordMaskGaussianAgreesAcrossBandAndStoredMaskEdges() throws {
        let canvas = IntSize(width: 39, height: 545)
        var mask = LayerMask(size: IntSize(width: 31, height: 16), fill: 0, origin: IntPoint(x: 2, y: 503))
        mask.promoteTo16Bit()
        for i in 0..<mask.size.width * mask.size.height { mask.wordBuffer?.data[i] = UInt16((15009 + i * 347) % 65536) }
        var gray = RasterContent(format: .rgba16u)
        gray.editExact16(in: IntRect(size: canvas)) { p, _ in
            let v = mask.code(atDocument: p)
            return SIMD4(v, v, v, .max)
        }
        let engine = FilterEngine()
        let filter = Filter.gaussianBlur(radius: 14)
        try engine.apply(filter, to: &gray, canvas: canvas, selection: nil, mode: .grayscale)
        #expect(try engine.apply(filter, to: &mask, canvas: canvas, selection: nil))
        var maxError = 0
        for y in 496..<528 {
            for x in 0..<canvas.width {
                let p = IntPoint(x: x, y: y)
                let expected = try #require(gray.exact16Pixel(at: p)).x
                maxError = max(maxError, abs(Int(mask.code(atDocument: p)) - Int(expected)))
            }
        }
        #expect(maxError <= 1)
    }

    @Test(arguments: [false, true])
    func noOpKeepsMaskStorageAndHistory(word: Bool) throws {
        let session = makeSession(word: word)
        let before = try #require(session.document.activeLayer?.mask)
        session.applyFilter(.boxBlur(radius: 0))
        session.applyAdjustment(.levels(.init()))
        let after = try #require(session.document.activeLayer?.mask)
        #expect(after.revision == before.revision && after.origin == before.origin && after.size == before.size)
        #expect(session.history.entries.count == 1)
        if let words = before.wordBuffer, let result = after.wordBuffer {
            words.data.withUnsafeBufferPointer { a in
                result.data.withUnsafeBufferPointer { b in #expect(a.baseAddress == b.baseAddress) }
            }
        } else {
            before.buffer.data.withUnsafeBufferPointer { a in
                after.buffer.data.withUnsafeBufferPointer { b in #expect(a.baseAddress == b.baseAddress) }
            }
        }
    }

    private func grayRaster(_ mask: LayerMask) -> RasterContent {
        if mask.is16Bit {
            var raster = RasterContent(format: .rgba16u)
            raster.editExact16(in: IntRect(size: size)) { p, _ in
                let code = mask.code(atDocument: p)
                return SIMD4(code, code, code, .max)
            }
            return raster
        }
        var gray = PixelBuffer(size: size)
        for y in 0..<size.height {
            for x in 0..<size.width {
                let v = mask.coverage(atDocument: IntPoint(x: x, y: y))
                gray.setPixel(x, y, SIMD4(v, v, v, 1))
            }
        }
        return RasterContent(buffer: gray, format: .rgba8)
    }

    private func assertMatches(_ mask: LayerMask, _ raster: RasterContent, message: String) {
        var maxError = 0
        for y in 0..<size.height {
            for x in 0..<size.width {
                let p = IntPoint(x: x, y: y)
                let expected: UInt16
                if let words = raster.exact16Pixel(at: p) { expected = words.x }
                else { expected = UInt16((RGBA(premultiplied: raster.pixel(atDocument: p)).luma * 255).rounded()) * 257 }
                maxError = max(maxError, abs(Int(mask.code(atDocument: p)) - Int(expected)))
            }
        }
        #expect(maxError <= (mask.is16Bit ? 1 : 257), "\(message): max error \(maxError)")
    }

    func inkSession(_ format: CMYKFormat, group: Bool = false) throws -> EditorSession {
        let source = makeSession(word: format == .cmyk16)
        let mask = try #require(source.document.activeLayer?.mask)
        var document = Document(size: size, inkFormat: format, profile: try .generic())
        if group {
            var layer = Layer.group("Ink group")
            layer.withChildren { $0 = document.layers }
            layer.mask = mask
            document.layers = [layer]
            document.setActiveLayer(layer.id)
        } else {
            let id = try #require(document.activeLayerID)
            document.updateLayer(id) { $0.mask = mask }
        }
        let session = EditorSession(document: document, name: "Ink mask", app: source.app)
        session.paintTarget = .mask
        return session
    }

    func makeSession(word: Bool = true, kind: LayerKind = .pixels, outside: UInt8 = 255,
                             selection: UInt8? = nil, locks: LayerLocks = [], visible: Bool = true,
                             mode: ColorMode = .rgb, pixelFormat: PixelFormat? = nil,
                             origin: IntPoint = IntPoint(x: 3, y: 2)) -> EditorSession {
        let format: PixelFormat = pixelFormat ?? (word ? .rgba16u : .rgba8)
        let raster = RasterContent(buffer: PixelBuffer(width: size.width, height: size.height, fill: .white), format: format)
        let content: LayerContent = switch kind {
        case .adjustment: .adjustment(.invert)
        case .text: .text(.init(string: "Mask"), rendered: raster)
        case .shape: .shape(.init(kind: .rectangle(cornerRadius: 0), rect: .zero), rendered: raster)
        case .solidColor: .solidColor(.white)
        case .group: .group(GroupContent(children: [Layer(name: "Child", content: .pixels(raster))]))
        default: .pixels(raster)
        }
        var layer = Layer(name: "Masked layer", content: content)
        layer.locks = locks
        layer.isVisible = visible
        var mask = LayerMask(size: IntSize(width: 8, height: 7), fill: outside, origin: origin)
        for i in mask.buffer.data.indices { mask.buffer.data[i] = UInt8((178 + i * 59) % 256) }
        if word {
            mask.promoteTo16Bit()
            for i in 0..<mask.size.width * mask.size.height { mask.wordBuffer?.data[i] = UInt16((56312 + i * 7051) % 65536) }
        }
        layer.mask = mask
        var document = Document(size: size, pixelFormat: format, layers: [layer])
        document.colorMode = mode
        if let selection {
            var plane = GrayBuffer(size: size)
            for y in 1..<9 { for x in 1..<7 { plane[x, y] = x == 1 ? 255 : selection } }
            document.selection = Selection(mask: plane)
        }
        let app = AppModel()
        app.profileLibrary = ProfileLibrary(settings: ColorSettings(defaults: TestDefaults.make("mask-filter")), files: [])
        let session = EditorSession(document: document, name: "Mask filter", app: app)
        session.paintTarget = .mask
        return session
    }
}
