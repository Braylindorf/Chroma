import ChromaCore
import Foundation

extension DocumentIO {
    fileprivate static let pixelGroupLimit = 125
    fileprivate static let groupDepthRecovery = "This layer tree is too deep for a Chroma document. "
        + "Reduce it to \(pixelGroupLimit) nested groups or save a PSB copy."

    /// Only promise a native alternative in the PSD warning when a populated pixel layer fits.
    package static func fitsNativeGroupDepth(_ document: Document) -> Bool {
        nativeGroupDepthReason(document, reservingPixels: true) == nil
    }

    /// Each group consumes four of the encoder's 512 containers. At depth 126 a tile
    /// coordinate no longer fits, but compact leaves and a final empty group still do.
    package static func nativeGroupDepthReason(_ document: Document, reservingPixels: Bool = false) -> String? {
        for (layer, depth) in document.layerTree where depth >= pixelGroupLimit {
            if depth >= pixelGroupLimit + 2 || (reservingPixels && layer.isGroup) {
                return groupDepthRecovery
            }
            if case .shape(let shape, _) = layer.content, shape.kind.isCubicPath {
                return "To save “\(layer.name)” as an editable shape in a Chroma document, reduce its nesting to \(pixelGroupLimit - 1) groups."
            }
            if depth > pixelGroupLimit,
               layer.raster?.surface.tiles.isEmpty == false || layer.inkRaster?.tiles.isEmpty == false {
                return groupDepthRecovery
            }
        }
        return nil
    }
}

/// CHROMA v1. Big-endian header, ordered payloads, a UTF-8 JSON manifest, then a
/// 24-byte-per-entry directory. In v1.2 the low byte of the directory flags is
/// the codec and the next byte tags the tile format (0 for masks and preview).
/// v1.3 adds mode and depth, v1.4 native inks, v1.5 an exact RGB working profile,
/// v1.6 an exact grayscale working profile, v1.7 straight UInt16 rasters, v1.8 word masks,
/// and v1.9 a manifest feature declaration.
enum NativeDocument {
    static let magic = Data([0x43, 0x48, 0x52, 0x4f, 0x4d, 0x41, 0x0d, 0x0a])
    private static let headerSize = 36

    fileprivate static let deepMasksFeature = "deep-document-word-masks"
    fileprivate static let cubicShapesFeature = "cubic-shapes"
    fileprivate static let textRunsFeature = "text-runs"
    fileprivate static let vectorMasksFeature = "vector-masks"
    fileprivate static let emptyMaskCoverageFeature = "empty-mask-coverage"
    fileprivate static let effectShapeMasksFeature = "effect-shape-masks"
    fileprivate static let maskEffectClippingFeature = "mask-effect-clipping"
    fileprivate static let maskAdjustmentsFeature = "mask-adjustments"
    fileprivate static let featherCanvasFeature = "mask-feather-edges"
    fileprivate static let patternFillsFeature = "pattern-fills"
    fileprivate static let patternOverlaysFeature = "pattern-overlays"
    fileprivate static let coverageFeature = "layer-effect-drawing"
    fileprivate static let gradientInterpolationFeature = "gradient-interpolation"
    fileprivate static let gradientFillsFeature = "gradient-fills"
    fileprivate static let pathOperationsFeature = "path-operations"
    fileprivate static let textCapsScaleSpacingFeature = "text-caps-scale-spacing"
    /// Declares that Fill isn't opacity on the layers where `Layer.fillIsNotOpacity` holds.
    fileprivate static let contentFillFeature = "content-fill"
    fileprivate static let knockoutFeature = "knockout"
    fileprivate static let transparencyShapeFeature = "transparency-shape"
    fileprivate static let blendingGroupsFeature = "blending-groups"
    /// Declares that adjustments use the current formulas except where they store `earlierFormula`.
    fileprivate static let adjustmentFormulasFeature = "adjustment-formulas"

    fileprivate static func requirePathOperations(_ used: Bool, in features: Set<String>) throws {
        if used, !features.contains(pathOperationsFeature) {
            throw IOError.corrupt("Boolean paths require the path-operations feature")
        }
    }

    /// Version 1.9 wraps the existing storage layout in a feature declaration. The base version
    /// keeps ICC, tile and mask checks independent of the list of document features.
    private struct FeatureDeclaration: Decodable {
        let features: [String]
        let baseVersion: Int

        func validate() throws {
            let supported = [NativeDocument.cubicShapesFeature, NativeDocument.textRunsFeature,
                             NativeDocument.vectorMasksFeature, NativeDocument.effectShapeMasksFeature,
                             NativeDocument.emptyMaskCoverageFeature,
                             NativeDocument.gradientFillsFeature,
                             NativeDocument.pathOperationsFeature, NativeDocument.patternFillsFeature,
                             NativeDocument.textCapsScaleSpacingFeature, NativeDocument.patternOverlaysFeature,
                             NativeDocument.maskAdjustmentsFeature, NativeDocument.maskEffectClippingFeature,
                             NativeDocument.featherCanvasFeature,
                             NativeDocument.deepMasksFeature, NativeDocument.gradientInterpolationFeature,
                             NativeDocument.contentFillFeature, NativeDocument.knockoutFeature,
                             NativeDocument.transparencyShapeFeature, NativeDocument.blendingGroupsFeature,
                             NativeDocument.adjustmentFormulasFeature, NativeDocument.coverageFeature]
            if let unknown = features.first(where: { !supported.contains($0) }) {
                throw IOError.unsupportedFormat("Chroma document feature “\(unknown)”")
            }
            guard !features.isEmpty, Set(features).count == features.count, (2...8).contains(baseVersion) else {
                throw IOError.corrupt("invalid Chroma feature declaration")
            }
        }
    }

    static func write(_ document: Document, flattened: PixelBuffer? = nil, workingPreview: PixelBuffer? = nil,
                      to url: URL) throws {
        let prepared = try prepare(document, flattened: flattened, workingPreview: workingPreview)
        try FileIO.atomically(to: url, format: .chroma) { file in
            let header = try prepared.write {
                try file.write(contentsOf: $0)
            }
            try file.seek(toOffset: 0)
            try file.write(contentsOf: header)
        }
    }

    /// Encodes a private clipboard image with the native layout and an empty preview chunk.
    static func encodeClipboardImage(_ document: Document) throws -> Data {
        let prepared = try prepare(document, includePreview: false)
        var data = Data()
        let header = try prepared.write { data.append($0) }
        data.replaceSubrange(0..<headerSize, with: header)
        return data
    }

    /// The canvas sizes a file can have, for writing and reading alike, so that every saved document opens again. The area
    /// is a square of 1,048,576 pixels. Turning a canvas by an angle can grow it past the size limit of the dialogs.
    fileprivate static func holds(_ size: IntSize) -> Bool {
        IntRect(origin: .zero, size: size).fitsTileGrid && size.width <= (1 << 40) / size.height
    }

    private static func prepare(_ document: Document, flattened: PixelBuffer? = nil, workingPreview: PixelBuffer? = nil,
                                includePreview: Bool = true) throws -> PreparedDocument {
        let deep = try LayerTreeStack.needsWorker(document)
        if deep, let reason = DocumentIO.nativeGroupDepthReason(document) {
            throw IOError.writeFailed(reason)
        }
        // The large-stack worker doesn't inherit task-local limits.
        let maskByteLimit = min(GrayBuffer.maximumMaskBytes, FileIO.maximumRasterBytes)
        return try LayerTreeStack.run(ifNeeded: deep) {
            try prepareManifest(document, flattened: flattened, workingPreview: workingPreview,
                                includePreview: includePreview, deep: deep, maskByteLimit: maskByteLimit)
        }
    }

