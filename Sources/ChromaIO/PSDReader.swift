import ChromaCore
import CoreGraphics
import Foundation
import OSLog
import PrismColorApple
import PrismColorCore

enum PSDReader {
    private static let log = Logger(subsystem: "com.bsuite.chroma", category: "PSD")

    private enum ColorMode: Int, Sendable {
        case bitmap = 0, grayscale = 1, rgb = 3, cmyk = 4, lab = 9
        var channels: Int {
            switch self {
            case .bitmap, .grayscale: 1
            case .rgb, .lab: 3
            case .cmyk: 4
            }
        }
    }

    private struct Header: Sendable {
        let large: Bool
        let size: IntSize
        let channels: Int
        let depth: Int
        let mode: ColorMode
        let bitDepth: BitDepth
        let exact16: Bool
        var format: PixelFormat { documentMode.pixelFormat(for: bitDepth) }
        var retainsExtent: Bool { format == .rgba8 || format == .rgba16u }
        var documentMode: ChromaCore.ColorMode { Self.documentMode(for: mode) }
        private static func documentMode(for mode: ColorMode) -> ChromaCore.ColorMode {
            switch mode {
            case .bitmap: .bitmap
            case .grayscale: .grayscale
            case .rgb: .rgb
            case .cmyk: .cmyk
            case .lab: .lab
            }
        }

        init(_ source: inout ByteReader) throws {
            guard try source.tag() == "8BPS" else { throw IOError.corrupt("missing PSD signature") }
            let version = try source.u16()
            guard version == 1 || version == 2 else { throw IOError.unsupportedFormat("PSD version \(version)") }
            large = version == 2
            try source.skip(6)
            channels = try source.u16()
            let height = try source.u32(), width = try source.u32()
            let limit = large ? 300_000 : 30_000
            guard (1...limit).contains(width), (1...limit).contains(height), (1...56).contains(channels) else {
                throw IOError.corrupt("invalid PSD dimensions or channel count")
            }
            size = IntSize(width: width, height: height)
            let depth = try source.u16()
            guard let bitDepth = BitDepth(rawValue: depth) else {
                throw IOError.unsupportedFormat("\(depth)-bit PSD documents")
            }
            self.depth = depth
            self.bitDepth = bitDepth
            let modeID = try source.u16()
            guard let mode = ColorMode(rawValue: modeID) else { throw IOError.unsupportedFormat("PSD color mode \(modeID)") }
            guard (mode == .cmyk ? [.eight, .sixteen] : Self.documentMode(for: mode).supportedDepths).contains(bitDepth) else {
                throw IOError.unsupportedFormat("\(depth)-bit PSD color mode \(modeID)")
            }
            self.mode = mode
            self.exact16 = bitDepth == .sixteen && (mode == .rgb || mode == .grayscale)
            guard channels >= mode.channels else { throw IOError.corrupt("missing PSD color channels") }
        }

        func length(_ source: inout ByteReader) throws -> Int { try large ? source.u64() : source.u32() }
    }

    private struct Resources {
        var resolution = 72.0
        var printResolution: PrintResolution?
        var profile: CGColorSpace? { profileData.flatMap { CGColorSpace(iccData: $0 as CFData) } }
        var intentionallyUntagged = false
        var profileData: Data?
        var globalLight = GlobalLight()
        var effectsVisible = true
        var pixelAspectRatio = PixelAspectRatio.square
        var guides: [Guide] = []
        var workPath: VectorPath?
        var savedPaths: [VectorPath?] = []
        var pathSelection: PSDPathResources.Selection?
        var slices: [Slice] = []
        var samplers: [ColorSampler]?
        var legacySamplers: [ColorSampler]?
        var photoMetadata: PhotoMetadata?
        var losses: Set<PSDImportLoss> = []
        var firstExtraIsSaved = false
        var hasWriterPrefix = false
        var hasVersionInfo = false
        var hasEarlierMaskLinks = false

        init(_ source: inout ByteReader, size: IntSize) throws {
            var savedPathIDs: Set<Int> = []
            var loss = PSDResourceLoss()
            var hasGuideList = false
            // The writer leads with resolution, light angle and altitude, in that order.
            let prefix = [(1005, 16), (1037, 4), (1049, 4)]
            var position = 0
            while source.remaining > 0 {
                let signature = try source.tag()
                guard ["8BIM", "MeSa", "PHUT", "AgHg", "DCSR"].contains(signature) else {
                    throw IOError.corrupt("invalid PSD image resource signature")
                }
                let id = try source.u16()
                let nameLength = Int(try source.u8())
                let name = try source.section(nameLength)
                try source.skip((nameLength + 1) % 2)
                let count = try source.u32()
                if position < prefix.count {
                    if signature == "8BIM", nameLength == 0, (id, count) == prefix[position] {
                        position += 1
                        hasWriterPrefix = position == prefix.count
                    } else {
                        position = prefix.count
                    }
                }
                var body = try source.section(count)
                if signature == "8BIM", id == 1057 {
                    hasVersionInfo = true
                    hasEarlierMaskLinks = body.data[body.offset..<body.end] == PSDStructure.versionInfo(fileVersion: 1)
                }
                try source.skip(count % 2)
                switch id {
                case 0x03ED where count >= 12:
                    let x = try PrintResolution.Axis(body.number(UInt32.self), densityUnit: body.number(UInt16.self),
                                                     lengthUnit: body.number(UInt16.self))
                    let y = try body.number(UInt32.self)
                    let vertical = try count >= 16
                        ? PrintResolution.Axis(y, densityUnit: body.number(UInt16.self), lengthUnit: body.number(UInt16.self))
                        : PrintResolution.Axis(y)
                    let axes = PrintResolution(horizontal: x, vertical: vertical)
                    if axes.primaryPPI > 0 {
                        resolution = axes.primaryPPI
                        printResolution = x == vertical && x == .init(x.fixedPPI) ? nil : axes
                    }
                case 1037 where count >= 4: globalLight.angle = Double(try body.i32())
                case 1042 where count >= 1: effectsVisible = try body.u8() != 0
                case 1049 where count >= 4: globalLight.altitude = Double(try body.i32())
                case 1064:
                    guard count >= 12 else { break }
                    let version = try body.u32()
                    guard version == 1 || version == 2 else { break }
                    let ratio = Double(bitPattern: try body.number(UInt64.self))
                    let preset = PixelAspectRatio.presets.first { abs($0.ratio - ratio) < 1e-9 }
                    let value = preset ?? PixelAspectRatio(name: "Custom (\(ratio.formatted()))", ratio: ratio)
                    if value.isValid { pixelAspectRatio = value }
                case 0x040F:
                    profileData = Data(try body.bytes(count))
                case PhotoMetadataIO.psdXMPResource where signature == "8BIM":
                    let bytes = body.data[body.offset..<body.end]
                    if let packet = PhotoMetadataIO.read(packet: bytes) {
                        if photoMetadata != nil { losses.insert(.photoMetadata) }
                        photoMetadata = packet
                    } else if !PSDResourceLoss.onlyXMPIdentifiers(bytes) { losses.insert(.photoMetadata) }
                case 1041 where count >= 1:
                    intentionallyUntagged = try body.u8() != 0
                case PSDGuideResource.id where signature == "8BIM":
                    if let list = try? PSDGuideResource.read(&body, onLoss: { losses.insert(.guides) }) {
                        // Each import assigns fresh guide IDs. Compare the records in file order.
                        if hasGuideList, !guides.elementsEqual(list, by: {
                            $0.orientation == $1.orientation && $0.position == $1.position
                        }) { losses.insert(.guides) }
                        guides = list
                        hasGuideList = true
                    } else { losses.insert(.guides) }
                case PSDPathResources.workPathID where signature == "8BIM":
                    do { workPath = try PSDPathResources.read(&body, name: "Work Path", size: size) }
                    catch { losses.insert(.paths) }
                case PSDPathResources.savedPathIDs where signature == "8BIM":
                    guard savedPathIDs.insert(id).inserted else { losses.insert(.paths); break }
                    let decoded = PSDPathResources.readName(name.data[name.offset..<name.end])
                    let path = try? PSDPathResources.read(&body, name: decoded, size: size)
                    if path == nil { losses.insert(.paths) }
                    savedPaths.append(path)
                case PSDPathResources.selectionID where signature == "8BIM":
                    pathSelection = (try? PSDPathResources.Selection.read(&body)) ?? pathSelection
                case PSDAnnotationResources.slicesID where signature == "8BIM":
                    do {
                        let group = try PSDAnnotationResources.readSlices(&body) { losses.insert(.slices) }
                        slices.append(contentsOf: group)
                    } catch { losses.insert(.slices) }
                case PSDAnnotationResources.samplersID where signature == "8BIM",
                     PSDAnnotationResources.legacySamplersID where signature == "8BIM":
                    let legacy = id == PSDAnnotationResources.legacySamplersID
                    if let points = try? PSDAnnotationResources.readSamplers(&body, legacy: legacy,
                            canvas: IntRect(size: size).cgRect, onLoss: { losses.insert(.samplers) }) {
                        if legacy { legacySamplers = points }
                        else { samplers = points }
                    } else { losses.insert(.samplers) }
                default:
                    if loss.image(id, body: body) { losses.insert(.resource(id)) }
                }
            }
            firstExtraIsSaved = loss.firstExtraIsSaved
            if loss.conflicts(guides: guides, light: globalLight) { losses.insert(.documentSettings) }
        }
    }

