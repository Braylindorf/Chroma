import ChromaCore
import CoreGraphics
import Foundation
import OSLog

enum PSDWriter {
    private static let log = Logger(subsystem: "com.bsuite.chroma", category: "PSD")

    private struct Record {
        var fields: Data
        let bounds: IntRect
        let raster: RasterContent?
        let solid: RGBA?
        let gradient: GradientFillSampler?
        let pattern: PatternFillSampler?
        let inks: CMYKRaster?
        let mask: LayerMask?

        mutating func writeChannels(to file: FileHandle, layout: PSDColorLayout, large: Bool) throws {
            let depth = layout.depth
            let lengthBytes = large ? 8 : 4
            var fieldOffset = 18
            func patch(_ length: Int) throws {
                fieldOffset += 2 // Channel ID.
                var bytes = Data()
                try PSDStructure.appendLength(length, large: large, to: &bytes)
                fields.replaceSubrange(fieldOffset..<(fieldOffset + lengthBytes), with: bytes)
                fieldOffset += lengthBytes
            }
            let bounds = self.bounds
            let gradient = self.gradient, pattern = self.pattern
            let labLayer: PSDMergedChannels?
            if layout.lab != nil, !bounds.isEmpty, raster != nil || solid != nil || gradient != nil || pattern != nil {
                let raster = self.raster, solid = self.solid
                labLayer = try PSDMergedChannels(labLayer: bounds, layout: layout, large: large, startingAt: file.offset()) { x, y in
                    if let raster { return LabFileSamples.straightPixel(raster, x: x, y: y) }
                    let point = IntPoint(x: x, y: y)
                    if let pattern { return RGBA(premultiplied: pattern.pixel(at: point)) }
                    return gradient?.color(at: point) ?? solid?.withAlpha(1) ?? .clear
                }
            } else {
                labLayer = nil
            }
            let patternRows = pattern.flatMap { PSDPixelRows.patternRows($0, bounds: bounds, layout: layout) }
            for component in [layout.colorCount] + Array(0..<layout.colorCount) {
                let length: Int
                if let inks, !bounds.isEmpty {
                    length = try PSDChannelWriter.writeLayer(to: file, rowBytes: layout.rowBytes(bounds.width),
                                                             rows: bounds.height, depth: depth, large: large) { _, row, output in
                        PSDInkChannels.row(width: bounds.width, component: component, format: inks.format, depth: depth,
                                           into: output) { inks.sample(at: IntPoint(x: bounds.x+$0, y: bounds.y+row)) }
                    }
                } else if let labLayer {
                    length = try labLayer.writePlane(component, to: file)
                } else if let raster, !bounds.isEmpty {
                    length = try PSDChannelWriter.writeLayer(to: file, rowBytes: layout.rowBytes(bounds.width),
                                                             rows: bounds.height, depth: depth, large: large) { _, row, output in
                        if raster.surface.format == .rgba16u || (raster.surface.format == .rgba8 && depth < 32) {
                            let channel = component == layout.colorCount ? 3 : component
                            PSDPixelRows.raster(raster, bounds: bounds, row: row, component: channel, layout: layout, into: output)
                        } else if (layout.mode == .rgb && depth < 32 && raster.surface.format != .rgba32f)
                                    || (depth == 32 && raster.surface.format == .rgba32f) {
                            PSDPixelRows.raster(raster, bounds: bounds, row: row, component: component, layout: layout, into: output)
                        } else {
                            layout.row(width: bounds.width, component: component, matte: false, opaque: false, into: output) {
                                raster.pixel(atDocument: IntPoint(x: bounds.x + $0, y: bounds.y + row))
                            }
                        }
                    }
                } else if !bounds.isEmpty, gradient != nil || pattern != nil {
                    length = try PSDChannelWriter.writeLayer(to: file, rowBytes: layout.rowBytes(bounds.width),
                                                             rows: bounds.height, depth: depth, large: large) { _, row, output in
                        if let patternRows { return patternRows(component, row, output) }
                        layout.row(width: bounds.width, component: component, matte: false, opaque: false, into: output) {
                            let point = IntPoint(x: bounds.x + $0, y: bounds.y + row)
                            return pattern?.pixel(at: point) ?? gradient?.color(at: point).premultiplied ?? .zero
                        }
                    }
                } else if let solid, !bounds.isEmpty {
                    length = try PSDChannelWriter.writeLayer(to: file, rowBytes: layout.rowBytes(bounds.width),
                                                             rows: bounds.height, depth: depth, large: large) { _, _, output in
                        layout.row(width: bounds.width, component: component, matte: false, opaque: true,
                                   into: output) { _ in solid.withAlpha(1).premultiplied }
                    }
                } else {
                    length = 2
                    try PSDSizeLimit.check(file.offset() + 2, large: large)
                    try file.write(contentsOf: Data(count: length))
                }
                try patch(length)
            }
            if let mask {
                let invert = mask.psdInverted
                let width = mask.size.width
                let length = try PSDChannelWriter.writeLayer(to: file, rowBytes: layout.rowBytes(width),
                                                             rows: mask.size.height, depth: depth, large: large) { _, row, output in
                    if let words = mask.wordBuffer, depth == 32 {
                        for i in 0..<width {
                            let code = words.data[row * width + i]
                            PSDColorLayout.store(Float(invert ? ~code : code) / 65535, depth: depth, into: output,
                                                 offset: i * 4)
                        }
                        return
                    }
                    if let words = mask.wordBuffer {
                        let target = output.bindMemory(to: UInt16.self)
                        words.data.withUnsafeBufferPointer { source in
                            for i in 0..<width {
                                let code = source[row * width + i]
                                target[i] = (invert ? ~code : code).bigEndian
                            }
                        }
                        return
                    }
                    mask.buffer.data.withUnsafeBufferPointer { source in
                        let input = source.baseAddress! + row * width
                        let target = output.bindMemory(to: UInt8.self).baseAddress!
                        if depth == 8, !invert {
                            target.update(from: input, count: width)
                        } else {
                            for i in 0..<width {
                                let code = invert ? 255 - input[i] : input[i]
                                PSDColorLayout.store(Float(code) / 255, depth: depth, into: output, offset: i * (depth / 8))
                            }
                        }
                    }
                }
                try patch(length)
            }
        }
    }