    private static func prepareManifest(_ document: Document, flattened: PixelBuffer?, workingPreview: PixelBuffer?,
                                        includePreview: Bool, deep: Bool, maskByteLimit: Int) throws -> PreparedDocument {
        guard !document.size.isEmpty else { throw IOError.writeFailed("empty document dimensions") }
        guard holds(document.size) else { throw IOError.writeFailed("the canvas is larger than a Chroma document can be") }
        try validateLayerTree(document.layers)
        if document.colorMode == .cmyk { try document.validateInkStack() }
        let exact = document.pixelFormat == .rgba16u || document.containsExact16BitRasters
        if exact { try validateExactStorage(document) }
        var document = document
        if document.bitDepth == .thirtyTwo, document.layerTree.contains(where: { $0.layer.mask?.is16Bit == true }) {
            // A mask edited back to exact byte levels needs no feature declaration.
            func compactMasks(_ layers: inout [Layer]) {
                for i in layers.indices {
                    if let words = layers[i].mask?.wordBuffer, words.data.allSatisfy({ $0.isMultiple(of: 257) }) {
                        layers[i].mask?.narrowTo8Bit()
                    }
                    layers[i].withChildren { compactMasks(&$0) }
                }
            }
            compactMasks(&document.layers)
        }
        let layers = document.allLayers
        if let selection = document.selection, selection.size == document.size, selection.mask.data.count > maskByteLimit {
            throw IOError.writeFailed("The selection is too large for a Chroma document. Choose Select ▸ Deselect and save again.")
        }
        for layer in layers {
            guard let mask = layer.mask, mask.size.area > maskByteLimit / (mask.is16Bit ? 2 : 1) else { continue }
            let kind = mask.is16Bit ? "16-bit mask" : "mask"
            throw IOError.writeFailed("The \(kind) on “\(layer.name)” is too large for a Chroma document. "
                                      + "Remove the mask or reduce the image size and save again.")
        }
        guard layers.allSatisfy({ layer in
            if case .gradientFill(let fill) = layer.content { return fill.isValid }
            return true
        }) else { throw IOError.writeFailed("invalid gradient fill") }
        if layers.contains(where: { $0.kind == .patternFill }) {
            guard layers.allSatisfy({ layer in
                if case .patternFill(let fill) = layer.content { return fill.isValid }
                return true
            }) else { throw IOError.writeFailed("invalid pattern fill") }
        }
        let extended = document.colorMode != .rgb || document.bitDepth != document.pixelFormat.bitDepth
            || document.pixelAspectRatio != .square || document.pixelFormat == .rgba32f || exact
            || layers.contains { $0.raster?.surface.format == .rgba32f }
        let wordMasks = layers.contains { $0.mask?.is16Bit == true }
        let storesGrayICC = document.usesGrayProfile
        // Float Gray export uses the profile origin to choose a tone curve. A legacy name loses that origin.
        let assumedFloatGray = document.colorMode == .grayscale && document.bitDepth == .thirtyTwo
            && document.colorProfile.origin == .assumed
        // The reader expects a working ICC in every 1.5–1.8 file without native inks.
        let storesWorkingICC = !includePreview || storesGrayICC || document.colorMode == .rgb || (exact && document.colorMode == .lab)
            || assumedFloatGray || (document.colorMode == .grayscale && document.colorProfile.intentionallyUntagged)
            || (document.colorMode != .cmyk && (wordMasks || document.colorProfile.legacyName == nil))
        if storesGrayICC { try document.colorProfile.requireGray(.openPreserving, depth: document.bitDepth) }
        else if storesWorkingICC { try document.colorProfile.requireRGB(.openPreserving, depth: document.bitDepth) }
        guard !wordMasks || document.bitDepth == .sixteen || document.bitDepth == .thirtyTwo else {
            throw IOError.writeFailed("Word masks require a 16- or 32-bit document")
        }
        let baseVersion = wordMasks ? 8 : exact ? 7 : storesGrayICC ? 6 : storesWorkingICC ? 5
            : document.colorMode == .cmyk ? 4 : extended ? 3 : 2
        let hasCubicShapes = layers.contains {
            if case .shape(let shape, _) = $0.content { return shape.kind.isCubicPath }
            return false
        }
        let hasTextRuns = layers.contains {
            if case .text(let text, _) = $0.content { return text.hasStoredTextRuns }
            return false
        }
        var features: [String] = []
        if hasCubicShapes { features.append(cubicShapesFeature) }
        if hasTextRuns { features.append(textRunsFeature) }
        if layers.contains(where: {
            if case .text(let text, _) = $0.content { return text.hasCapsScaleOrSpacing }
            return false
        }) { features.append(textCapsScaleSpacingFeature) }
        if layers.contains(where: { $0.vectorMask != nil }) { features.append(vectorMasksFeature) }
        if layers.contains(where: { $0.effectShapeMask != nil }) { features.append(effectShapeMasksFeature) }
        if layers.contains(where: { $0.vectorMask?.hidesAllWhenEmpty == true || $0.effectShapeMask?.hidesAllWhenEmpty == true }) {
            features.append(emptyMaskCoverageFeature)
        }
        if layers.contains(where: {
            ($0.mask?.adjustments ?? .standard) != .standard
                || ($0.vectorMask?.adjustments ?? .standard) != .standard
                || ($0.effectShapeMask?.adjustments ?? .standard) != .standard
        }) { features.append(maskAdjustmentsFeature) }
        if layers.contains(where: { $0.mask?.featherCanvas != nil }) { features.append(featherCanvasFeature) }
        if layers.contains(where: { $0.layerMaskHidesEffects || $0.vectorMaskHidesEffects }) {
            features.append(maskEffectClippingFeature)
        }
        // CMYK layers multiply Opacity by Fill.
        if document.colorMode != .cmyk, layers.contains(where: \.fillIsNotOpacity) { features.append(contentFillFeature) }
        if layers.contains(where: { $0.knockout != .none }) { features.append(knockoutFeature) }
        if layers.contains(where: { !$0.transparencyShapesLayer }) { features.append(transparencyShapeFeature) }
        if layers.contains(where: { !$0.blendsClippedLayersAsGroup || $0.blendsInteriorEffectsAsGroup }) { features.append(blendingGroupsFeature) }
        if layers.contains(where: {
            if case .adjustment(let adjustment) = $0.content { return adjustment.dependsOnFormula && !adjustment.usesEarlierFormula }
            return false
        }) { features.append(adjustmentFormulasFeature) }
        if layers.contains(where: { $0.kind == .gradientFill }) { features.append(gradientFillsFeature) }
        var hasInterpolation = false
        for layer in layers where try layer.requiresGradientInterpolation() { hasInterpolation = true }
        if hasInterpolation { features.append(gradientInterpolationFeature) }
        if layers.contains(where: \.requiresCoverageDrawing) { features.append(coverageFeature) }
        if layers.contains(where: { $0.kind == .patternFill }) { features.append(patternFillsFeature) }
        if layers.contains(where: { $0.style?.patternOverlay != nil }) { features.append(patternOverlaysFeature) }
        let booleanPaths = ((document.workPath.map { [$0] } ?? []) + document.paths).filter(\.usesBooleanGeometry)
        guard booleanPaths.allSatisfy({ CubicOutline(subpaths: $0.subpaths) != nil }) else {
            throw IOError.writeFailed("invalid Boolean document path geometry")
        }
        if !booleanPaths.isEmpty || layers.contains(where: { layer in
                if layer.vectorMask?.path.usesBooleanGeometry == true { return true }
                if layer.effectShapeMask?.path.usesBooleanGeometry == true { return true }
                if case .shape(let shape, _) = layer.content, case .cubicPath(let outline) = shape.kind {
                    return outline.usesBooleanGeometry || shape.initialPathFillBounds != nil
                }
                return false
            }) {
            features.append(pathOperationsFeature)
        }
        if wordMasks && document.bitDepth == .thirtyTwo { features.append(deepMasksFeature) }
        let chunks = NativeChunks.Writer()
        let manifest = try Manifest(document, extended: extended, storesWorkingICC: storesWorkingICC,
                                    features: features.isEmpty ? nil : features, baseVersion: baseVersion, write: chunks)
        try manifest.validatePaths(features: Set(features))
        let version = features.isEmpty ? baseVersion : 9
        let preview = try chunks.preview(includePreview ? NativePreview.png(document, serial: deep, flattened: flattened, workingPreview: workingPreview) : Data())
        if !includePreview {
            try manifest.validateClipboardImage(chunkCount: chunks.count, preview: preview, version: version)
        }
        let encoder = JSONEncoder()
        encoder.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "+Inf", negativeInfinity: "-Inf", nan: "NaN")
        do {
            return PreparedDocument(chunks: chunks, json: try encoder.encode(manifest), version: version, preview: preview)
        } catch EncodingError.invalidValue(_, let context) {
            // Other nested payloads, such as layer effects, can also exhaust the last few containers.
            if deep, document.layerTree.contains(where: { $0.depth >= DocumentIO.pixelGroupLimit }) {
                throw IOError.writeFailed(DocumentIO.groupDepthRecovery)
            }
            // Describing the original error recursively prints the entire associated layer tree.
            throw IOError.writeFailed("Could not encode the Chroma manifest (\(context.debugDescription))")
        }
    }

    private struct PreparedDocument {
        let chunks: NativeChunks.Writer
        let json: Data
        let version: Int
        let preview: Int

        func write(append: (Data) throws -> Void) throws -> Data {
            try append(Data(count: headerSize))
            let (manifestOffset, directory) = try chunks.write(offset: headerSize, append: append)
            try append(json)
            try append(directory)

            var header = magic
            header.appendBE(UInt16(1))
            header.appendBE(UInt16(version))
            header.appendBE(UInt64(manifestOffset))
            header.appendBE(UInt64(json.count))
            header.appendBE(UInt32(chunks.count))
            header.appendBE(UInt32(preview))
            return header
        }
    }

    static func validateExactStorage(_ document: Document) throws {
        guard document.bitDepth == .sixteen, document.pixelFormat.bitDepth == .sixteen,
              document.colorMode == .rgb || document.colorMode == .grayscale || document.colorMode == .lab,
              document.cmykProfile == nil, !document.allLayers.contains(where: { $0.inkRaster != nil }) else {
            throw IOError.corrupt("exact 16-bit tiles require a 16-bit RGB, Grayscale or Lab document")
        }
        guard document.colorMode == .grayscale else {
            try document.colorProfile.requireRGB(.openPreserving, depth: .sixteen)
            return
        }
        try document.colorProfile.requireGray(.openPreserving, depth: .sixteen)
        var seen: Set<ObjectIdentifier> = []
        for layer in document.allLayers {
            guard let surface = layer.raster?.surface, surface.format == .rgba16u else { continue }
            for tile in surface.tiles.values where seen.insert(ObjectIdentifier(tile.storage)).inserted {
                let isGray = tile.withUnsafeBytes { bytes in
                    bytes.bindMemory(to: SIMD4<UInt16>.self).allSatisfy { $0.x == $0.y && $0.x == $0.z }
                }
                guard isGray else { throw IOError.corrupt("unequal gray codes in an exact 16-bit tile") }
            }
        }
    }

    fileprivate static func validateLayerTree(_ layers: [Layer]) throws {
        // Editing and compositing index the entire tree by layer ID, including hidden children.
        var ids = Set<LayerID>()
        func visit(_ layers: [Layer], isRoot: Bool) throws {
            for layer in layers {
                guard ids.insert(layer.id).inserted else { throw IOError.corrupt("duplicate layer ID") }
                if let board = layer.artboard, !isRoot || !board.isValid {
                    throw IOError.corrupt("invalid artboard geometry or placement")
                }
                if let children = layer.children { try visit(children, isRoot: false) }
            }
        }
        try visit(layers, isRoot: true)
    }

    static func read(_ data: Data, clipboardImage: Bool = false) throws -> Document {
        // The group depth is unknown until JSONDecoder has already traversed the tree.
        try LayerTreeStack.run { try decode(data, clipboardImage: clipboardImage) }
    }

    private static func decode(_ data: Data, clipboardImage: Bool) throws -> Document {
        var reader = ByteReader(data)
        guard try reader.bytes(magic.count) == magic else { throw IOError.corrupt("missing Chroma signature") }
        let major = try reader.u16()
        let minor = try reader.u16()
        guard major == 1, minor <= 9 else { throw IOError.unsupportedFormat("Chroma document version \(major).\(minor)") }
        let manifestOffset = try reader.u64()
        let manifestSize = try reader.u64()
        let count = try reader.u32()
        let preview = try reader.u32()
        guard manifestOffset >= headerSize, manifestOffset <= data.count, preview < count else {
            throw IOError.corrupt("invalid Chroma header")
        }
        try reader.skip(manifestOffset - headerSize)
        let json = try reader.bytes(manifestSize)
        let decoder = JSONDecoder()
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(positiveInfinity: "+Inf", negativeInfinity: "-Inf", nan: "NaN")
        let manifest: Manifest
        let declaration: FeatureDeclaration?
        do {
            declaration = minor == 9 ? try decoder.decode(FeatureDeclaration.self, from: json) : nil
            try declaration?.validate()
            manifest = try decoder.decode(Manifest.self, from: json)
        } catch let error as IOError {
            throw error
        } catch DecodingError.dataCorrupted(let context) {
            throw IOError.corrupt("invalid Chroma manifest (\(context.debugDescription))")
        } catch {
            throw IOError.corrupt("invalid Chroma manifest (\(error.localizedDescription))")
        }
        let version = declaration?.baseVersion ?? minor
        let nativeInks = manifest.inkICC != nil
        guard version == 8 || (version == 4) == nativeInks else { throw IOError.corrupt("invalid native ICC version") }
        // A 1.8 Lab manifest can name its system profile instead of carrying the bytes.
        let namesProfile = manifest.workingICC == nil && manifest.colorProfile != nil
        guard version >= 5 && !nativeInks
            ? (manifest.workingICC != nil && manifest.colorProfile == nil) || (version == 8 && manifest.colorMode == .lab && namesProfile)
            : namesProfile else {
            throw IOError.corrupt("invalid working ICC version")
        }
        if clipboardImage {
            try manifest.validateClipboardImage(chunkCount: count, preview: preview, version: minor)
        }
        let chunks = try NativeChunks.Reader(directory: &reader, count: count, preview: preview,
                                             payloads: headerSize..<manifestOffset, version: version,
                                             promotesAdditiveSixteen: manifest.promotesAdditiveSixteen)
        let document = try manifest.document(read: chunks, version: version,
                                             features: Set(declaration?.features ?? []))
        try chunks.finish()
        return document
    }
}