    private struct MaskInfo: Sendable {
        var bounds: IntRect
        let outside: UInt8
        var flags: UInt8

        var linked: Bool { flags & 1 == 0 }
        var enabled: Bool { flags & 2 == 0 }
        var inverted: Bool { flags & 4 != 0 }

        static func read(_ body: inout ByteReader, hasRealChannel: Bool) throws
            -> (MaskInfo?, MaskInfo?, PSDMaskParameters) {
            let length = body.remaining
            guard length > 0 else { return (nil, nil, PSDMaskParameters()) }
            let bounds = try PSDStructure.rect(&body)
            let outside = try body.u8(), flags = try body.u8()
            let primary = MaskInfo(bounds: bounds, outside: outside, flags: flags)
            func header(_ bytes: inout ByteReader) throws -> MaskInfo {
                let flags = try bytes.u8(), outside = try bytes.u8()
                return MaskInfo(bounds: try PSDStructure.rect(&bytes), outside: outside, flags: flags)
            }
            func settings(_ bytes: inout ByteReader) throws -> PSDMaskParameters {
                flags & 16 != 0 ? try PSDMaskParameters.read(&bytes) : PSDMaskParameters()
            }

            // Only channel -3 has a second rectangle. Parameters alone can exceed 36 bytes.
            var real: MaskInfo?
            var parameters: PSDMaskParameters
            if hasRealChannel, body.remaining >= 18 {
                var candidate = body
                let first = try? header(&candidate)
                let values = try? settings(&candidate)
                var alternate = body
                // A density byte can parse as the outside code and shift otherwise
                // valid coordinates. Prefer a complete parameters-first record then.
                if let first, first.outside != 0 && first.outside != 255,
                   let settings = try? settings(&alternate), let info = try? header(&alternate),
                   info.outside == 0 || info.outside == 255, alternate.remaining <= 3 {
                    real = info
                    parameters = settings
                    body = alternate
                } else if let first, let values {
                    real = first
                    parameters = values
                    body = candidate
                } else {
                    // Also accept the parameters-first order in the published layout.
                    parameters = try settings(&body)
                    if body.remaining >= 18 { real = try header(&body) }
                }
            } else {
                var start = body
                parameters = try settings(&body)
                // Earlier exports repeat the primary header after parameters without a -3 plane.
                if flags & 16 != 0, !hasRealChannel, body.remaining >= 18 {
                    var tail = body
                    if let copy = try? header(&tail), copy.flags == flags & ~16,
                       copy.outside == outside, copy.bounds == bounds {
                        parameters = try PSDMaskParameters.read(&start, legacyRadius: true)
                        body = tail
                    }
                }
            }
            if body.remaining > 0 {
                let padding = (4 - (length - body.remaining) % 4) % 4
                if body.remaining != padding || body.data[body.offset..<body.end].contains(where: { $0 != 0 }) {
                    parameters.requiresSaveAs = true
                }
            }
            return (primary, real, parameters)
        }
    }

    private struct Record: Sendable {
        let bounds: IntRect
        let emptyGradientCache: Bool
        let channels: [(id: Int, length: Int)]
        var blend: BlendMode
        let opacity: Float
        let clipping: Bool
        let flags: UInt8
        let mask: MaskInfo?
        let realMask: MaskInfo?
        let maskParameters: PSDMaskParameters
        var name: String
        var fillOpacity: Float = 1
        var knockout = LayerKnockout.none
        var transparencyShapesLayer = true
        var blendsClippedLayersAsGroup = true
        var blendsInteriorEffectsAsGroup = false
        var divider = 0
        /// Photoshop's number for the layer, or 0.
        var number: UInt32 = 0
        var locks: LayerLocks = []
        var lockAll: UInt32?
        var patternReference: SIMD2<Double>?
        var content: LayerContent?
        var style: LayerStyle?
        var artboard: Artboard?
        var usesCachedShape = false
        var uncachedFill: (LayerContent, VectorMask?)?
        var usesGeneratedFallback = false
        var skippedFeature = false
        var vectorMask: VectorMask?
        var effectShapeMask: VectorMask?
        var layerMaskHidesEffects: Bool?
        var vectorMaskHidesEffects: Bool?
        /// Set on a record in a Chroma file without version info.
        var keepsEarlierLook = false
        var usesEarlierMaskLinks = false
        enum FeatherBoundary { case inferred, outside, canvas }
        var featherBoundary = FeatherBoundary.inferred

        /// A layer can still display its cached pixels after editable records or planes were dropped.
        func requiresSaveAs(colorCount: Int) -> Bool {
            let ids = channels.map(\.id)
            return skippedFeature || usesCachedShape || Set(ids).count != ids.count
                || ids.contains { !(-2..<colorCount).contains($0) }
                || (ids.contains(-2) && mask == nil)
        }