    static func write(_ document: Document, flattened: PixelBuffer, options: ExportOptions, to url: URL) throws {
        if document.colorMode == .cmyk { return try writeCMYK(document, options: options, to: url) }
        if document.colorMode == .lab {
            return try write(document, composite: BufferCompositeSource(flattened), options: options, to: url)
        }
        try validate(document, compositeSize: flattened.size)
        let size = document.size
        let pixels = flattened.data
        try write(document, options: options, to: url) { layout, large, hasLayers in
            let hasAlpha = layout.storesAlpha && pixels.withUnsafeBufferPointer { pixels in
                stride(from: 3, to: pixels.count, by: 4).contains { pixels[$0] < 1 }
            }
            return (hasAlpha, { file in
                _ = try PSDChannelWriter.write(to: file, rowBytes: layout.rowBytes(size.width), rows: size.height,
                                               count: layout.colorCount + (hasAlpha ? 1 : 0), large: large) { component, row, output in
                    pixels.withUnsafeBufferPointer { source in
                        let input = source.baseAddress! + row * size.width * 4
                        if layout.mode == .rgb, layout.depth < 32 {
                            PSDPixelRows.halfRow(input, width: size.width, component: component, depth: layout.depth,
                                                 matte: hasAlpha && hasLayers, opaque: !hasAlpha,
                                                 into: output.bindMemory(to: UInt8.self).baseAddress!)
                        } else {
                            layout.row(width: size.width, component: component,
                                       matte: hasAlpha && hasLayers && layout.mode != .lab, opaque: !hasAlpha,
                                       into: output) { x in
                                let i = x * 4
                                return SIMD4(Float(input[i]), Float(input[i + 1]), Float(input[i + 2]), Float(input[i + 3]))
                            }
                        }
                    }
                }
            })
        }
    }

    static func write(_ document: Document, composite: any CompositeBandSource, options: ExportOptions,
                      to url: URL) throws {
        if document.colorMode == .cmyk { return try writeCMYK(document, options: options, to: url) }
        try validate(document, compositeSize: composite.size)
        try write(document, options: options, to: url) { layout, large, hasLayers in
            let merged = try PSDMergedChannels(composite, layout: layout, large: large, matte: hasLayers)
            return (merged.hasAlpha, merged.write(to:))
        }
    }