private struct Manifest: Codable {
    let size: IntSize
    let resolution: Double
    let printResolution: PrintResolution?
    let colorProfile: ColorProfile?
    let workingICC: WorkingColorProfile?
    let pixelFormat: PixelFormat?
    let inkICC: Data?
    let inkOrigin: CMYKProfile.Origin?
    let inkIntentionallyUntagged: Bool?
    let prefersExactInkProof: Bool?
    let foregroundInk: CMYKSample?
    let backgroundInk: CMYKSample?
    let colorMode: ColorMode?
    let bitDepth: BitDepth?
    let pixelAspectRatio: PixelAspectRatio?
    let layers: [StoredLayer]
    let selection: StoredGray?
    let activeLayerID: LayerID?
    let selectedLayerIDs: Set<LayerID>
    let guides: [Guide]
    let globalLight: GlobalLight?
    /// Absent when the document has none, so such a manifest matches one written before the field existed.
    let colorSamplers: [ColorSampler]?
    let slices: [Slice]?
    let workPath: VectorPath?
    let paths: [VectorPath]?
    let activePathID: UUID?
    let features: [String]?
    let baseVersion: Int?
    let photoMetadata: NativePhotoMetadata?
    let patterns: [NativePattern]?

    init(_ document: Document, extended: Bool, storesWorkingICC: Bool, features: [String]?, baseVersion: Int,
         write: NativeChunks.Writer) throws {
        self.features = features
        self.baseVersion = features == nil ? nil : baseVersion
        size = document.size
        resolution = document.resolution
        printResolution = document.printResolution
        photoMetadata = document.photoMetadata.map(NativePhotoMetadata.init)
        workingICC = storesWorkingICC ? document.colorProfile : nil
        colorProfile = storesWorkingICC ? nil : document.colorProfile.legacyName ?? .sRGB
        inkICC = document.cmykProfile?.bytes
        inkOrigin = document.cmykProfile?.origin
        inkIntentionallyUntagged = document.cmykProfile?.intentionallyUntagged == true ? true : nil
        prefersExactInkProof = document.colorMode == .cmyk && document.prefersExactInkProof ? true : nil
        foregroundInk = document.foregroundInk
        backgroundInk = document.backgroundInk
        pixelFormat = document.pixelFormat
        colorMode = extended ? document.colorMode : nil
        bitDepth = extended ? document.bitDepth : nil
        pixelAspectRatio = extended ? document.pixelAspectRatio : nil
        layers = try document.layers.map { try StoredLayer($0, write: write) }
        patterns = write.patterns.isEmpty ? nil : write.patterns
        selection = try document.selection.flatMap {
            $0.size == document.size ? try StoredGray($0.mask, write: write) : nil
        }
        activeLayerID = document.activeLayerID
        selectedLayerIDs = document.selectedLayerIDs
        guides = document.guides
        globalLight = document.globalLight
        colorSamplers = document.colorSamplers.isEmpty ? nil : document.colorSamplers
        slices = document.slices.isEmpty ? nil : document.slices
        workPath = document.workPath
        paths = document.paths.isEmpty ? nil : document.paths
        activePathID = document.activePathID.flatMap(document.path)?.id
    }