        init(_ source: inout ByteReader, header: Header,
             context: PSDAdjustments.Context, patterns: PSDPatterns.Reader, settings: Resources) throws {
            let gray = context.profile.graySpace
            let large = header.large, nativeInks = header.mode == .cmyk
            // Some empty Gradient Fill caches use (top: 0, left: 0, bottom: -1, right: 0).
            // Defer accepting this one sentinel until the descriptor and channels are known.
            var rectangle = try source.section(16)
            var edges = rectangle
            emptyGradientCache = try edges.i32() == 0 && edges.i32() == 0 && edges.i32() == -1 && edges.i32() == 0
            bounds = try emptyGradientCache ? .zero : PSDStructure.rect(&rectangle)
            let count = try source.u16()
            guard count <= 56 else { throw IOError.corrupt("invalid PSD layer channel count") }
            channels = try (0..<count).map { _ in
                let id = try source.i16()
                return (id, try large ? source.u64() : source.u32())
            }
            guard try source.tag() == "8BIM" else { throw IOError.corrupt("missing PSD layer blend signature") }
            let blendKey = try source.tag()
            if nativeInks, PSDStructure.blendModes[blendKey] == nil { throw IOError.unsupportedFormat("CMYK blend key “\(blendKey)”") }
            skippedFeature = PSDStructure.blendModes[blendKey] == nil
            blend = PSDStructure.blendModes[blendKey] ?? .normal
            opacity = Float(try source.u8()) / 255
            clipping = try source.u8() != 0
            flags = try source.u8()
            try source.skip(1)
            var extra = try source.section(source.u32())
            var maskData = try extra.section(extra.u32())
            let hasRealChannel = channels.contains { $0.id == -3 }
            (mask, realMask, maskParameters) = try MaskInfo.read(&maskData, hasRealChannel: hasRealChannel)
            if maskParameters.requiresSaveAs { skippedFeature = true }
            let rangeSize = try extra.u32()
            let ranges = try extra.bytes(rangeSize)
            if !ranges.isEmpty {
                let identity: [UInt8] = [0,0,255,255]
                if !ranges.count.isMultiple(of: 8) || !ranges.enumerated().allSatisfy({ $0.element == identity[$0.offset % 4] }) {
                    if nativeInks { throw IOError.unsupportedFormat("custom CMYK layer blending ranges") }
                    skippedFeature = true
                }
            }
            let nameLength = Int(try extra.u8())
            let nameBytes = try extra.bytes(nameLength)
            name = String(data: nameBytes, encoding: .macOSRoman) ?? String(decoding: nameBytes, as: UTF8.self)
            try extra.skip((4 - (nameLength + 1) % 4) % 4)

            var effectBlocks: [String: ByteReader] = [:]
            /// Repeated records with another value require Save As. The last one counts.
            var blendingOptions: [String: UInt8] = [:]
            var vectorMaskBlock: ByteReader?
            var protection: UInt32?
            var alignShape = false
            // Chroma's vector masks use explicit starting planes. The resource
            // prefix and first terminated name are stable across writer versions.
            // Layer numbers and the mask effects flag are optional.
            var firstBlock = true
            var nativeName = false
            var explicitInitialFill = false
            var hasFillDescriptor = false
            var hasWrappedFill = false
            var fillDescriptor: PSDDescriptor?
            var partialGradient = false
            var partialSolid = false
            var hasShapeStroke = false
            var fillEnabled = true
            var hasGradientDescriptor = false
            while let (tag, block) = try PSDStructure.nextTaggedBlock(&extra, large: large, alignment: 2) {
                var block = block
                var key = tag
                if nativeInks, !["luni", "iOpa", "lsct", "lsdk", "lspf", "lyid", "lclr", "fxrp", "lyvr",
                                 "clbl", "infx", "knko", "shmd", "lnsr", "lmgm", "vmgm", "vmsk", "vsms"].contains(key) {
                    throw IOError.unsupportedFormat("editable CMYK layer feature “\(key)”")
                }
                defer { firstBlock = false }
                if key == "GdFl" { hasGradientDescriptor = true }
                if ["SoCo", "GdFl", "PtFl", "vscg"].contains(key) { hasFillDescriptor = true }
                if key == "vscg" {
                    // Shape content wraps a normal fill descriptor with its four-byte key.
                    skippedFeature = true
                    hasWrappedFill = true
                    guard let fill = try? block.tag(), ["SoCo", "GdFl", "PtFl"].contains(fill) else { continue }
                    key = fill
                }
                switch key {
                case "luni":
                    let unicode = try block.unicode()
                    nativeName = settings.hasWriterPrefix && ranges.isEmpty && firstBlock && unicode.last == "\0"
                    keepsEarlierLook = nativeName && !settings.hasVersionInfo
                    usesEarlierMaskLinks = keepsEarlierLook || (nativeName && settings.hasEarlierMaskLinks)
                    if nativeName { featherBoundary = .outside }
                    name = unicode.last == "\0" ? String(unicode.dropLast()) : unicode
                case "lfx2", "lmfx", "lfxs", "lrFX":
                    if effectBlocks.updateValue(block, forKey: key) != nil { skippedFeature = true }
                case "vstk":
                    // The stroke itself is not editable. Keep its cache when enabled
                    // or unreadable, and never revive a disabled fill on recovery.
                    skippedFeature = true
                    let style = try? PSDDescriptor.readVersioned(&block)
                    if style?.boolean("strokeEnabled") != false { hasShapeStroke = true }
                    if style?.boolean("fillEnabled") == false { fillEnabled = false }
                case "GdFl", "PtFl":
                    guard let descriptor = try? PSDDescriptor.readVersioned(&block) else {
                        skippedFeature = true
                        continue
                    }
                    fillDescriptor = descriptor
                    if key == "PtFl", let fill = patterns.fill(descriptor, nativeWriter: nativeName,
                                                               keepsEarlierLook: keepsEarlierLook, gray: gray) {
                        content = .patternFill(fill)
                    } else if key == "GdFl", let fill = PSDEffects.gradientFill(descriptor, nativeWriter: nativeName,
                                                                               keepsEarlierLook: keepsEarlierLook, gray: gray, onLoss: {
                        partialGradient = true
                        skippedFeature = true
                    }) {
                        content = .gradientFill(fill)
                    } else {
                        skippedFeature = true
                    }
                case "sn2P":
                    // The alignment is applied to the imported shape. Its original placement is not stored.
                    skippedFeature = true
                    alignShape = block.remaining == 4 && (try? block.u32()) == 1
                case "vmsk", "vsms":
                    vectorMaskBlock = block
                    explicitInitialFill = key == "vmsk" && nativeName && extra.remaining == 0
                case "lmgm": layerMaskHidesEffects = (try? block.u8()).map { $0 != 0 }
                case "vmgm": vectorMaskHidesEffects = (try? block.u8()).map { $0 != 0 }
                case "iOpa": fillOpacity = Float(try block.u8()) / 255
                case "lsct", "lsdk":
                    divider = try block.u32()
                    if block.remaining >= 8, try block.tag() == "8BIM" {
                        let key = try block.tag()
                        if nativeInks, PSDStructure.blendModes[key] == nil { throw IOError.unsupportedFormat("CMYK group blending “\(key)”") }
                        if PSDStructure.blendModes[key] == nil { skippedFeature = true }
                        blend = PSDStructure.blendModes[key] ?? blend
                    }
                case "lspf":
                    let value = try block.number(UInt32.self)
                    if let protection, protection != value { skippedFeature = true }
                    protection = value
                    // Artboard protection and future flags have no corresponding local lock.
                    if value & ~0x8000_0007 != 0 || block.remaining != 0 { skippedFeature = true }
                    lockAll = value & 0x8000_0000 != 0 ? value : nil
                    locks = lockAll == nil ? LayerLocks(rawValue: Int(value) & LayerLocks.all.rawValue) : .all
                case "artb", "artd", "abdd":
                    if let board = try? PSDArtboardDescriptor.read(&block, gray: gray) { artboard = board }
                    else { skippedFeature = true }
                case "lyid":
                    if block.remaining >= 4 { number = UInt32(try block.u32()) }
                case "fxrp":
                    guard block.remaining == 16 else { skippedFeature = true; continue }
                    let x = Double(bitPattern: try block.number(UInt64.self))
                    let y = Double(bitPattern: try block.number(UInt64.self))
                    guard x.isFinite, y.isFinite else { skippedFeature = true; continue }
                    if let patternReference, patternReference != SIMD2(x, y) { skippedFeature = true }
                    patternReference = SIMD2(x, y)
                case "lyvr", "lnsr":
                    break // Photoshop's layer version and name source.
                case "knko":
                    let value = try block.bytes(block.remaining), first = value.first ?? 0
                    if nativeInks, first != 0 { throw IOError.unsupportedFormat("CMYK layer appearance “\(key)”") }
                    if let stored = PSDStructure.knockouts.first(where: { $0.value == first })?.key { knockout = stored }
                    else { skippedFeature = true }
                    if value.dropFirst().contains(where: { $0 != 0 }) { skippedFeature = true }
                    if let earlier = blendingOptions.updateValue(first, forKey: key), earlier != first { skippedFeature = true }
                case "lclr":
                    if try block.bytes(block.remaining).contains(where: { $0 != 0 }) { skippedFeature = true }
                case "clbl", "infx", "tsly":
                    let value = try block.bytes(block.remaining)
                    guard let first = value.first else { break }
                    if nativeInks, key == "infx", first != 0 { throw IOError.unsupportedFormat("CMYK layer appearance “\(key)”") }
                    if first > 1 || value.dropFirst().contains(where: { $0 != 0 }) { skippedFeature = true }
                    if let earlier = blendingOptions.updateValue(first, forKey: key), earlier != first { skippedFeature = true }
                    if key == "infx" { blendsInteriorEffectsAsGroup = first != 0 }
                    // A CMYK document can't hold the setting.
                    else if nativeInks { if first == 0 { skippedFeature = true } }
                    else if key == "tsly" { transparencyShapesLayer = first != 0 }
                    else { blendsClippedLayersAsGroup = first != 0 }
                case "shmd":
                    if nativeName, block.data[block.offset..<block.end] == PSDMaskParameters.edgeMetadata {
                        featherBoundary = .canvas
                    } else if (try? PSDDescriptor.holdsOnlyLayerTime(&block)) != true { skippedFeature = true }
                default:
                    if PSDAdjustments.keys.contains(key) {
                        do {
                            if let value = try PSDAdjustments.read(key, from: &block, context: context, onLoss: {
                                if key == "SoCo" { partialSolid = true }
                                skippedFeature = true
                            }) {
                                content = value
                            } else {
                                skippedFeature = true
                                PSDReader.log.warning("Skipped PSD adjustment \(key, privacy: .public)")
                            }
                        } catch {
                            skippedFeature = true
                            PSDReader.log.warning("Skipped unreadable PSD adjustment \(key, privacy: .public)")
                        }
                    } else {
                        // Includes type and placed-object descriptors with no editable representation.
                        skippedFeature = true
                    }
                }
            }
            if emptyGradientCache {
                guard hasGradientDescriptor, divider == 0, !channels.isEmpty,
                      channels.allSatisfy({ $0.length == 2 }) else { throw IOError.corrupt("invalid PSD layer bounds") }
                skippedFeature = true
            }
            // The reference point can follow either descriptor. Linked patterns store a phase
            // relative to it, independent of the layer's cache bounds, scale and angle.
            func placedPattern(_ fill: PatternFill) -> PatternFill? {
                guard fill.linkWithLayer, let patternReference else { return fill }
                var result = fill
                result.offset += patternReference
                return result.isValid ? result : nil
            }
            if case .patternFill(let fill) = content {
                content = placedPattern(fill).map(LayerContent.patternFill)
                if content == nil { skippedFeature = true }
            }
            let hasCache = !bounds.isEmpty && channels.contains {
                (-1..<header.mode.channels).contains($0.id) && $0.length > 2
            }
            let preferCache: Bool
            if case .gradientFill(let fill) = content {
                // Chroma caches the paint before clipping. Its vector mask still has to apply on reopen.
                preferCache = (!nativeName && fill.gradient.needsSmoothCache) || (partialGradient && vectorMaskBlock == nil)
            } else { preferCache = partialSolid && vectorMaskBlock != nil }
            if !fillEnabled {
                content = .pixels(RasterContent(surface: TiledSurface(format: header.format)))
            }
            if var block = vectorMaskBlock {
                var recovered = hasWrappedFill
                vectorMask = try? PSDPathResources.vectorMask(&block, size: header.size,
                    explicitInitialFill: explicitInitialFill, onRecovery: { recovered = true },
                    onLoss: { skippedFeature = true })
                if alignShape, hasFillDescriptor, let vector = vectorMask {
                    vectorMask = PSDPathResources.alignedShape(vector)
                }
                // Keep existing live fills editable, including the writer's own
                // gradients. Only promote a previously cached shape when supported.
                var needsFillCache = (hasFillDescriptor && content == nil) || (preferCache && fillEnabled)
                if recovered, fillEnabled, let fillDescriptor, let vectorMask,
                   partialGradient || !fillDescriptor.canRenderShapeFill(bounds: bounds, outline: vectorMask.bounds,
                                                                          patternReference: patternReference) {
                    skippedFeature = true
                    needsFillCache = true
                }
                if hasCache && (hasShapeStroke || needsFillCache) {
                    if let content, var vector = vectorMask {
                        vector.adjustments = maskParameters.vector
                        uncachedFill = (content, vector)
                    }
                    if !nativeInks, !hasShapeStroke, var vector = vectorMask, fillDescriptor?.hasTransparentGradient == true {
                        vector.adjustments = maskParameters.vector
                        effectShapeMask = vector
                    }
                    usesCachedShape = true
                    vectorMask = nil
                    content = nil
                } else if var vector = vectorMask {
                    vector.adjustments = maskParameters.vector
                    vectorMask = vector
                    if vector.path.isEmpty, !explicitInitialFill { skippedFeature = true }
                } else if hasFillDescriptor && fillEnabled {
                    // Never turn an unreadable outline into a canvas-wide fill.
                    usesCachedShape = hasCache
                    content = nil
                }
            } else if hasWrappedFill || (hasShapeStroke && hasCache) {
                // Without an outline, a shape descriptor cannot bound its fill.
                content = nil
            }
            if preferCache, fillEnabled, hasCache, let fill = content {
                uncachedFill = (fill, nil)
                content = nil
                skippedFeature = true
            }
            if let key = ["lmfx", "lfxs", "lfx2", "lrFX"].first(where: { effectBlocks[$0] != nil }),
               var block = effectBlocks[key] {
                do {
                    if key == "lrFX" {
                        style = try PSDLegacyEffects.read(&block, gray: gray) { skippedFeature = true }
                    } else {
                        style = try PSDEffects.read(&block, patterns: patterns, gray: gray, resolution: settings.resolution,
                                                   nativeWriter: nativeName, keepsEarlierLook: keepsEarlierLook) {
                            skippedFeature = true
                        }
                        if let overlay = style?.patternOverlay {
                            if let fill = placedPattern(overlay.fill) { style?.patternOverlay?.fill = fill }
                            else { style?.patternOverlay = nil; skippedFeature = true }
                        }
                    }
                } catch {
                    skippedFeature = true
                    PSDReader.log.warning("Skipped unreadable PSD effects \(key, privacy: .public)")
                }
            }
            if vectorMaskBlock != nil && vectorMask == nil {
                skippedFeature = true
                usesGeneratedFallback = !usesCachedShape && (mask?.flags ?? 0) & 8 != 0
            }
            if flags & 1 != 0 { locks.insert(.transparency) }
        }
    }