    static func writeCMYK(_ document: Document, options: ExportOptions, to url: URL) throws {
        try validate(document, compositeSize: document.size)
        try document.validateInkStack()
        guard let format = document.inkFormat else { throw CMYKDocumentError.mixedStorage }
        try write(document, options: options, to: url) { layout, large, _ in
            // A negative layer count identifies the merged transparency plane, even for opaque content.
            (true, { file in
                _ = try PSDChannelWriter.write(to: file, rowBytes: layout.rowBytes(document.size.width),
                                               rows: document.size.height, count: 5, large: large) { component, row, output in
                    let samples = document.mergedInkRow(at: IntPoint(x: 0, y: row), width: document.size.width)
                    PSDInkChannels.row(width: document.size.width, component: component, format: format,
                                       depth: layout.depth, into: output) { x in
                        // A CMYK preview contains straight complemented color and separate opacity.
                        // RGB's white-matte convention here would attenuate the process plates twice.
                        samples[x].quantized(to: format)
                    }
                }
            })
        }
    }

    private static func validate(_ document: Document, compositeSize: IntSize) throws {
        try DocumentIO.validatePSDGroupDepth(document)
        let size = document.size
        guard compositeSize == size, (1...300_000).contains(size.width), (1...300_000).contains(size.height) else {
            throw IOError.writeFailed("PSD export requires a matching composite and dimensions from 1 to 300,000 pixels")
        }
        try PSDPathResources.validate(document)
    }

    private static func write(_ document: Document, options: ExportOptions, to url: URL,
                              composite: (PSDColorLayout, Bool, Bool) throws -> (Bool, (FileHandle) throws -> Void)) throws {
        let size = document.size
        let large = url.pathExtension.lowercased() == "psb"
        if !large, PSDSizeLimit.requiresPSB(size) { throw PSDSizeLimit.dimensions }
        let lengthBytes = large ? 8 : 4
        guard document.colorMode.supportedDepths.contains(document.bitDepth) else {
            throw IOError.writeFailed("invalid channel depth for \(document.colorMode.displayName)")
        }
        let layout = try PSDColorLayout(document: document, options: options)
        let depth = layout.depth
        if depth < 16, document.layerTree.contains(where: { $0.layer.mask?.is16Bit == true }) {
            throw IOError.writeFailed("Export at 16 or 32 bits to retain the layer mask words.")
        }
        if document.pixelFormat == .rgba16u || document.containsExact16BitRasters {
            try NativeDocument.validateExactStorage(document)
        }
        var records: [Record] = []
        var patternWriter = PSDPatterns.Writer()
        if layout.storesAlpha {
            try appendRecords(document.layers, canvas: document.bounds, layout: layout, large: large, patterns: &patternWriter, into: &records)
        }
        if records.isEmpty { try checkRaster(size, layout: layout, name: "This document") }
        guard let count = Int16(exactly: records.count) else {
            throw IOError.writeFailed("PSD layer data exceeds the format limits")
        }
        let resources = try makeResources(document, layout: layout, embedProfile: options.embedColorProfile,
                                          xmpPacket: PhotoMetadataIO.export(document.photoMetadata, options: options)?.xmpPacket)
        let unicodePathNames = try PSDPathResources.writeUnicodeNames(document.paths, large: large)
        let patternBlock = try patternWriter.block()
        let (hasAlpha, writeComposite) = try composite(layout, large, !records.isEmpty)
        let channelCount = layout.colorCount + (hasAlpha ? 1 : 0)

        try FileIO.atomically(to: url, format: large ? .psb : .psd) { file in
            var header = Data()
            header.appendTag("8BPS")
            header.appendBE(UInt16(large ? 2 : 1))
            header.append(Data(count: 6))
            header.appendBE(UInt16(channelCount))
            header.appendBE(UInt32(size.height))
            header.appendBE(UInt32(size.width))
            header.appendBE(UInt16(depth))
            header.appendBE(layout.modeID)
            try header.appendSized(depth == 32 ? PSDHDRToning.neutral(large: large) : Data())
            try header.appendSized(resources)
            let sectionLengthField = UInt64(header.count)
            var emptyTree = Data()
            if document.layers.isEmpty, hasAlpha {
                // A zero layer count has no sign to identify composite transparency.
                try PSDStructure.appendLength(2, large: large, to: &emptyTree)
                emptyTree.appendBE(Int16(0))
                emptyTree.appendBE(UInt32(0)) // Global layer mask.
                emptyTree.appendTag("8BIM")
                emptyTree.appendTag(PSDStructure.transparencyKey(depth: depth))
                try PSDStructure.appendLength(0, large: large, to: &emptyTree)
            }
            if records.isEmpty, !unicodePathNames.isEmpty {
                if emptyTree.isEmpty {
                    try PSDStructure.appendLength(0, large: large, to: &emptyTree)
                    emptyTree.appendBE(UInt32(0)) // Global layer mask.
                }
                emptyTree.append(unicodePathNames)
            }
            try PSDStructure.appendLength(emptyTree.count, large: large, to: &header)
            header.append(emptyTree)
            try PSDSizeLimit.check(UInt64(header.count), large: large)
            try file.write(contentsOf: header)

            if !records.isEmpty {
                let sectionStart = UInt64(header.count)
                let tagged = depth == 16 || depth == 32
                var prelude = Data(count: lengthBytes)
                if tagged {
                    prelude.appendBE(UInt32(0)) // Global layer mask.
                    prelude.appendTag("8BIM")
                    prelude.appendTag(depth == 16 ? "Lr16" : "Lr32")
                }
                let layerLengthField = sectionStart + UInt64(tagged ? prelude.count : 0)
                if tagged { try PSDStructure.appendLength(0, large: large, to: &prelude) }
                let layerStart = sectionStart + UInt64(prelude.count)
                prelude.appendBE(hasAlpha ? -count : count)
                let fieldsStart = sectionStart + UInt64(prelude.count)
                let fieldBytes = records.reduce(0) { $0 + $1.fields.count }
                try PSDSizeLimit.check(fieldsStart + UInt64(fieldBytes + unicodePathNames.count + patternBlock.count), large: large)
                try file.write(contentsOf: prelude)
                try file.seek(toOffset: fieldsStart + UInt64(fieldBytes))
                for i in records.indices { try records[i].writeChannels(to: file, layout: layout, large: large) }
                let length = Int(try file.offset() - layerStart)
                let padded = length + length % 2
                let trailer = length % 2 + (tagged ? (4 - padded % 4) % 4 : 4)
                try PSDSizeLimit.check(layerStart + UInt64(length + trailer + unicodePathNames.count + patternBlock.count), large: large)
                try file.write(contentsOf: Data(count: trailer))
                if !unicodePathNames.isEmpty { try file.write(contentsOf: unicodePathNames) }
                if !patternBlock.isEmpty { try file.write(contentsOf: patternBlock) }
                let end = try file.offset()

                var patch = Data()
                try PSDStructure.appendLength(Int(end - sectionStart), large: large, to: &patch)
                try file.seek(toOffset: sectionLengthField)
                try file.write(contentsOf: patch)
                patch.removeAll(keepingCapacity: true)
                try PSDStructure.appendLength(padded, large: large, to: &patch)
                try file.seek(toOffset: layerLengthField)
                try file.write(contentsOf: patch)

                try file.seek(toOffset: fieldsStart)
                for record in records { try file.write(contentsOf: record.fields) }
                try file.seek(toOffset: end)
            }

            try writeComposite(file)
            try PSDSizeLimit.check(file.offset(), large: large)
        }
    }