    private var storedFormat: PixelFormat { pixelFormat ?? .rgba16f }
    private var storedDepth: BitDepth { bitDepth ?? storedFormat.bitDepth }
    fileprivate var promotesAdditiveSixteen: Bool {
        storedDepth == .sixteen && (colorMode == nil || colorMode == .rgb || colorMode == .grayscale)
    }

    /// Restrict private clipboard data to one cropped raster before expanding any tiles.
    func validateClipboardImage(chunkCount: Int, preview: Int, version: Int) throws {
        guard version == 5, colorMode == .rgb || colorMode == .grayscale,
              storedDepth == .thirtyTwo, storedFormat == .rgba32f,
              workingICC?.graySpace == nil, selection == nil, patterns == nil,
              layers.count == 1, let layer = layers.first, case .pixels(let raster) = layer.content,
              layer.isVisible, layer.opacity == 1, layer.fillOpacity == 1, layer.blendMode == .normal, layer.knockout == .none,
              !layer.isClippingMask, layer.mask == nil, layer.vectorMask == nil,
              layer.style == nil, layer.patternOverlay == nil, layer.artboard == nil,
              raster.format == .rgba32f, raster.offset == .zero, raster.declaredExtent == nil else {
            throw IOError.unsupportedFormat("this Float32 clipboard layout")
        }
        guard !size.isEmpty else { throw IOError.corrupt("invalid Float32 clipboard dimensions") }
        // The public representation uses a dense RGBA half-float buffer.
        _ = try FileIO.rasterByteCount(width: size.width, height: size.height, stride: PixelFormat.rgba16f.bytesPerPixel)
        let width = (size.width - 1) / Tile.size
        let height = (size.height - 1) / Tile.size
        let bytesPerTile = Tile.size * Tile.size * PixelFormat.rgba32f.bytesPerPixel
        guard raster.tiles.count <= FileIO.maximumRasterBytes / bytesPerTile,
              chunkCount <= raster.tiles.count + 1, preview == chunkCount - 1,
              raster.tiles.allSatisfy({
                  (0...width).contains($0.coordinate.x) && (0...height).contains($0.coordinate.y)
                      && (0..<preview).contains($0.chunk)
              }), Set(raster.tiles.map(\.chunk)).count == chunkCount - 1 else {
            throw IOError.corrupt("invalid Float32 clipboard tile layout")
        }
    }