    static func read(_ data: Data, labTransfer: LabImageTransfer? = nil,
                     labProfile: (BitDepth) -> WorkingColorProfile = { _ in .sRGB },
                     labConversion: InkConversionSettings = .init()) throws -> Document {
        try readForEditing(data, labTransfer: labTransfer, labProfile: labProfile, labConversion: labConversion).document
    }

    static func readForEditing(_ data: Data, largeDocument: Bool = false, labTransfer: LabImageTransfer? = nil,
                               labProfile: (BitDepth) -> WorkingColorProfile,
                               labConversion: InkConversionSettings,
                               report: (Set<PSDImportLoss>) -> Void = { _ in }) throws -> (document: Document, canSaveInPlace: Bool) {
        var source = ByteReader(data)
        let header = try Header(&source)
        let modeData = try source.section(source.u32())
        var resources = try source.section(source.u32())
        let settings = try Resources(&resources, size: header.size)
        let profile: WorkingColorProfile
        var lostGrayProfile = false
        if header.mode == .lab {
            profile = labProfile(header.bitDepth)
            try profile.requireRGB(.openPreserving, depth: header.bitDepth)
        } else if header.mode == .rgb {
            profile = try .fileRGB(settings.profileData, depth: header.bitDepth,
                                   intentionallyUntagged: settings.intentionallyUntagged)
        } else if header.mode == .grayscale, header.bitDepth != .thirtyTwo {
            profile = try .fileGray(settings.profileData, depth: header.bitDepth,
                                    intentionallyUntagged: settings.intentionallyUntagged)
        } else if header.mode == .grayscale {
            if let bytes = settings.profileData,
               let carrier = try? PSDFloatGray.carrier(bytes, untagged: settings.intentionallyUntagged) {
                profile = carrier
            } else {
                lostGrayProfile = settings.profileData != nil
                profile = .system(RasterIO.workingProfile(settings.profile), origin: .assumed,
                                  intentionallyUntagged: settings.intentionallyUntagged)
            }
        } else {
            profile = .system(RasterIO.workingProfile(settings.profile))
        }
        let lab = try header.mode == .lab
            ? PSDLabImport(profile: profile, settings: labConversion) : nil
        var section = try source.section(header.length(&source))
        var mainLayers: ByteReader?
        var alternate: ByteReader?
        var unicodePathNames: [String?] = []
        var markedTransparency = false
        var losses = settings.losses
        if lostGrayProfile || (header.depth == 32 && (try? PSDHDRToning.isDefault(modeData)) != true) {
            losses.insert(.color)
        }
        if header.mode == .bitmap && section.remaining > 0 && settings.savedPaths.isEmpty { losses.insert(.layers) }
        var patterns = PSDPatterns.Reader()
        // Bitmap PSD stores a single packed image. The layer channel reader expects byte-aligned samples.
        if section.remaining > 0, header.mode != .bitmap || !settings.savedPaths.isEmpty {
            let layerInfo = try section.section(header.length(&section))
            if layerInfo.remaining > 0 {
                if header.mode == .bitmap { losses.insert(.layers) }
                else { mainLayers = layerInfo }
            }
            if section.remaining > 0 && section.remaining < 4 {
                // A writer can align the layer info without supplying a global mask length.
                if try section.bytes(section.remaining).contains(where: { $0 != 0 }) { losses.insert(.documentSettings) }
            } else if section.remaining > 0 {
                // The global mask record and the `LMsk` and `FMsk` blocks hold only the color
                // mask overlays show with. They can appear in any file and carry no samples.
                try section.skip(section.u32())
            }
            while let (key, block) = try PSDStructure.nextTaggedBlock(&section, large: header.large, alignment: 4) {
                if PSDResourceLoss.global(key, block: block) { losses.insert(key == "Anno" ? .notes : .documentSettings) }
                if key == "pths", !settings.savedPaths.isEmpty {
                    var body = block
                    unicodePathNames = (try? PSDPathResources.unicodeNames(&body)) ?? unicodePathNames
                }
                guard header.mode != .bitmap else { continue }
                if PSDPatterns.tags.contains(key), header.mode != .cmyk {
                    var body = block
                    patterns.read(&body)
                    if patterns.expandedPalette { losses.insert(.layers) }
                }
                if key == PSDStructure.transparencyKey(depth: header.depth), block.remaining == 0 {
                    markedTransparency = true
                }
                if (key == "Lr16" && header.depth == 16) || (key == "Lr32" && header.depth == 32)
                    || (key == "Layr" && header.depth == 8) {
                    alternate = block
                }
            }
        }
        if header.mode == .lab, let labTransfer {
            // Refuse before even spooling a compressed composite.
            try labTransfer.checkStorage(header.size)
            var layerData = alternate ?? mainLayers
            let layerCount = try layerData?.i16() ?? 0
            let useAlpha = header.channels > 3 && (markedTransparency || layerCount < 0 || (layerData == nil && !settings.firstExtraIsSaved))
            let encoding = LabEncoding.psd
            let document = try PSDChannels.withCompositeRows(
                &source, width: header.size.width, height: header.size.height,
                count: header.channels, depth: header.depth, large: header.large
            ) { read in
                try labTransfer.document(size: header.size, samplesForRows: { rows in
                    let planes = try read(rows)
                    return { x, y in
                        let i = (y - rows.lowerBound) * header.size.width + x
                        let lab: Lab
                        if header.depth == 8 {
                            lab = encoding.decode(SIMD3(planes[0][planes[0].startIndex + i], planes[1][planes[1].startIndex + i],
                                                        planes[2][planes[2].startIndex + i]))
                        } else {
                            func word(_ plane: Data) -> UInt16 {
                                let start = plane.startIndex + i * 2
                                return UInt16(plane[start]) << 8 | UInt16(plane[start + 1])
                            }
                            lab = encoding.decode(SIMD3(word(planes[0]), word(planes[1]), word(planes[2])))
                        }
                        let a = useAlpha ? PSDChannels.sample(planes[3], at: i, depth: header.depth) : 1
                        return SIMD4(lab, Double(a))
                    }
                })
            }
            return (document, false)
        }
        var layers: [Layer] = []
        var mergedAlpha = false
        var explicitEmptyTree = false
        if var layerData = alternate ?? mainLayers, layerData.remaining > 0 {
            var countField = layerData
            if markedTransparency, countField.remaining == 2 {
                explicitEmptyTree = try countField.i16() == 0
            }
            let decoded = try readLayers(&layerData, header: header, lab: lab,
                                         context: .init(mode: header.documentMode, profile: profile, conversion: labConversion),
                                         patterns: patterns, settings: settings)
            layers = decoded.layers
            mergedAlpha = decoded.mergedAlpha
            if decoded.skipped { losses.insert(.layers) }
        }
        mergedAlpha = mergedAlpha || markedTransparency
        if header.mode == .cmyk, header.channels > 4 + (mergedAlpha ? 1 : 0) {
            throw IOError.unsupportedFormat("extra CMYK PSD channels without a supported spot or saved-selection representation")
        }
        if layers.isEmpty {
            try PSDStructure.checkLayerRaster(header.size, format: header.format)
            let content: LayerContent? = try PSDChannels.withCompositeRows(
                &source, width: header.size.width, height: header.size.height,
                count: header.channels, depth: header.depth, large: header.large
            ) { read in
                let colorCount = header.mode.channels
                let hasAlpha = header.channels > colorCount && (mergedAlpha || !settings.firstExtraIsSaved)
                if explicitEmptyTree, hasAlpha {
                    var empty = true
                    for first in stride(from: 0, to: header.size.height, by: Tile.size) {
                        let planes = try read(first..<min(first + Tile.size, header.size.height))
                        let hasCoverage = planes[colorCount].contains { $0 != 0 }
                        let hasHiddenInks = header.mode == .cmyk &&
                            planes.prefix(colorCount).contains { $0.contains { $0 != 255 } }
                        if hasCoverage || hasHiddenInks {
                            empty = false
                            break
                        }
                    }
                    if empty { return nil }
                }
                return try readRasterBands(bounds: IntRect(size: header.size), header: header, lab: lab,
                                           unmatte: mergedAlpha, declareExtent: false) { range in
                    let planes = try read(range)
                    var color: [Int: Data] = [:]
                    for i in 0..<colorCount { color[i] = planes[i] }
                    if hasAlpha { color[-1] = planes[colorCount] }
                    return color
                }
            }
            if let content {
                var background = Layer(name: "Background", content: content)
                background.locks = [.position]
                layers = [background]
            }
        } else {
            try validateComposite(&source, header: header)
        }
        var document = Document(size: header.size, resolution: settings.resolution, workingProfile: profile, pixelFormat: header.format, layers: layers)
        document.printResolution = settings.printResolution
        document.photoMetadata = settings.photoMetadata
        if layers.isEmpty {
            document.layers = []
            document.setActiveLayer(nil)
        }
        document.colorMode = header.documentMode
        document.bitDepth = header.bitDepth
        document.pixelAspectRatio = settings.pixelAspectRatio
        document.guides = settings.guides
        document.globalLight = settings.globalLight
        document.workPath = settings.workPath
        document.paths = settings.savedPaths.enumerated().compactMap { index, path in
            guard var path else { return nil }
            if index < unicodePathNames.count, let name = unicodePathNames[index] { path.name = name }
            return path
        }
        document.activePathID = settings.pathSelection?.resolve(in: document)
        document.colorSamplers = settings.samplers ?? settings.legacySamplers ?? []
        document.slices = settings.slices
        if !document.colorSamplers.isEmpty || !document.slices.isEmpty { document.validateAnnotations() }
        if document.slices != settings.slices { losses.insert(.slices) }
        if header.mode == .cmyk {
            document.cmykProfile = try settings.profileData.map { try CMYKProfile(bytes: $0, origin: .embedded) } ?? .generic()
            document.cmykProfile?.intentionallyUntagged = settings.intentionallyUntagged
            try document.validateInkStack()
        }
        // Unmarked opacity is a viewing fallback. Protect the original just as for a known saved channel.
        let extraPlanes = header.channels > header.mode.channels + (mergedAlpha ? 1 : 0)
        if extraPlanes { losses.insert(.channels) }
        if lab?.requiresSaveAs == true { losses.insert(.color) }
        report(losses)
        return (document, header.large == largeDocument && losses.isEmpty)
    }