    private static func appendRecords(_ layers: [Layer], canvas: IntRect, layout: PSDColorLayout, large: Bool,
                                      patterns: inout PSDPatterns.Writer, into records: inout [Record]) throws {
        // PSD stores each group's divider after its children. Keep the pending records off the
        // thread stack so even the deepest readable group can be written on a worker.
        var parents: [(siblings: ArraySlice<Layer>, divider: Record)] = []
        // A layer number is a positive signed integer, so a seed above that range loses its top bit.
        var all: [Layer] = [], pending = layers
        while let layer = pending.popLast() {
            all.append(layer)
            pending.append(contentsOf: layer.children ?? [])
        }
        let numbers = Dictionary(zip(all.map(\.id), PSDStructure.layerNumbers(all.map { $0.id.patternSeed })),
                                 uniquingKeysWith: { first, _ in first })
        var remaining = layers[...]
        while true {
            guard let original = remaining.popFirst() else {
                guard let parent = parents.popLast() else { break }
                records.append(parent.divider)
                remaining = parent.siblings
                continue
            }
            var layer = original
            let patternDescriptor: Data?
            if case .patternFill(let fill) = layer.content {
                patternDescriptor = try patterns.descriptor(fill, layout: layout, reference: layer.psdReferencePoint)
            } else {
                patternDescriptor = nil
            }
            let vectorBlock = vectorMaskBlock(for: layer, keepsPattern: patternDescriptor != nil, size: canvas.size)
            if vectorBlock == nil, needsSeparateMasks(layer), layer.vectorMask?.affectsCoverage == true,
               layer.vectorMaskHidesEffects != layer.layerMaskHidesEffects {
                throw IOError.writeFailed("Cannot preserve the vector mask’s effect clipping in PSD.")
            }
            if vectorBlock == nil {
                if layer.vectorMask?.affectsCoverage == true {
                    layer.mask = try LayerCoverage(layer).rasterized(word: layout.depth >= 16)
                }
                layer.vectorMask = nil
            }
            if let mask = layer.mask, (try? PSDStructure.checkMask(mask.size, depth: layout.depth)) == nil {
                throw IOError.writeFailed("The layer mask of “\(layer.name)” is too large.") // For a Chroma document too.
            }
            let stylePattern = try layer.style?.patternOverlay.flatMap { try patterns.overlay($0, layout: layout, reference: layer.psdReferencePoint) }
            let blocks: [(String, Data)]
            if case .adjustment(let adjustment) = layer.content {
                blocks = try PSDAdjustments.write(adjustment, mode: layout.mode)
                if blocks.isEmpty {
                    log.warning("Omitted unsupported PSD adjustment \(adjustment.kind.rawValue, privacy: .public); the merged composite retains its appearance")
                    continue
                }
            } else if case .solidColor(let color) = layer.content {
                blocks = [("SoCo", PSDAdjustments.solid(layout.descriptorColor(color)))]
            } else if case .gradientFill(let fill) = layer.content {
                guard fill.isValid else { throw IOError.writeFailed("invalid gradient fill") }
                let encoded = layout.gray == nil ? fill : fill.mappingColors(layout.descriptorColor)
                let gradientBlock = ("GdFl", PSDEffects.writeGradientFill(encoded))
                blocks = [gradientBlock]
            } else if let patternDescriptor {
                let block = ("PtFl", patternDescriptor)
                blocks = [block]
            } else {
                blocks = []
            }

            let vectorBlocks = vectorBlock.map { [("vmsk", $0)] } ?? []
            if case .group(let group) = layer.content {
                let end = Layer.pixels("</Layer group>")
                records.append(try record(end, layout: layout, large: large, divider: 3))
                let divider: UInt32 = group.isExpanded ? 1 : 2
                var groupBlocks = vectorBlocks
                if parents.isEmpty, layout.mode != .cmyk, let board = group.artboard, board.isValid {
                    if layer.blendMode == .passThrough { layer.blendMode = .normal }
                    groupBlocks.insert(("artb", PSDArtboardDescriptor.write(board, layout: layout)), at: 0)
                }
                let opening = try record(layer, number: numbers[original.id], layout: layout, large: large, divider: divider,
                                         blocks: groupBlocks, stylePattern: stylePattern)
                parents.append((remaining, opening))
                remaining = group.children[...]
            } else {
                // Keep the sampler in document coordinates. Only trim the cached
                // channels when the exported mask hides everything beyond its halo.
                func fillBounds() -> IntRect {
                    guard vectorBlock != nil, let mask = layer.vectorMask, mask.affectsCoverage,
                          mask.effectiveOutside == 0 else { return canvas }
                    let crop = mask.effectiveBounds.intersection(canvas)
                    return crop.isEmpty ? .zero : crop
                }
                let bounds: IntRect
                var solid: RGBA?
                var gradient: GradientFillSampler?
                var pattern: PatternFillSampler?
                let raster = layer.raster
                if let inks = layer.inkRaster {
                    bounds = inks.losslessBounds() ?? IntRect(origin: inks.offset, size: .zero)
                } else if let raster {
                    bounds = PSDPixelRows.bounds(raster) ?? IntRect(origin: raster.offset, size: .zero)
                } else if case .solidColor(let color) = layer.content {
                    bounds = fillBounds()
                    solid = color
                    // The descriptor has no transparency. Opacity weights overlays, clipped layers and knockouts with it too.
                    layer.opacity *= color.a
                } else if case .gradientFill(let fill) = layer.content {
                    bounds = fillBounds()
                    gradient = fill.sampler(in: canvas, for: original)
                } else if case .patternFill(let fill) = layer.content {
                    bounds = patternDescriptor == nil ? canvas : fillBounds()
                    pattern = fill.sampler()
                } else {
                    bounds = .zero
                }
                if !bounds.isEmpty { try checkRaster(bounds.size, layout: layout, name: "“\(layer.name)”") }
                records.append(try record(layer, number: numbers[original.id], bounds: bounds, raster: raster, solid: solid, gradient: gradient, pattern: pattern,
                                          layout: layout, large: large, blocks: blocks + vectorBlocks, stylePattern: stylePattern))
            }
        }
    }