    func document(read: NativeChunks.Reader, version: Int, features: Set<String>) throws -> Document {
        guard !size.isEmpty else { throw IOError.corrupt("empty Chroma document dimensions") }
        guard NativeDocument.holds(size) else {
            throw IOError.corrupt("invalid Chroma document dimensions")
        }
        if workPath != nil || paths != nil { try validatePaths(features: features) }
        if patterns != nil {
            guard features.contains(NativeDocument.patternFillsFeature)
                    || features.contains(NativeDocument.patternOverlaysFeature) else {
                throw IOError.corrupt("pattern resources require a pattern feature")
            }
            guard colorMode != .cmyk, inkICC == nil else { throw IOError.unsupportedFormat("Patterns in native CMYK") }
            try read.loadPatterns(patterns ?? [])
        }
        // Fill is plain opacity throughout a CMYK document, so there is nothing to convert in a file that doesn't declare it.
        let known = colorMode == .cmyk ? features.union([NativeDocument.contentFillFeature]) : features
        let restored = try layers.map { try $0.layer(read: read, features: known) }
        try NativeDocument.validateLayerTree(restored)
        guard let profile = workingICC ?? colorProfile.map({ WorkingColorProfile.system($0) }) else {
            throw IOError.corrupt("missing working color profile")
        }
        // The artwork is intact without its print size.
        let resolution = resolution > 0 && resolution <= 1_000_000 ? resolution : 72
        var document = Document(size: size, resolution: resolution, workingProfile: profile,
                                pixelFormat: read.promotesAdditiveSixteen ? .rgba16u : storedFormat,
                                layers: restored, background: nil)
        if printResolution?.primaryPPI == resolution { document.printResolution = printResolution }
        // New documents get a default layer. A saved tree can be intentionally empty.
        document.layers = restored
        document.photoMetadata = photoMetadata?.value
        document.colorMode = colorMode ?? .rgb
        document.bitDepth = storedDepth
        let exact = storedFormat == .rgba16u || read.hasStoredWordRasters
        let storageMatchesDepth = document.colorMode.pixelFormat(for: storedDepth) == storedFormat
            || (storedDepth == .sixteen && storedFormat == .rgba16f)
        guard document.colorMode.supportedDepths.contains(document.bitDepth),
              storageMatchesDepth,
              (version == 7 ? exact : version == 8 || !exact) else {
            throw IOError.corrupt("the color mode, channel depth and storage format do not agree")
        }
        if exact { try NativeDocument.validateExactStorage(document) }
        let wordMasks = read.hasStoredWordMasks
        let deepMasks = wordMasks && document.bitDepth == .thirtyTwo
        guard (version == 8) == wordMasks, !wordMasks || document.bitDepth == .sixteen || deepMasks,
              features.contains(NativeDocument.deepMasksFeature) == deepMasks else {
            throw IOError.corrupt("invalid Chroma word-mask version or document depth")
        }
        if version == 6 || (version >= 7 && document.colorMode == .grayscale && !deepMasks) {
            guard document.colorMode == .grayscale else { throw IOError.corrupt("a grayscale ICC requires Grayscale mode") }
            try profile.requireGray(.openPreserving, depth: document.bitDepth)
        } else {
            if workingICC != nil { try profile.requireRGB(.openPreserving, depth: document.bitDepth) }
            if document.colorMode == .grayscale, document.bitDepth != .thirtyTwo {
                document.colorProfile = try .legacyGray(from: profile)
            }
        }
        if let pixelAspectRatio {
            guard pixelAspectRatio.isValid else { throw IOError.corrupt("invalid pixel aspect ratio") }
            document.pixelAspectRatio = pixelAspectRatio
        }
        if let inkICC {
            document.cmykProfile = try CMYKProfile(bytes: inkICC, origin: inkOrigin ?? .embedded)
            document.cmykProfile?.intentionallyUntagged = inkIntentionallyUntagged ?? false
            document.prefersExactInkProof = prefersExactInkProof == true
            document.foregroundInk = foregroundInk
            document.backgroundInk = backgroundInk
            try document.validateInkStack()
        } else if document.colorMode == .cmyk || document.allLayers.contains(where: { $0.inkRaster != nil }) {
            throw IOError.unsupportedFormat("CMYK data without a native CMYK profile and raster layout")
        }
        if let selection {
            if selection.size == size {
                document.selection = try Selection(mask: selection.buffer(read: read))
            } else {
                try read.discardSelection(legacy: selection.chunk, bands: selection.bands)
            }
        }
        document.activeLayerID = activeLayerID
        document.selectedLayerIDs = selectedLayerIDs
        document.guides = guides
        document.globalLight = globalLight ?? GlobalLight()
        document.colorSamplers = colorSamplers ?? []
        document.slices = slices ?? []
        document.workPath = workPath
        document.paths = paths ?? []
        document.activePathID = activePathID.flatMap { document.path($0)?.id }
        document.validateAnnotations()
        return document
    }

    fileprivate func validatePaths(features: Set<String>) throws {
        var ids: Set<UUID> = []
        func validate(_ path: VectorPath) throws {
            guard ids.insert(path.id).inserted else { throw IOError.corrupt("duplicate document path ID") }
            try NativeDocument.requirePathOperations(path.usesBooleanGeometry, in: features)
            if path.usesBooleanGeometry, CubicOutline(subpaths: path.subpaths) == nil {
                throw IOError.corrupt("invalid Boolean document path geometry")
            }
            for subpath in path.subpaths {
                for anchor in subpath.anchors {
                    guard anchor.point.x.isFinite, anchor.point.y.isFinite,
                          anchor.inHandle.x.isFinite, anchor.inHandle.y.isFinite,
                          anchor.outHandle.x.isFinite, anchor.outHandle.y.isFinite else {
                        throw IOError.corrupt("non-finite document path coordinates")
                    }
                }
            }
        }
        if let workPath { try validate(workPath) }
        for path in paths ?? [] { try validate(path) }
    }
}

private extension Layer {
    var requiresCoverageDrawing: Bool {
        requiresCoverageGeometry
            || (style?.usesCoverageDrawing == true && (drawsEffectsOnComposite() || style?.scalesEffectOpacity == true))
    }

    /// Whether the fill or an effect has another shape with the declaration, however the layer blends.
    var requiresCoverageGeometry: Bool {
        if case .gradientFill(let fill) = content, fill.usesPixelAxis { return true }
        if let overlay = style?.gradientOverlay, overlay.style == .linear, overlay.usesPixelLine == true { return true }
        if case .patternFill(let fill) = content, fill.drawsOnPixelGrid { return true }
        if style?.patternOverlay?.fill.drawsOnPixelGrid == true { return true }
        guard let style, style.usesCoverageDrawing == true else { return false }
        if let overlay = style.gradientOverlay, overlay.style != .linear { return true }
        return style.stroke != nil || style.dropShadow?.size ?? 0 > 0 || style.innerShadow?.size ?? 0 > 0
            || style.outerGlow != nil || style.innerGlow != nil
    }

    func requiresGradientInterpolation() throws -> Bool {
        var required = false
        func check(_ gradient: Gradient?) throws {
            guard let gradient else { return }
            if let value = gradient.smoothness, !(0...1).contains(value) {
                throw IOError.corrupt("invalid gradient smoothness")
            }
            if gradient.smoothness != nil || gradient.interpolation != nil { required = true }
        }
        if case .gradientFill(let fill) = content { try check(fill.gradient) }
        if let style {
            try check(style.gradientOverlay?.gradient)
            try check(style.stroke?.gradient)
            try check(style.innerGlow?.gradient)
            try check(style.outerGlow?.gradient)
        }
        return required
    }
}

private struct StoredLayer: Codable {
    enum Content: Codable {
        case pixels(StoredRaster)
        case inks(StoredInks)
        case text(TextContent, StoredRaster)
        case shape(ShapeContent, StoredRaster)
        case group([StoredLayer], isExpanded: Bool)
        case adjustment(Adjustment)
        case solidColor(RGBA)
        case gradientFill(GradientFill)
        case patternFill(index: Int, placement: PatternFill.Placement)

        init(_ content: LayerContent, write: NativeChunks.Writer) throws {
            switch content {
            case .inks(let raster): self = .inks(try StoredInks(raster, write: write))
            case .pixels(let raster): self = .pixels(try StoredRaster(raster, write: write))
            case .text(let text, let raster):
                try Self.validateText(text)
                self = .text(text, try StoredRaster(raster, write: write))
            case .shape(let shape, let raster):
                try Self.validateCubicShape(shape)
                self = .shape(shape, try StoredRaster(raster, write: write))
            case .group(let group):
                self = .group(try group.children.map { try StoredLayer($0, write: write) }, isExpanded: group.isExpanded)
            case .adjustment(let adjustment): self = .adjustment(adjustment)
            case .solidColor(let color): self = .solidColor(color)
            case .gradientFill(let fill): self = .gradientFill(fill)
            case .patternFill(let fill): self = .patternFill(index: try write.pattern(fill.storage), placement: fill.placement)
            }
        }