    private static func validateComposite(_ source: inout ByteReader, header: Header) throws {
        let compression = try source.u16()
        switch compression {
        case 0:
            try source.skip(PSDChannels.rowBytes(width: header.size.width, depth: header.depth) * header.size.height * header.channels)
        case 1:
            var total = 0
            for _ in 0..<(header.size.height * header.channels) {
                let count = try header.large ? source.u32() : source.u16()
                total += count
                guard total <= source.remaining else { throw IOError.corrupt("truncated PSD composite") }
            }
            try source.skip(total)
        case 2, 3:
            guard source.remaining >= 8 else { throw IOError.corrupt("truncated PSD ZIP composite") }
        default: throw IOError.corrupt("unknown PSD composite compression")
        }
    }

    private static func readLayers(_ source: inout ByteReader, header: Header, lab: PSDLabImport?,
                                   context: PSDAdjustments.Context, patterns: PSDPatterns.Reader, settings: Resources)
        throws -> (layers: [Layer], mergedAlpha: Bool, skipped: Bool) {
        let signedCount = try source.i16()
        let count = abs(signedCount)
        guard count <= source.remaining / 34 else { throw IOError.corrupt("truncated PSD layers") }
        let records = try (0..<count).map { _ in
            try Record(&source, header: header, context: context, patterns: patterns, settings: settings)
        }
        // PSD uses bottom-to-top records with a group terminator before its children.
        // Earlier Chroma exports used the reverse order, detectable in files with groups.
        let firstDivider = records.first { (1...3).contains($0.divider) }?.divider
        let legacyOrder = firstDivider.map { $0 != 3 } ?? false
        var decoded: [(record: Record, layer: Layer)] = []
        // The numbers also seed Dissolve and gradient dither, which have to look the same each time the file opens.
        for (var record, number) in zip(records, PSDStructure.layerNumbers(records.map(\.number))) {
            let start = source
            var layer: Layer
            do {
                layer = try readLayer(record, from: &source, header: header, lab: lab, legacyMaskCoordinates: legacyOrder)
            } catch let error as IOError {
                // An unusable shape preview must not hide a readable fill and path.
                // Retry the same bounded channel sections, skipping only cached color.
                guard let (fill, vector) = record.uncachedFill else { throw error }
                source = start
                record.content = fill
                record.vectorMask = vector
                record.effectShapeMask = nil
                record.usesCachedShape = false
                layer = try readLayer(record, from: &source, header: header, lab: lab, legacyMaskCoordinates: legacyOrder)
            }
            layer.id = LayerID(patternSeed: number)
            if !settings.effectsVisible { layer.style?.isEnabled = false }
            decoded.append((record, layer))
        }

        if legacyOrder { decoded.reverse() }
        var stack: [[Layer]] = [[]]
        for (record, var layer) in decoded {
            func add() {
                if record.keepsEarlierLook, header.mode != .cmyk { layer.keepEarlierLook() }
                stack[stack.count - 1].append(layer)
            }
            switch record.divider {
            case 3:
                // The initial stack entry represents the document, outside any group.
                guard stack.count - 1 < PSDStructure.maximumGroupDepth else {
                    throw IOError.corrupt("PSD groups are nested too deeply")
                }
                stack.append([])
            case 1, 2:
                if stack.count > 1, let children = stack.popLast(), case .group(var group) = layer.content {
                    group.children = children
                    layer.content = .group(group)
                }
                if stack.count == 1, let artboard = record.artboard {
                    layer.artboard = artboard
                    if layer.blendMode == .passThrough { layer.blendMode = .normal }
                }
                add()
            default:
                add()
            }
        }
        // Retain layers after malformed, unmatched group terminators.
        while stack.count > 1, let children = stack.popLast() {
            stack[stack.count - 1].append(contentsOf: children)
        }
        let skipped = records.contains { $0.requiresSaveAs(colorCount: header.mode.channels) }
        return (stack[0], signedCount < 0, skipped || PSDStructure.approximatesKnockout(stack[0]))
    }