    /// A disabled mask contributes no coverage, so baking the visible result would erase it.
    /// Keep the vector path and painted channel independent whenever either mask is disabled.
    static func vectorMaskBlock(for layer: Layer, keepsPattern: Bool, size: IntSize) -> Data? {
        guard let vector = layer.vectorMask else { return nil }
        // An empty mask has only an initial fill. Keep that flag even on plain layers.
        if needsSeparateMasks(layer) || vector.path.subpaths.isEmpty {
            return try? PSDPathResources.writeVectorMask(vector, size: size, allowingProjectedOutline: true)
        }
        guard layer.kind == .solidColor || layer.kind == .gradientFill || keepsPattern || vector.adjustments != .standard
                || (layer.mask?.adjustments ?? .standard) != .standard else { return nil }
        return try? PSDPathResources.writeVectorMask(vector, size: size)
    }

    private static func needsSeparateMasks(_ layer: Layer) -> Bool {
        layer.style?.hasVisibleEffects == true || layer.layerMaskHidesEffects || layer.vectorMaskHidesEffects
            || layer.vectorMask?.isEnabled == false || layer.mask?.isEnabled == false
    }

    /// Refuses a raster that `PSDReader` would not open again.
    private static func checkRaster(_ size: IntSize, layout: PSDColorLayout, name: String) throws {
        guard let depth = BitDepth(rawValue: layout.depth),
              (try? PSDStructure.checkLayerRaster(size, format: layout.mode.pixelFormat(for: depth))) != nil else {
            throw IOError.writeFailed("\(name) is too large to open again from a PSD. Save a Chroma document instead.")
        }
    }