        private static func validateText(_ text: TextContent) throws {
            guard text.hasValidStoredTextRuns else { throw IOError.corrupt("invalid text runs") }
            guard text.hasValidStoredSpacing else { throw IOError.corrupt("invalid paragraph spacing") }
        }

        private static func validateCubicShape(_ shape: ShapeContent) throws {
            guard shape.kind.isCubicPath else { return }
            let t = shape.transform
            let r = shape.rect
            if let domain = shape.initialPathFillBounds,
               domain.isEmpty || ![domain.minX, domain.minY, domain.maxX, domain.maxY].allSatisfy({ abs($0) <= 1e9 }) {
                throw IOError.corrupt("invalid initial shape fill bounds")
            }
            guard [t.a, t.b, t.c, t.d, t.tx, t.ty, r.origin.x, r.origin.y, r.width, r.height, shape.strokeWidth]
                .allSatisfy({ abs($0) <= 1e9 }),
                  [shape.fill, shape.stroke].compactMap({ $0 }).allSatisfy({
                      $0.r.isFinite && $0.g.isFinite && $0.b.isFinite && $0.a.isFinite
                  }) else {
                throw IOError.corrupt("invalid cubic shape geometry or style")
            }
        }

        func content(read: NativeChunks.Reader, features: Set<String>) throws -> LayerContent {
            switch self {
            case .inks(let raster): return .inks(try raster.restore(read))
            case .pixels(let raster): return .pixels(try raster.raster(read: read))
            case .text(let text, let raster):
                guard features.contains(NativeDocument.textRunsFeature) || !text.hasStoredTextRuns else {
                    throw IOError.corrupt("character style overrides require the text-runs feature")
                }
                guard features.contains(NativeDocument.textCapsScaleSpacingFeature) || !text.hasCapsScaleOrSpacing else {
                    throw IOError.corrupt("caps, letter scale and paragraph spacing require the text-caps-scale-spacing feature")
                }
                try Self.validateText(text)
                return .text(text, rendered: try raster.raster(read: read))
            case .shape(let shape, let raster):
                guard features.contains(NativeDocument.cubicShapesFeature) || !shape.kind.isCubicPath else {
                    throw IOError.corrupt("cubic shape layers require the cubic-shapes feature")
                }
                if case .cubicPath(let outline) = shape.kind {
                    try NativeDocument.requirePathOperations(outline.usesBooleanGeometry || shape.initialPathFillBounds != nil,
                                                             in: features)
                }
                try Self.validateCubicShape(shape)
                return .shape(shape, rendered: try raster.raster(read: read))
            case .group(let layers, let expanded):
                let children = try layers.map { try $0.layer(read: read, features: features) }
                return .group(GroupContent(children: children, isExpanded: expanded))
            case .adjustment(let adjustment): return .adjustment(adjustment)
            case .solidColor(let color): return .solidColor(color)
            case .gradientFill(let fill):
                guard features.contains(NativeDocument.gradientFillsFeature) else {
                    throw IOError.corrupt("gradient fills require the gradient-fills feature")
                }
                return .gradientFill(fill)
            case .patternFill(let index, let placement):
                guard features.contains(NativeDocument.patternFillsFeature), placement.isValid else {
                    throw IOError.corrupt("invalid pattern fill placement or missing pattern-fills feature")
                }
                return .patternFill(PatternFill(storage: try read.pattern(index), placement: placement))
            }
        }
    }

    let id: LayerID
    let name: String
    let content: Content
    let isVisible: Bool
    let opacity: Float
    let fillOpacity: Float
    let blendMode: BlendMode
    let knockout: LayerKnockout?
    let transparencyShapesLayer: Bool?
    let blendsClippedLayersAsGroup: Bool?
    let blendsInteriorEffectsAsGroup: Bool?
    let locks: LayerLocks
    let psdLockAll: UInt32?
    let psdReferencePoint: SIMD2<Double>?
    let mask: StoredMask?
    let vectorMask: VectorMask?
    let effectShapeMask: VectorMask?
    let layerMaskHidesEffects: Bool?
    let vectorMaskHidesEffects: Bool?
    let isClippingMask: Bool
    let style: LayerStyle?
    let patternOverlay: StoredPatternOverlay?
    let artboard: Artboard?

    init(_ layer: Layer, write: NativeChunks.Writer) throws {
        id = layer.id
        name = layer.name
        content = try Content(layer.content, write: write)
        isVisible = layer.isVisible
        opacity = layer.opacity
        fillOpacity = layer.fillOpacity
        blendMode = layer.blendMode
        knockout = layer.knockout == .none ? nil : layer.knockout
        transparencyShapesLayer = layer.transparencyShapesLayer ? nil : false
        blendsClippedLayersAsGroup = layer.blendsClippedLayersAsGroup ? nil : false
        blendsInteriorEffectsAsGroup = layer.blendsInteriorEffectsAsGroup ? true : nil
        locks = layer.locks
        psdLockAll = layer.psdLockAll
        psdReferencePoint = layer.psdReferencePoint
        mask = try layer.mask.map { try StoredMask($0, write: write) }
        vectorMask = layer.vectorMask
        effectShapeMask = layer.effectShapeMask
        layerMaskHidesEffects = layer.layerMaskHidesEffects ? true : nil
        vectorMaskHidesEffects = layer.vectorMaskHidesEffects ? true : nil
        isClippingMask = layer.isClippingMask
        if let effect = layer.style?.patternOverlay {
            patternOverlay = try StoredPatternOverlay(effect, write: write)
            var styleWithoutPattern = layer.style
            styleWithoutPattern?.patternOverlay = nil
            style = styleWithoutPattern
        } else {
            patternOverlay = nil
            style = layer.style
        }
        artboard = layer.artboard
    }

    /// The limits that `MaskAdjustments` sets for density. One damaged number doesn't keep the layers from opening.
    private static func limited(_ opacity: Float) -> Float { opacity.isNaN ? 1 : clamp(opacity, 0, 1) }

    private static func limited(_ style: LayerStyle) -> LayerStyle {
        var style = style
        func limit<Effect>(_ effect: inout Effect?, _ opacity: WritableKeyPath<Effect, Float>) {
            if let value = effect?[keyPath: opacity] { effect?[keyPath: opacity] = limited(value) }
        }
        limit(&style.dropShadow, \.opacity)
        limit(&style.innerShadow, \.opacity)
        limit(&style.outerGlow, \.opacity)
        limit(&style.innerGlow, \.opacity)
        limit(&style.bevelEmboss, \.highlightOpacity)
        limit(&style.bevelEmboss, \.shadowOpacity)
        limit(&style.satin, \.opacity)
        limit(&style.colorOverlay, \.opacity)
        limit(&style.gradientOverlay, \.opacity)
        limit(&style.stroke, \.opacity)
        return style
    }

