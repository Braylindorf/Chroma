import AppKit
import ChromaCore
import ChromaIO
import ChromaRender

extension EditorSession {
    nonisolated static let float32ClipboardType = NSPasteboard.PasteboardType("com.bsuite.chroma.float32-image")

    var clipboardPasteReason: String? {
        _ = app.imageClipboardRevision
        if isConvertingMode { return "A conversion is running." }
        return Self.inkPasteTargetReason(mode: menuFacts.colorMode, maskTarget: paintTarget == .mask) ?? inkReason(.paste)
    }

    private nonisolated static func inkPasteTargetReason(mode: ColorMode, maskTarget: Bool) -> String? {
        mode == .cmyk && maskTarget ? "Select the layer’s pixels to paste into this CMYK document." : nil
    }

    public func paste() { paste(from: .general) }

    @discardableResult
    public func paste(from pasteboard: NSPasteboard) -> Task<Void, Never>? {
        if let reason = clipboardPasteReason { showMessage(reason); return nil }
        guard allows(.paste) else { return nil }
        let revision = pasteboard.changeCount
        let name = pasteboard.name
        let center = viewport.center
        let maskTarget = paintTarget == .mask
        let settings = app.colorSettings.conversion
        return runImageTransfer("Paste", prepare: { destination in
            if let reason = Self.inkPasteTargetReason(mode: destination.colorMode, maskTarget: maskTarget) {
                throw IOError.unsupportedFormat(reason)
            }
            try Task.checkCancellation()
            let clipboard = NSPasteboard(name: name)
            guard clipboard.changeCount == revision else {
                throw IOError.corrupt("the clipboard changed before the image could be read")
            }
            let source = try Self.clipboardSource(from: clipboard, revision: revision,
                                                   destination: destination, settings: settings)
            let origin: IntPoint
            if let selection = destination.selection?.bounds {
                origin = IntPoint(x: selection.x + (selection.width - source.size.width) / 2,
                                  y: selection.y + (selection.height - source.size.height) / 2)
            } else {
                origin = Self.placementOrigin(size: source.size, center: center)
            }
            var result = destination
            let message = try Self.transfer(source, into: &result, origin: origin,
                                            name: destination.nextLayerName(), settings: settings)
            return (result, message)
        })
    }

    private nonisolated static func clipboardSource(from clipboard: NSPasteboard, revision: Int,
                                                     destination: Document, settings: InkConversionSettings) throws -> Document {
        let types = clipboard.types ?? []
        func read(_ type: NSPasteboard.PasteboardType) throws -> Data {
            try Task.checkCancellation()
            guard let data = clipboard.data(forType: type), clipboard.changeCount == revision else {
                throw IOError.corrupt("the clipboard image changed or was unavailable")
            }
            return data
        }
        func readPublicImage(_ type: NSPasteboard.PasteboardType) throws -> Document {
            let data = try read(type)
            if types.contains(Self.exact16ClipboardType) {
                guard let decoded = try DocumentIO.decodeExact16Clipboard(data) else {
                    throw IOError.unsupportedFormat("this exact 16-bit clipboard layout")
                }
                return decoded
            }
            return try DocumentIO.decodeExternalClipboardImage(data, into: destination, settings: settings)
        }

        if types.contains(Self.inkClipboardType) {
            return try DocumentIO.decodeInkClipboard(read(Self.inkClipboardType))
        }
        let publicTypes = [NSPasteboard.PasteboardType.png, .tiff].filter { types.contains($0) }
        if types.contains(Self.float32ClipboardType) {
            do {
                return try DocumentIO.decodeFloat32Clipboard(read(Self.float32ClipboardType))
            } catch {
                for type in publicTypes {
                    try Task.checkCancellation()
                    if let source = try? readPublicImage(type) { return source }
                }
                throw error
            }
        }
        guard let type = publicTypes.first else {
            throw IOError.unsupportedFormat("clipboard contents without a PNG or TIFF image")
        }
        return try readPublicImage(type)
    }

    /// Places an opened image through the same worker as Paste.
    @discardableResult
    func placeImage(_ source: Document, named name: String, centeredAt point: CGPoint) -> Task<Void, Never>? {
        if let reason = availability.placeImages { showMessage(reason); return nil }
        let settings = app.colorSettings.conversion
        return runImageTransfer("Place", prepare: { destination in
            var result = destination
            let message = try Self.transfer(source, into: &result, origin: Self.placementOrigin(size: source.size, center: point),
                                            name: name, settings: settings)
            return (result, message)
        })
    }