    private static func record(_ layer: Layer, number: UInt32? = nil, bounds: IntRect = .zero, raster: RasterContent? = nil,
                               solid: RGBA? = nil, gradient: GradientFillSampler? = nil, pattern: PatternFillSampler? = nil, layout: PSDColorLayout, large: Bool, divider: UInt32 = 0,
                               blocks: [(String, Data)] = [], stylePattern: [PSDEffects.Entry]? = nil) throws -> Record {
        var channels = layout.layerChannels
        var maskData = Data()
        let parameters = PSDMaskParameters(pixel: layer.mask?.adjustments ?? .standard,
                                           vector: layer.vectorMask?.adjustments ?? .standard).encoded
        if layer.mask != nil || !parameters.isEmpty {
            let mask = layer.mask
            let rect = mask.map { IntRect(origin: $0.origin, size: $0.size) } ?? .zero
            let outside = mask.map { $0.psdInverted ? 255 - $0.defaultValue : $0.defaultValue } ?? 255
            let flags: UInt8 = if let mask {
                (mask.isLinked ? 0 : 1) | (mask.isEnabled ? 0 : 2) | (mask.psdInverted ? 4 : 0)
            } else { 8 } // Metadata for a vector clip without a user-mask channel.
            try PSDStructure.appendRect(rect, to: &maskData)
            maskData.append(outside)
            maskData.append(flags | (parameters.isEmpty ? 0 : 16))
            // There is no -3 channel. Only alignment padding follows the settings.
            maskData.append(parameters)
            while !maskData.count.isMultiple(of: 4) { maskData.append(0) }
            if mask != nil { channels.append(-2) }
        }

        var extra = Data()
        try extra.appendSized(maskData)
        extra.appendBE(UInt32(0)) // Blending ranges.
        let pascal = (layer.name.data(using: .macOSRoman, allowLossyConversion: true) ?? Data()).prefix(255)
        extra.append(UInt8(pascal.count))
        extra.append(pascal)
        extra.append(Data(count: (4 - (pascal.count + 1) % 4) % 4))
        var unicode = Data()
        unicode.appendUnicode(layer.name + "\0")
        try PSDStructure.appendTaggedBlock("luni", unicode, to: &extra)
        if let number {
            var data = Data()
            data.appendBE(number)
            try PSDStructure.appendTaggedBlock("lyid", data, to: &extra)
        }
        if let point = layer.psdReferencePoint {
            var data = Data()
            data.appendBE(point.x.bitPattern)
            data.appendBE(point.y.bitPattern)
            try PSDStructure.appendTaggedBlock("fxrp", data, to: &extra)
        }
        if layer.mask?.featherCanvas != nil {
            try PSDStructure.appendTaggedBlock("shmd", PSDMaskParameters.edgeMetadata, to: &extra)
        }
        let fill = PSDStructure.alphaByte(layer.fillOpacity)
        if fill != 255 {
            try PSDStructure.appendTaggedBlock("iOpa", Data([fill, 0, 0, 0]), to: &extra)
        }
        if let value = PSDStructure.knockouts[layer.knockout], value != 0 {
            try PSDStructure.appendTaggedBlock("knko", Data([value, 0, 0, 0]), to: &extra)
        }
        if !layer.transparencyShapesLayer { try PSDStructure.appendTaggedBlock("tsly", Data(count: 4), to: &extra) }
        if !layer.blendsClippedLayersAsGroup { try PSDStructure.appendTaggedBlock("clbl", Data(count: 4), to: &extra) }
        if layer.blendsInteriorEffectsAsGroup { try PSDStructure.appendTaggedBlock("infx", Data([1, 0, 0, 0]), to: &extra) }
        if !layer.locks.isEmpty {
            var locks = Data()
            locks.appendBE(layer.psdLockAll ?? UInt32(truncatingIfNeeded: layer.locks.rawValue))
            try PSDStructure.appendTaggedBlock("lspf", locks, to: &extra)
        }
        if divider != 0 {
            var section = Data()
            section.appendBE(divider)
            if divider != 3 {
                section.appendTag("8BIM")
                section.appendTag(PSDStructure.key(layer.blendMode))
                section.appendBE(UInt32(0))
            }
            try PSDStructure.appendTaggedBlock("lsct", section, to: &extra)
        }
        if let style = layer.style {
            // PSD uses a separate tag for group effects.
            let key = divider == 1 || divider == 2 ? "lfxs" : large && stylePattern != nil ? "lmfx" : "lfx2"
            let encoded = layout.gray == nil ? style : style.mappingColors(layout.descriptorColor)
            try PSDStructure.appendTaggedBlock(key, PSDEffects.write(encoded, patternFields: stylePattern, resolution: layout.resolution), to: &extra)
        }
        if (layer.mask != nil && layer.style != nil) || layer.layerMaskHidesEffects {
            try PSDStructure.appendTaggedBlock("lmgm", Data([layer.layerMaskHidesEffects ? 1 : 0, 0, 0, 0]), to: &extra)
        }
        // An explicit clipping flag tells the reader to use the path even on an unstyled pixel layer.
        if layer.vectorMask != nil || layer.vectorMaskHidesEffects {
            try PSDStructure.appendTaggedBlock("vmgm", Data([layer.vectorMaskHidesEffects ? 1 : 0, 0, 0, 0]), to: &extra)
        }
        for (key, data) in blocks { try PSDStructure.appendTaggedBlock(key, data, to: &extra) }

        var fields = Data()
        try PSDStructure.appendRect(bounds, to: &fields)
        fields.appendBE(UInt16(channels.count))
        for id in channels {
            fields.appendBE(id)
            try PSDStructure.appendLength(0, large: large, to: &fields)
        }
        fields.appendTag("8BIM")
        fields.appendTag(PSDStructure.key(layer.blendMode == .passThrough ? .normal : layer.blendMode))
        fields.append(PSDStructure.alphaByte(layer.opacity))
        fields.append(layer.isClippingMask ? 1 : 0)
        var flags: UInt8 = layer.locks.contains(.transparency) ? 1 : 0
        if !layer.isVisible || divider == 3 { flags |= 2 }
        if divider != 0 || layer.kind == .adjustment { flags |= 8 | 16 }
        fields.append(flags)
        fields.append(0)
        try fields.appendSized(extra)
        return Record(fields: fields, bounds: bounds, raster: raster, solid: solid, gradient: gradient, pattern: pattern, inks: layer.inkRaster,
                      mask: layer.mask)
    }