    func layer(read: NativeChunks.Reader, features: Set<String>) throws -> Layer {
        var layer = Layer(id: id, name: name, content: try content.content(read: read, features: features))
        layer.isVisible = isVisible
        layer.opacity = Self.limited(opacity)
        layer.fillOpacity = Self.limited(fillOpacity)
        layer.blendMode = blendMode
        if let knockout {
            guard features.contains(NativeDocument.knockoutFeature) else { throw IOError.corrupt("a knockout requires the knockout feature") }
            layer.knockout = knockout
        }
        if let transparencyShapesLayer {
            guard features.contains(NativeDocument.transparencyShapeFeature) else {
                throw IOError.corrupt("layer transparency requires the transparency-shape feature")
            }
            layer.transparencyShapesLayer = transparencyShapesLayer
        }
        if blendsClippedLayersAsGroup != nil || blendsInteriorEffectsAsGroup != nil {
            guard features.contains(NativeDocument.blendingGroupsFeature) else {
                throw IOError.corrupt("blending groups require the blending-groups feature")
            }
            layer.blendsClippedLayersAsGroup = blendsClippedLayersAsGroup ?? true
            layer.blendsInteriorEffectsAsGroup = blendsInteriorEffectsAsGroup ?? false
        }
        layer.locks = locks
        if locks == .all, let psdLockAll, psdLockAll & 0x8000_0000 != 0 { layer.psdLockAll = psdLockAll }
        layer.psdReferencePoint = psdReferencePoint
        if mask?.density != nil || mask?.feather != nil
            || (vectorMask?.adjustments ?? .standard) != .standard
            || (effectShapeMask?.adjustments ?? .standard) != .standard {
            guard features.contains(NativeDocument.maskAdjustmentsFeature) else {
                throw IOError.corrupt("mask settings require the mask-adjustments feature")
            }
        }
        if let canvas = mask?.featherCanvas {
            guard features.contains(NativeDocument.featherCanvasFeature), IntRect(size: canvas).fitsTileGrid else {
                throw IOError.corrupt("invalid mask feather canvas")
            }
        }
        layer.mask = try mask?.mask(read: read)
        guard vectorMask == nil || features.contains(NativeDocument.vectorMasksFeature) else {
            throw IOError.corrupt("vector masks require the vector-masks feature")
        }
        guard effectShapeMask == nil || features.contains(NativeDocument.effectShapeMasksFeature) else {
            throw IOError.corrupt("effect shape masks require the effect-shape-masks feature")
        }
        try NativeDocument.requirePathOperations(
            vectorMask?.path.usesBooleanGeometry == true || effectShapeMask?.path.usesBooleanGeometry == true,
            in: features)
        // Earlier files could retain the starting plane after deleting the last contour.
        // Those masks revealed the whole layer, even with an explicit false initial fill.
        func restored(_ mask: VectorMask?) throws -> VectorMask? {
            guard let mask, mask.hidesAllWhenEmpty, !features.contains(NativeDocument.emptyMaskCoverageFeature) else { return mask }
            var path = mask.path
            path.initialFill = nil
            guard let restored = mask.replacingOutline(with: path) else { throw IOError.corrupt("invalid empty mask") }
            return restored
        }
        layer.vectorMask = try restored(vectorMask)
        layer.effectShapeMask = try restored(effectShapeMask)
        if layerMaskHidesEffects != nil || vectorMaskHidesEffects != nil {
            guard features.contains(NativeDocument.maskEffectClippingFeature) else {
                throw IOError.corrupt("mask effect clipping requires the mask-effect-clipping feature")
            }
        }
        layer.layerMaskHidesEffects = layerMaskHidesEffects ?? false
        layer.vectorMaskHidesEffects = vectorMaskHidesEffects ?? false
        layer.isClippingMask = isClippingMask
        guard style?.patternOverlay == nil else { throw IOError.corrupt("Pattern Overlay must reference shared pixels") }
        layer.style = style.map(Self.limited)
        if let patternOverlay {
            guard var style = layer.style, features.contains(NativeDocument.patternOverlaysFeature) else {
                throw IOError.corrupt("Pattern Overlay requires a layer style and the pattern-overlays feature")
            }
            style.patternOverlay = try patternOverlay.effect(read: read)
            layer.style = style
        }
        if let artboard {
            guard layer.isGroup else { throw IOError.corrupt("artboard on a non-group layer") }
            layer.artboard = artboard
        }
        if !features.contains(NativeDocument.coverageFeature) {
            guard !layer.requiresCoverageGeometry else { throw IOError.corrupt("missing layer-effect-drawing feature") }
            // Effects that need the declaration only for how they blend were drawn on the content alone without it.
            if layer.requiresCoverageDrawing { layer.style?.usesCoverageDrawing = nil }
        }
        if try layer.requiresGradientInterpolation(), !features.contains(NativeDocument.gradientInterpolationFeature) {
            throw IOError.corrupt("missing gradient-interpolation feature")
        }
        if !features.contains(NativeDocument.adjustmentFormulasFeature) { layer.keepEarlierFormula() }
        if !features.contains(NativeDocument.contentFillFeature) { layer.moveFillIntoOpacity() }
        return layer
    }
}

private struct StoredPatternOverlay: Codable {
    let index: Int
    let placement: PatternFill.Placement
    let isEnabled: Bool
    let blendMode: BlendMode
    let opacity: Float

    init(_ effect: PatternOverlayEffect, write: NativeChunks.Writer) throws {
        guard effect.isValid else { throw IOError.writeFailed("invalid Pattern Overlay") }
        index = try write.pattern(effect.fill.storage)
        placement = effect.fill.placement
        isEnabled = effect.isEnabled
        blendMode = effect.blendMode
        opacity = effect.opacity
    }

    func effect(read: NativeChunks.Reader) throws -> PatternOverlayEffect {
        guard (0...1).contains(opacity), placement.isValid else { throw IOError.corrupt("invalid Pattern Overlay") }
        var effect = PatternOverlayEffect(fill: PatternFill(storage: try read.pattern(index), placement: placement))
        effect.isEnabled = isEnabled
        effect.blendMode = blendMode
        effect.opacity = opacity
        return effect
    }
}

private struct StoredRaster: Codable {
    struct TileEntry: Codable {
        let coordinate: TileCoord
        let chunk: Int
    }

    let offset: IntPoint
    let tiles: [TileEntry]
    let format: PixelFormat?
    let declaredExtent: IntRect?

    init(_ raster: RasterContent, write: NativeChunks.Writer) throws {
        offset = raster.offset
        try Self.validate(offset: offset)
        format = raster.surface.format
        // Only the UInt16 layout declares a plane rectangle. Byte tiles carry their own hidden color.
        declaredExtent = raster.surface.format == .rgba8 ? nil : raster.declaredExtent
        try Self.validate(extent: declaredExtent, format: raster.surface.format, offset: offset)
        tiles = try raster.surface.tiles.sorted {
            ($0.key.y, $0.key.x) < ($1.key.y, $1.key.x)
        }.map { coordinate, tile in
            try Self.validate(coordinate, at: raster.offset)
            return TileEntry(coordinate: coordinate, chunk: try write.tile(tile))
        }
    }