    /// Reads files and converts all placed layers before publishing the drop.
    func placeImages(at urls: [URL], centeredAt point: CGPoint) {
        guard !urls.isEmpty else { return }
        if let reason = availability.placeImages { showMessage(reason); return }
        let settings = app.colorSettings.conversion
        runImageTransfer("Place", prepare: { destination in
            var result = destination
            var message: String?
            for url in urls {
                try Task.checkCancellation()
                let source = try DocumentIO.readForPlacement(from: url, into: destination, settings: settings)
                let precision = try Self.transfer(source, into: &result, origin: Self.placementOrigin(size: source.size, center: point),
                                                  name: url.deletingPathExtension().lastPathComponent, settings: settings)
                message = precision ?? message
            }
            return (result, message)
        })
    }

    private nonisolated static func placementOrigin(size: IntSize, center: CGPoint) -> IntPoint {
        IntPoint(x: Int(center.x) - size.width / 2, y: Int(center.y) - size.height / 2)
    }

    private nonisolated static func transfer(_ input: Document, into destination: inout Document, origin: IntPoint,
                                             name: String, settings: InkConversionSettings) throws -> String? {
        let (layer, message) = try transferredLayer(input, into: destination, origin: origin, name: name, settings: settings)
        Self.insertNewLayer(layer, into: &destination)
        return message
    }

    nonisolated static func transferredLayer(_ input: Document, into destination: Document, origin: IntPoint,
                                            name: String, settings: InkConversionSettings) throws -> (Layer, String?) {
        if destination.colorMode == .cmyk {
            return try transferInks(input, into: destination, origin: origin, name: name, settings: settings)
        }
        let source: Document
        if input.colorMode == .cmyk {
            let mode: ColorMode = destination.colorProfile.graySpace == nil ? .rgb : .grayscale
            source = try input.convertedFromInksExactly(to: destination.colorProfile, mode: mode,
                                                        depth: destination.pixelFormat.bitDepth, settings: settings,
                                                        preservesExtendedRGB: true)
        } else {
            source = input
        }
        let format = destination.pixelFormat
        let target = destination.colorProfile
        let originalFormat: PixelFormat
        var raster: RasterContent
        if let direct = DocumentIO.directWorkingRaster(source) {
            originalFormat = direct.surface.format
            raster = try direct.transferring(from: source.colorProfile, to: target, format: format, settings: settings)
        } else {
            originalFormat = .rgba32f
            let composite = try Compositor.placementSource(for: source)
            raster = try composite.rasterizingTransfer(from: source.colorProfile, to: target, format: format, settings: settings)
        }
        raster.offset = raster.offset + origin
        try Task.checkCancellation()
        let layer = destination.constrainedLayer(Layer(name: name, content: .pixels(raster)))
        return (layer, transferPrecisionMessage(from: originalFormat, to: format))
    }

    private nonisolated static func transferInks(_ input: Document, into destination: Document, origin: IntPoint,
                                                 name: String, settings: InkConversionSettings) throws -> (Layer, String?) {
        try destination.validateInkStack()
        guard let profile = destination.cmykProfile, let format = destination.inkFormat else {
            throw CMYKDocumentError.mixedStorage
        }
        var source = input
        if input.colorMode == .cmyk {
            try input.validateInkStack()
            guard let ink = input.cmykProfile, let depth = input.inkFormat else { throw CMYKDocumentError.mixedStorage }
            let raster: CMYKRaster
            if input.layers.count == 1, let layer = input.layers.first, layer.isVisible,
               layer.opacity == 1, layer.fillOpacity == 1, layer.mask?.isEnabled != true,
               layer.vectorMask?.affectsCoverage != true, let direct = layer.inkRaster {
                raster = direct
            } else {
                raster = try input.rasterizingInks(in: input.bounds)
            }
            source = Document(size: input.size, inkFormat: depth, profile: ink)
            if let id = source.activeLayerID { source.updateLayer(id) { $0.content = .inks(raster) } }
        } else {
            // Lab pixel layers store RGB carrier samples.
            if source.colorMode == .lab { source.colorMode = .rgb }
            let raster: RasterContent
            if let direct = DocumentIO.directWorkingRaster(source) {
                raster = direct
            } else {
                let composite = try Compositor.placementSource(for: source)
                raster = try composite.rasterizingTransfer(from: source.colorProfile, to: source.colorProfile,
                                                            format: .rgba32f, settings: settings)
            }
            source = Document(size: input.size, workingProfile: input.colorProfile, pixelFormat: raster.surface.format,
                              layers: [Layer(name: name, content: .pixels(raster))])
            if input.colorProfile.graySpace != nil { source.colorMode = .grayscale }
        }
        let converted = try source.convertedInks(profile: profile, format: format, settings: settings)
        guard var raster = converted.activeLayer?.inkRaster else { throw CMYKDocumentError.mixedStorage }
        let convertedProfile = input.cmykProfile.flatMap { $0.bytes == profile.bytes ? nil : $0 }
        if convertedProfile != nil { raster.clip(to: input.bounds) }
        raster.offset = raster.offset + origin
        try Task.checkCancellation()
        return (Layer(name: name, content: .inks(raster)),
                convertedProfile.map { "Inks converted from \($0.name) to this document’s CMYK profile." })
    }