    private static func makeResources(_ document: Document, layout: PSDColorLayout, embedProfile: Bool,
                                      xmpPacket: Data?) throws -> Data {
        var resources = Data()
        var dpi = Data()
        let standard = PrintResolution.Axis(layout.fixedResolution)
        for axis in [document.printResolution?.horizontal ?? standard, document.printResolution?.vertical ?? standard] {
            dpi.appendBE(axis.fixedPPI)
            dpi.appendBE(axis.densityUnit)
            dpi.appendBE(axis.lengthUnit)
        }
        try resource(0x03ED, bytes: dpi, to: &resources)
        let light = document.globalLight
        let angle = light.angle.isFinite ? light.angle.truncatingRemainder(dividingBy: 360) : 120
        let altitude = light.altitude.isFinite ? clamp(light.altitude, 0, 90) : 30
        var angleResource = Data()
        angleResource.appendBE(Int32((angle.rounded() + 360).truncatingRemainder(dividingBy: 360)))
        try resource(1037, bytes: angleResource, to: &resources)
        var altitudeResource = Data()
        altitudeResource.appendBE(Int32(altitude.rounded()))
        try resource(1049, bytes: altitudeResource, to: &resources)
        // Without it, the reader takes a file that starts with these three for one to open with `Layer.keepEarlierLook`.
        try resource(1057, bytes: PSDStructure.versionInfo(fileVersion: 2), to: &resources)
        if document.pixelAspectRatio.isValid && !document.pixelAspectRatio.isSquare {
            var pixelAspect = Data()
            pixelAspect.appendBE(UInt32(2))
            pixelAspect.appendBE(document.pixelAspectRatio.ratio.bitPattern)
            try resource(1064, bytes: pixelAspect, to: &resources)
        }
        // The PSD Lab channel encoding defines D50 Lab directly.
        if let profile = document.cmykProfile {
            if !ExportFormat.keepsUntaggedPSD(document) {
                try resource(1039, bytes: profile.bytes, to: &resources)
            }
            if profile.intentionallyUntagged { try resource(1041, bytes: Data([1]), to: &resources) }
        } else if layout.mode == .rgb || document.usesGrayProfile {
            if document.usesGrayProfile { try document.colorProfile.requireGray(.export, depth: document.bitDepth) }
            else { try document.colorProfile.requireRGB(.export, depth: document.bitDepth) }
            if embedProfile, !ExportFormat.keepsUntaggedPSD(document) {
                try resource(0x040F, bytes: document.colorProfile.bytes, to: &resources)
            }
            if document.colorProfile.intentionallyUntagged {
                try resource(1041, bytes: Data([1]), to: &resources)
            }
        } else if layout.mode == .grayscale {
            let profile = document.colorProfile
            if embedProfile, !(profile.origin == .assumed && profile.intentionallyUntagged) {
                try resource(1039, bytes: PSDFloatGray.grayICC(profile), to: &resources)
            }
            if profile.intentionallyUntagged { try resource(1041, bytes: Data([1]), to: &resources) }
        }
        if let path = document.workPath {
            try resource(PSDPathResources.workPathID, bytes: PSDPathResources.write(path, size: document.size), to: &resources)
        }
        guard document.paths.count <= PSDPathResources.savedPathIDs.count else {
            throw IOError.writeFailed("a PSD can hold at most \(PSDPathResources.savedPathIDs.count) saved paths")
        }
        for (id, path) in zip(PSDPathResources.savedPathIDs, document.paths) {
            try resource(id, name: PSDPathResources.resourceName(path.name),
                         bytes: PSDPathResources.write(path, size: document.size), to: &resources)
        }
        if let selection = PSDPathResources.writeSelection(document) {
            try resource(PSDPathResources.selectionID, bytes: selection, to: &resources)
        }
        let slices = try PSDAnnotationResources.writeSlices(document.slices, canvas: document.bounds)
        if !slices.isEmpty { try resource(PSDAnnotationResources.slicesID, bytes: slices, to: &resources) }
        let samplers = PSDAnnotationResources.writeSamplers(document, layout: layout)
        if !samplers.isEmpty { try resource(PSDAnnotationResources.samplersID, bytes: samplers, to: &resources) }
        let guides = try PSDGuideResource.write(document.guides)
        if !guides.isEmpty { try resource(PSDGuideResource.id, bytes: guides, to: &resources) }
        if let xmpPacket { try resource(PhotoMetadataIO.psdXMPResource, bytes: xmpPacket, to: &resources) }
        return resources
    }

    private static func resource(_ id: Int, name: Data = Data(), bytes: Data, to data: inout Data) throws {
        data.appendTag("8BIM")
        data.appendBE(UInt16(id))
        data.append(UInt8(name.count))
        data.append(name)
        if name.count % 2 == 0 { data.append(0) }
        try data.appendSized(bytes)
        if bytes.count % 2 != 0 { data.append(0) }
    }
}