    func raster(read: NativeChunks.Reader) throws -> RasterContent {
        try Self.validate(offset: offset)
        let format = format ?? .rgba16f
        try Self.validate(extent: declaredExtent, format: format, offset: offset)
        var surface = TiledSurface(format: read.promotesAdditiveSixteen ? .rgba16u : format)
        var coordinates = Set<TileCoord>()
        for entry in tiles {
            let c = entry.coordinate
            try Self.validate(c, at: offset)
            guard coordinates.insert(c).inserted else {
                throw IOError.corrupt("invalid Chroma tile coordinate")
            }
        }
        try read.loadTiles(tiles.map(\.chunk), format: format)
        for entry in tiles {
            surface.setTile(try read.tile(entry.chunk), at: entry.coordinate)
        }
        return RasterContent(surface: surface, offset: offset, declaredExtent: declaredExtent)
    }

    private static func validate(extent: IntRect?, format: PixelFormat, offset: IntPoint) throws {
        guard let extent else { return }
        let safe = (Int.min / 4)...(Int.max / 4)
        guard format == .rgba16u, safe.contains(extent.x), safe.contains(extent.y),
              (0...Int.max / 4).contains(extent.width), (0...Int.max / 4).contains(extent.height),
              safe.contains(extent.x + offset.x), safe.contains(extent.y + offset.y),
              safe.contains(extent.maxX + offset.x), safe.contains(extent.maxY + offset.y) else {
            throw IOError.corrupt("invalid Chroma declared raster extent")
        }
    }

    fileprivate static func validate(offset: IntPoint) throws {
        guard valid(offset: offset) else {
            throw IOError.corrupt("invalid Chroma raster offset")
        }
    }

    fileprivate static func valid(offset: IntPoint) -> Bool {
        valid(coordinate: 0, offset: offset.x) && valid(coordinate: 0, offset: offset.y)
    }

    fileprivate static func validate(_ tile: TileCoord, at offset: IntPoint) throws {
        guard valid(coordinate: tile.x, offset: offset.x), valid(coordinate: tile.y, offset: offset.y) else {
            throw IOError.corrupt("invalid Chroma tile coordinate")
        }
    }

    private static func valid(coordinate: Int, offset: Int) -> Bool {
        let (start, overflow) = coordinate.multipliedReportingOverflow(by: Tile.size)
        let (translated, translatedOverflow) = start.addingReportingOverflow(offset)
        // Leave room to form halves, rectangles, and the difference of opposite coordinates.
        let safe = (Int.min / 4)...(Int.max / 4)
        return !overflow && !translatedOverflow && safe.contains(start) && safe.contains(translated)
    }
}

private struct StoredGray: Codable {
    let size: IntSize
    // Legacy manifests reference one contiguous chunk.
    let chunk: Int?
    let bands: [Int]?

    init(_ buffer: GrayBuffer, write: NativeChunks.Writer) throws {
        size = buffer.size
        chunk = nil
        bands = try write.gray(buffer.data)
    }

    init(_ words: GrayMask16, write: NativeChunks.Writer) throws {
        size = words.size
        chunk = nil
        _ = try FileIO.rasterByteCount(width: size.width, height: size.height, stride: 2)
        bands = try words.data.withUnsafeBytes { try write.gray(Array($0)) }
    }

    func words(read: NativeChunks.Reader) throws -> GrayMask16 {
        guard read.version >= 8, chunk == nil else { throw IOError.corrupt("invalid Chroma word-mask encoding") }
        let count = try FileIO.rasterByteCount(width: size.width, height: size.height, stride: 2)
        let data = try read.grayWords(legacy: nil, bands: bands, count: count / 2, sourceStride: 2)
        return GrayMask16(size: size, data: data)
    }

    func buffer(read: NativeChunks.Reader) throws -> GrayBuffer {
        let count = try FileIO.rasterByteCount(width: size.width, height: size.height, stride: 1)
        let bytes = try read.gray(legacy: chunk, bands: bands, count: count)
        return GrayBuffer(width: size.width, height: size.height, data: bytes)
    }
}

private struct StoredMask: Codable {
    let buffer: StoredGray?
    let wordBuffer: StoredGray?
    let origin: IntPoint
    let defaultValue: UInt8
    let isEnabled: Bool
    let isLinked: Bool
    let psdInverted: Bool?
    let featherCanvas: IntSize?
    let density: Double?
    let feather: Double?

    init(_ mask: LayerMask, write: NativeChunks.Writer) throws {
        guard StoredRaster.valid(offset: mask.origin) else {
            throw IOError.writeFailed("a layer mask is too far from the canvas")
        }
        buffer = mask.is16Bit ? nil : try StoredGray(mask.buffer, write: write)
        wordBuffer = try mask.wordBuffer.map { try StoredGray($0, write: write) }
        origin = mask.origin
        defaultValue = mask.defaultValue
        isEnabled = mask.isEnabled
        isLinked = mask.isLinked
        psdInverted = mask.psdInverted ? true : nil
        featherCanvas = mask.featherCanvas
        density = mask.adjustments.density == 1 ? nil : mask.adjustments.density
        feather = mask.adjustments.feather == 0 ? nil : mask.adjustments.feather
    }

    func mask(read: NativeChunks.Reader) throws -> LayerMask {
        try StoredRaster.validate(offset: origin)
        var mask = LayerMask(size: .zero, fill: defaultValue, origin: origin)
        switch (buffer, wordBuffer) {
        case (let bytes?, nil):
            if read.promotesAdditiveSixteen {
                let count = try FileIO.rasterByteCount(width: bytes.size.width, height: bytes.size.height, stride: 1)
                let data = try read.grayWords(legacy: bytes.chunk, bands: bytes.bands, count: count, sourceStride: 1)
                mask.setWordBuffer(GrayMask16(size: bytes.size, data: data))
            } else {
                mask.buffer = try bytes.buffer(read: read)
            }
        case (nil, let words?):
            read.hasStoredWordMasks = true
            mask.setWordBuffer(try words.words(read: read))
        default: throw IOError.corrupt("invalid Chroma layer mask")
        }
        mask.isEnabled = isEnabled
        mask.isLinked = isLinked
        mask.psdInverted = psdInverted ?? false
        mask.featherCanvas = featherCanvas
        mask.adjustments = MaskAdjustments(density: density ?? 1, feather: feather ?? 0)
        return mask
    }
}


private struct StoredInks: Codable {
    let format: CMYKFormat
    let offset: IntPoint
    let tiles: [StoredRaster.TileEntry]

    init(_ raster: CMYKRaster, write: NativeChunks.Writer) throws {
        format = raster.format
        offset = raster.offset
        try StoredRaster.validate(offset: offset)
        tiles = try raster.tiles.sorted { ($0.key.y, $0.key.x) < ($1.key.y, $1.key.x) }.map {
            try StoredRaster.validate($0.key, at: raster.offset)
            return try StoredRaster.TileEntry(coordinate: $0.key, chunk: write.inkTile($0.value))
        }
    }

    func restore(_ read: NativeChunks.Reader) throws -> CMYKRaster {
        try StoredRaster.validate(offset: offset)
        var result = CMYKRaster(format: format, at: offset)
        for entry in tiles {
            let coord = entry.coordinate
            try StoredRaster.validate(coord, at: offset)
            guard result.tiles[coord] == nil else {
                throw IOError.corrupt("invalid CMYK tile placement")
            }
            result.setTile(try read.inkTile(entry.chunk, format: format), at: coord)
        }
        return result
    }
}