    private nonisolated static func transferPrecisionMessage(from: PixelFormat, to: PixelFormat) -> String? {
        switch (from, to) {
        case (.rgba16u, .rgba16f):
            "The new layer uses half-float. Its channels were rounded and color under zero alpha was cleared."
        case (.rgba16u, .rgba32f):
            "The new layer uses associated alpha, so color under zero alpha was cleared."
        case (.rgba16u, .rgba8):
            "The new layer’s color and alpha were rounded to 8-bit codes."
        case (.rgba16f, .rgba16u):
            "The new layer uses 16-bit integer codes from the available half-float samples."
        case (.rgba32f, .rgba16u):
            "The new layer’s floating-point samples were clamped and rounded to 16-bit integer codes."
        default: nil
        }
    }

    @discardableResult
    func copyFloat32(merged: Bool, to pasteboard: NSPasteboard) -> Bool {
        let source = document
        let raster: RasterContent
        do {
            if merged {
                let composite = try Compositor.placementSource(for: source)
                raster = try composite.rasterizingTransfer(from: source.colorProfile, to: source.colorProfile,
                                                            format: .rgba32f, settings: .init(), selection: source.selection)
            } else if var active = source.activeLayer?.raster {
                active.surface = active.surface.converted(to: .rgba32f)
                raster = active
            } else {
                return false
            }
            let bounds = source.selection.map { $0.bounds ?? .zero } ?? raster.contentBounds() ?? .zero
            let area = bounds.intersection(source.bounds)
            guard !area.isEmpty else { return false }
            var normalized = RasterContent(format: .rgba32f, at: area.origin)
            let selection = merged ? nil : source.selection
            for start in stride(from: area.minY, to: area.maxY, by: Tile.size) {
                let band = IntRect(x: area.x, y: start, width: area.width, height: min(Tile.size, area.maxY - start))
                var pixels = raster.readFloatPixels(in: band)
                if let selection {
                    for y in 0..<band.height {
                        for x in 0..<band.width {
                            pixels[y * band.width + x] *= selection.coverage(band.x + x, band.y + y)
                        }
                    }
                }
                pixels.withUnsafeBufferPointer { normalized.writeFloatPixels($0, stride: band.width, in: band) }
            }
            // Translate tile-local coordinates so the clipboard image starts at zero.
            normalized.offset = .zero
            let data = try DocumentIO.encodeFloat32Clipboard(normalized, size: area.size,
                                                              profile: source.colorProfile, mode: source.colorMode)
            let clipped = normalized.surface.mapPixels(to: .rgba8) { p in
                SIMD4(clamp(p.x, 0, p.w), clamp(p.y, 0, p.w), clamp(p.z, 0, p.w), p.w)
            }
            let pixels = RasterContent(surface: clipped).read(documentRect: IntRect(size: area.size))
            guard let png = DocumentIO.encodePNG(pixels, workingProfile: source.colorProfile) else {
                throw IOError.writeFailed("could not encode the clipboard PNG")
            }
            pasteboard.clearContents()
            defer { if pasteboard.name == .general { app.imageClipboardRevision &+= 1 } }
            guard pasteboard.setData(data, forType: Self.float32ClipboardType), pasteboard.setData(png, forType: .png) else {
                throw IOError.writeFailed("could not publish the Float32 clipboard image")
            }
            return true
        } catch {
            showMessage(error.localizedDescription)
            return false
        }
    }
}