    private static func readLayer(_ record: Record, from source: inout ByteReader, header: Header,
                                  lab: PSDLabImport?,
                                  legacyMaskCoordinates: Bool) throws -> Layer {
        if header.mode == .cmyk {
            let ids = record.channels.map(\.id)
            guard Set(ids).count == ids.count, ids.allSatisfy({ (-3...3).contains($0) }),
                  !ids.contains(-3) || record.vectorMask != nil,
                  (record.mask?.flags ?? 0) & 8 == 0 || record.vectorMask != nil else {
                throw IOError.unsupportedFormat("additional CMYK layer channels or mask features")
            }
        }
        let decodePixels = record.divider == 0 && record.content == nil && !record.bounds.isEmpty
        if decodePixels, record.channels.contains(where: { (-1..<header.mode.channels).contains($0.id) }) {
            try PSDStructure.checkLayerRaster(record.bounds.size, format: header.format)
        }
        var colorChannels: [(id: Int, section: ByteReader)] = []
        // A PSD can store the rendered vector shape in both alpha and a generated mask.
        let generatedShapeMask = (record.usesCachedShape || record.vectorMask != nil) && (record.mask?.flags ?? 0) & 8 != 0
        func maskInfo(_ info: MaskInfo?) -> MaskInfo? {
            guard var info else { return nil }
            // Bit zero means unlinked. Earlier Chroma exports used the opposite convention.
            if legacyMaskCoordinates || record.usesEarlierMaskLinks { info.flags ^= 1 }
            // Only reverse-order exports used layer-relative coordinates for linked masks.
            if legacyMaskCoordinates, info.linked { info.bounds = info.bounds.offset(by: record.bounds.origin) }
            return info
        }
        let primary = maskInfo(record.mask)
        let real = maskInfo(record.realMask)
        var userMask: LayerMask?
        var realMask: LayerMask?
        for channel in record.channels {
            var contents = try source.section(channel.length)
            if record.emptyGradientCache {
                guard try contents.u16() <= 3 else { throw IOError.corrupt("invalid empty PSD channel") }
                continue
            }
            switch channel.id {
            case -2:
                if !generatedShapeMask, let mask = primary {
                    // An optional generated preview can fail independently of the layer.
                    // Missing editable geometry already protects this source from replacement.
                    if record.usesGeneratedFallback {
                        do { userMask = try readMask(mask, from: contents, header: header) }
                        catch is IOError { break }
                    } else {
                        userMask = try readMask(mask, from: contents, header: header)
                    }
                }
            case -3:
                if let mask = real { realMask = try readMask(mask, from: contents, header: header) }
            case -1, 0..<header.mode.channels:
                if decodePixels {
                    colorChannels.append((channel.id, contents))
                }
            default: break
            }
        }
        let content: LayerContent
        if record.divider == 1 || record.divider == 2 {
            content = .group(GroupContent(isExpanded: record.divider == 1))
        } else if let adjustment = record.content {
            content = adjustment
        } else if colorChannels.isEmpty, header.mode != .cmyk {
            let declared = header.retainsExtent ? IntRect(size: record.bounds.size) : nil
            content = .pixels(RasterContent(surface: TiledSurface(format: header.format), offset: record.bounds.origin,
                                            declaredExtent: declared))
        } else {
            content = try readLayerBands(colorChannels, bounds: record.bounds, header: header, lab: lab)
        }
        var layer = Layer(name: record.name, content: content)
        layer.blendMode = record.blend
        layer.opacity = record.opacity
        layer.fillOpacity = record.fillOpacity
        layer.knockout = record.knockout
        layer.transparencyShapesLayer = record.transparencyShapesLayer
        layer.blendsClippedLayersAsGroup = record.blendsClippedLayersAsGroup
        layer.blendsInteriorEffectsAsGroup = record.blendsInteriorEffectsAsGroup
        layer.isClippingMask = record.clipping
        layer.isVisible = record.flags & 2 == 0
        layer.locks = record.locks
        layer.psdLockAll = record.lockAll
        layer.psdReferencePoint = record.patternReference
        layer.style = record.style
        layer.layerMaskHidesEffects = record.layerMaskHidesEffects ?? false
        layer.vectorMaskHidesEffects = record.vectorMaskHidesEffects ?? false
        layer.vectorMask = record.vectorMask
        layer.effectShapeMask = record.effectShapeMask
        let storedMask = record.vectorMask == nil ? userMask ?? realMask : realMask ?? userMask
        if let mask = storedMask {
            layer.mask = mask
        } else if !generatedShapeMask, !record.usesGeneratedFallback, let mask = primary {
            layer.mask = emptyMask(mask, wordCoverage: header.format == .rgba16u)
        }
        if !record.usesGeneratedFallback || userMask == nil {
            layer.mask?.adjustments = record.maskParameters.pixel
            if record.featherBoundary == .canvas {
                layer.mask?.featherCanvas = header.size
            } else if record.featherBoundary == .inferred, record.maskParameters.pixel.feather > 0, let mask = layer.mask {
                let rect = mask.bounds.offset(by: mask.origin)
                if rect.minX == 0 || rect.minY == 0 || rect.maxX == header.size.width || rect.maxY == header.size.height {
                    layer.mask?.featherCanvas = header.size
                }
            }
        }
        return layer
    }

    private static func readLayerBands(_ channels: [(id: Int, section: ByteReader)], bounds: IntRect,
                                       header: Header, lab: PSDLabImport?) throws -> LayerContent {
        let rowBytes = PSDChannels.rowBytes(width: bounds.width, depth: header.depth)
        let inputs = try channels.map { channel in
            var source = channel.section
            return (channel.id, try PSDChannels.LayerRows(&source, rowBytes: rowBytes,
                                                          rows: bounds.height, depth: header.depth, large: header.large))
        }
        return try readRasterBands(bounds: bounds, header: header, lab: lab) { range in
            let decoded = try ParallelIO.tryCollect(count: inputs.count) { i in
                let (id, rows) = inputs[i]
                return (id, try rows.decode(range, parallel: inputs.count == 1))
            }
            var color: [Int: Data] = [:]
            for (id, data) in decoded { color[id] = data }
            return color
        }
    }

    /// Pixel bytes one band may hold. Ordinary layers decode in a pass or two, and the widest stay bounded.
    @TaskLocal static var bandBytes = 64 << 20

    private static func bandRows(rowBytes: Int) -> Int {
        max(1, bandBytes / max(1, rowBytes * Tile.size)) * Tile.size
    }

    private static func readRasterBands(bounds: IntRect, header: Header, lab: PSDLabImport?, unmatte: Bool = false,
                                        declareExtent: Bool = true, read: (Range<Int>) throws -> [Int: Data]) throws -> LayerContent {
        if !bounds.isEmpty { try PSDStructure.checkLayerRaster(bounds.size, format: header.format) }
        var surface = TiledSurface(format: header.format)
        var inks = CMYKRaster(format: header.depth == 8 ? .cmyk8 : .cmyk16, at: bounds.origin)
        if !bounds.isEmpty {
            let step = bandRows(rowBytes: bounds.width * header.format.bytesPerPixel)
            for first in stride(from: 0, to: bounds.height, by: step) {
                try Task.checkCancellation()
                let range = first..<min(first + step, bounds.height)
                try autoreleasepool {
                    let color = try read(range)
                    let size = IntSize(width: bounds.width, height: range.count)
                    if header.mode == .cmyk {
                        let band = try PSDInkChannels.raster(planes: color, bounds: IntRect(size: size), depth: header.depth)
                        for (coord, tile) in band.tiles {
                            inks.setTile(tile, at: TileCoord(x: coord.x, y: coord.y + first / Tile.size))
                        }
                    } else {
                        let band = try makeSurface(color, size: size, header: header, lab: lab, unmatte: unmatte)
                        for (coord, tile) in band.tiles {
                            surface.setTile(tile, at: TileCoord(x: coord.x, y: coord.y + first / Tile.size))
                        }
                    }
                }
            }
        }
        if header.mode == .cmyk { return .inks(inks) }
        let declared = declareExtent && header.retainsExtent ? IntRect(size: bounds.size) : nil
        return .pixels(RasterContent(surface: surface, offset: bounds.origin, declaredExtent: declared))
    }

    private static func emptyMask(_ info: MaskInfo, wordCoverage: Bool = false) -> LayerMask {
        let fill = info.inverted ? 255 - info.outside : info.outside
        var result = LayerMask(size: .zero, fill: fill, origin: info.bounds.origin)
        result.isLinked = info.linked
        result.isEnabled = info.enabled
        if wordCoverage {
            result.psdInverted = info.inverted
            result.promoteTo16Bit()
        }
        return result
    }

    private static func readMask(_ info: MaskInfo, from source: ByteReader, header: Header) throws -> LayerMask {
        let bounds = info.bounds
        guard !bounds.isEmpty else { return emptyMask(info, wordCoverage: header.format == .rgba16u) }
        let depth = header.depth
        let mayBeByteMask = header.mode != .cmyk && (depth == 16 || depth == 32)
        var probe = source
        let raw = try probe.u16() == 0
        // A raw byte mask must occupy exactly its channel. Never reinterpret a prefix
        // of a larger plane as a mask, even if the full-depth row exceeds the budget.
        if raw && mayBeByteMask && probe.remaining / bounds.width == bounds.height && probe.remaining % bounds.width == 0 {
            return try readMaskBands(info, source: source, header: header, depth: 8)
        }
        do {
            return try readMaskBands(info, source: source, header: header, depth: depth)
        } catch IOError.corrupt where !raw && mayBeByteMask {
            // Compressed legacy masks reveal their depth only on decoding.
            return try readMaskBands(info, source: source, header: header, depth: 8)
        }
    }

    private static func readMaskBands(_ info: MaskInfo, source: ByteReader, header: Header, depth: Int) throws -> LayerMask {
        let bounds = info.bounds
        try PSDStructure.checkMask(bounds.size, depth: depth)
        let rowBytes = PSDChannels.rowBytes(width: bounds.width, depth: depth)
        var source = source
        let rows = try PSDChannels.LayerRows(&source, rowBytes: rowBytes, rows: bounds.height, depth: depth,
                                             large: header.large, minimumBandRows: 1)
        let canWiden = depth == 16 && header.mode == .cmyk
        var words: [UInt16]? = header.format == .rgba16u ? [] : nil
        words?.reserveCapacity(bounds.area)
        var bytes: [UInt8] = []
        if words == nil { bytes.reserveCapacity(bounds.area) }

        let step = max(1, min(bandBytes, PSDStructure.maximumMaskBandBytes) / rowBytes)
        for first in stride(from: 0, to: bounds.height, by: step) {
            let range = first..<min(first + step, bounds.height)
            let data = try rows.decode(range, parallel: true)
            if depth == 32 {
                // Stay in bytes until the first value between byte levels. Round in
                // Double so multiplication cannot move a float across a half step.
                data.withUnsafeBytes { raw in
                    for i in 0..<(range.count * bounds.width) {
                        let bits = raw.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self)
                        let sample = Float(bitPattern: bits.bigEndian)
                        let code = sample.isFinite ? UInt16((Double(RasterIO.unit(sample)) * 65535).rounded()) : 0
                        let value = info.inverted ? ~code : code
                        if words == nil {
                            if value.isMultiple(of: 257) {
                                bytes.append(UInt8(value / 257))
                                continue
                            }
                            words = bytes.map { UInt16($0) * 257 }
                            bytes = []
                            words?.reserveCapacity(bounds.area)
                        }
                        words?.append(value)
                    }
                }
                continue
            }
            if canWiden, words == nil,
               stride(from: data.startIndex, to: data.endIndex, by: 2).contains(where: { data[$0] != data[$0 + 1] }) {
                words = bytes.map { UInt16($0) * 257 }
                bytes = []
                words?.reserveCapacity(bounds.area)
            }
            if words != nil {
                data.withUnsafeBytes { raw in
                    words?.append(contentsOf: (0..<(range.count * bounds.width)).lazy.map { i in
                        let value = depth == 8 ? UInt16(raw[i]) * 257
                            : UInt16(bigEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: UInt16.self))
                        return info.inverted ? ~value : value
                    })
                }
            } else if depth == 8 {
                let start = bytes.count
                data.withUnsafeBytes { bytes.append(contentsOf: $0) }
                if info.inverted {
                    bytes.withUnsafeMutableBufferPointer { values in
                        for i in start..<values.count { values[i] = ~values[i] }
                    }
                }
            } else {
                data.withUnsafeBytes { raw in
                    bytes.append(contentsOf: (0..<(range.count * bounds.width)).lazy.map { i in
                        let value = raw[i * 2]
                        return info.inverted ? ~value : value
                    })
                }
            }
        }
        var result = emptyMask(info)
        if let words {
            result.psdInverted = info.inverted
            result.setWordBuffer(GrayMask16(size: bounds.size, data: words))
        } else {
            result.buffer = GrayBuffer(width: bounds.width, height: bounds.height, data: bytes)
        }
        return result
    }

    private static func makeSurface(_ planes: [Int: Data], size: IntSize, header: Header,
                                    lab: PSDLabImport?,
                                    unmatte: Bool = false) throws -> TiledSurface {
        guard header.mode != .cmyk else { throw IOError.unsupportedFormat("CMYK plates require a native ink raster") }
        let format = header.format
        try PSDStructure.checkLayerRaster(size, format: format)
        if header.exact16 {
            return makeExactSurface(planes, size: size, grayscale: header.mode == .grayscale, unmatte: unmatte)
        }
        if let lab {
            return try makeLabSurface(planes, size: size, format: format, transform: lab)
        }
        if header.depth == 32 || header.mode == .bitmap {
            return makeModeSurface(planes, size: size, header: header, unmatte: unmatte)
        }
        let r = planes[0], g = planes[1], b = planes[2], a = planes[-1]
        let needsUnmatte = unmatte && (header.mode == .rgb || header.mode == .grayscale) && a != nil
        return ImageTiles.makeSurface(size: size, format: format, keepHiddenColor: true) { rect, output in
            withPlane(r) { red in withPlane(g) { green in withPlane(b) { blue in
                withPlane(a) { transparency in
                    let dst = output.bindMemory(to: UInt8.self).baseAddress!
                    for y in 0..<rect.height {
                        let start = (rect.y + y) * size.width + rect.x
                        let row = dst + y * Tile.size * 4
                        for x in 0..<rect.width {
                            let i = start + x
                            let alpha = transparency?[i] ?? 255
                            let redValue = red?[i] ?? 0
                            var rgb: SIMD3<UInt8>
                            switch header.mode {
                            case .rgb:
                                rgb = SIMD3(redValue, green?[i] ?? 0, blue?[i] ?? 0)
                                if needsUnmatte {
                                    rgb = SIMD3(unmatteByte(rgb.x, alpha), unmatteByte(rgb.y, alpha), unmatteByte(rgb.z, alpha))
                                }
                            case .grayscale:
                                rgb = SIMD3(repeating: needsUnmatte ? unmatteByte(redValue, alpha) : redValue)
                            case .cmyk, .lab, .bitmap: preconditionFailure("Handled by mode-specific readers")
                            }
                            row[x * 4] = rgb.x
                            row[x * 4 + 1] = rgb.y
                            row[x * 4 + 2] = rgb.z
                            row[x * 4 + 3] = alpha
                        }
                    }
                }
            } } }
        }
    }

    private static func makeExactSurface(_ planes: [Int: Data], size: IntSize, grayscale: Bool, unmatte: Bool) -> TiledSurface {
        let r = planes[0], g = grayscale ? r : planes[1], b = grayscale ? r : planes[2], a = planes[-1]
        return ImageTiles.makeSurface(size: size, format: .rgba16u, keepHiddenColor: true) { rect, bytes in
            withPlane(r) { red in withPlane(g) { green in withPlane(b) { blue in withPlane(a) { alpha in
                let output = bytes.bindMemory(to: SIMD4<UInt16>.self)
                for y in 0..<rect.height {
                    let start = (rect.y + y) * size.width + rect.x
                    for x in 0..<rect.width {
                        let offset = (start + x) * 2
                        @inline(__always) func word(_ plane: UnsafePointer<UInt8>?, fallback: UInt16 = 0) -> UInt16 {
                            guard let plane else { return fallback }
                            return UInt16(plane[offset]) << 8 | UInt16(plane[offset + 1])
                        }
                        let coverage = word(alpha, fallback: .max)
                        @inline(__always) func straight(_ sample: UInt16) -> UInt16 {
                            guard unmatte else { return sample }
                            guard coverage > 0 else { return 0 }
                            let a = Int(coverage)
                            return UInt16((max(0, Int(sample) + a - 65535) * 65535 + a / 2) / a)
                        }
                        output[y * Tile.size + x] = SIMD4(straight(word(red)), straight(word(green)),
                                                         straight(word(blue)), coverage)
                    }
                }
            } } } }
        }
    }

    private static func makeLabSurface(_ planes: [Int: Data], size: IntSize, format: PixelFormat,
                                       transform: PSDLabImport) throws -> TiledSurface {
        let l = planes[0], a = planes[1], b = planes[2], alpha = planes[-1]
        if format == .rgba8 {
            return try LabFileSamples.surface(size: size, format: format, samples: { x, y in
                let i = y * size.width + x
                func byte(_ plane: Data?, _ fallback: UInt8) -> UInt8 {
                    plane.map { $0[$0.startIndex + i] } ?? fallback
                }
                return SIMD4(byte(l, 0), byte(a, 128), byte(b, 128), byte(alpha, .max))
            }, convert: { codes, _ in try transform.decode(codes) })
        }
        return try LabFileSamples.surface(size: size, format: format, samples: { x, y in
            let i = (y * size.width + x) * 2
            func word(_ plane: Data?, _ fallback: UInt16) -> UInt16 {
                guard let plane else { return fallback }
                let j = plane.startIndex + i
                return UInt16(plane[j]) << 8 | UInt16(plane[j + 1])
            }
            return SIMD4(word(l, 0), word(a, 32768), word(b, 32768), word(alpha, .max))
        }, convert: { codes, _ in try transform.decode(codes) })
    }

    private static func makeModeSurface(_ planes: [Int: Data], size: IntSize, header: Header,
                                        unmatte: Bool) -> TiledSurface {
        let color = planes[0], green = planes[1], blue = planes[2], alphaPlane = planes[-1]
        let rowBytes = PSDChannels.rowBytes(width: size.width, depth: header.depth)
        return ImageTiles.makeSurface(size: size, format: header.format) { rect, bytes in
            guard let output = bytes.baseAddress else { return }
            for y in 0..<rect.height {
                for x in 0..<rect.width {
                    let dx = rect.x + x, dy = rect.y + y
                    let index = dy * size.width + dx
                    func sample(_ plane: Data?, fallback: Float = 0) -> Float {
                        plane.map { PSDChannels.sample($0, at: index, depth: header.depth) } ?? fallback
                    }
                    let rgb: RGBA
                    if header.mode == .bitmap {
                        let byte = color.map { $0[$0.startIndex + dy * rowBytes + dx / 8] } ?? 0
                        rgb = (byte & UInt8(0x80 >> (dx % 8))) == 0 ? .white : .black
                    } else {
                        let alpha = RasterIO.unit(sample(alphaPlane, fallback: 1))
                        let r = sample(color), g = sample(green), b = sample(blue)
                        var values = header.mode == .grayscale ? SIMD3<Float>(repeating: r) : SIMD3(r, g, b)
                        if unmatte, alphaPlane != nil, alpha > 0 { values = (values - (1 - alpha)) / alpha }
                        rgb = RGBA(r: values.x, g: values.y, b: values.z, a: alpha)
                    }
                    PixelConversion.write(rgb.premultiplied, to: output, at: y * Tile.size + x, format: header.format)
                }
            }
        }
    }

    private static func withPlane(_ data: Data?, _ body: (UnsafePointer<UInt8>?) -> Void) {
        guard let data else { return body(nil) }
        data.withUnsafeBytes { body($0.bindMemory(to: UInt8.self).baseAddress) }
    }

    private static func unmatteByte(_ sample: UInt8, _ alpha: UInt8) -> UInt8 {
        guard alpha > 0 else { return 0 }
        let a = Int(alpha)
        return UInt8((max(0, Int(sample) + a - 255) * 255 + a / 2) / a)
    }

}
