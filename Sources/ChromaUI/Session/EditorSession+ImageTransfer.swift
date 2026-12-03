import AppKit
import ChromaCore
import ChromaIO
import ChromaRender

extension EditorSession {
    nonisolated static let float32ClipboardType = NSPasteboard.PasteboardType("com.bsuite.chroma.float32-image")

    var clipboardPasteReason: String? {
        _ = app.imageClipboardRevision
        if isConvertingMode { return "A conversion is running." }
        return inkReason(.paste)
    }

    public func paste() { paste(from: .general) }

    @discardableResult
    public func paste(from pasteboard: NSPasteboard) -> Task<Void, Never>? {
        guard allows(.paste), !isConvertingMode else { return nil }
        let revision = pasteboard.changeCount
        let name = pasteboard.name
        let center = viewport.center
        let settings = app.colorSettings.conversion
        return runImageTransfer("Paste", prepare: { destination in
            try Task.checkCancellation()
            let clipboard = NSPasteboard(name: name)
            guard clipboard.changeCount == revision else {
                throw IOError.corrupt("the clipboard changed before the image could be read")
            }
            let types = clipboard.types ?? []
            let type: NSPasteboard.PasteboardType
            if types.contains(Self.float32ClipboardType) {
                type = Self.float32ClipboardType
            } else if types.contains(.png) {
                type = .png
            } else if types.contains(.tiff) {
                type = .tiff
            } else {
                throw IOError.unsupportedFormat("clipboard contents without a PNG or TIFF image")
            }
            guard let data = clipboard.data(forType: type), clipboard.changeCount == revision else {
                throw IOError.corrupt("the clipboard image changed or was unavailable")
            }
            let source: Document
            if type == Self.float32ClipboardType {
                source = try DocumentIO.decodeFloat32Clipboard(data)
            } else if types.contains(Self.exact16ClipboardType) {
                guard let decoded = try DocumentIO.decodeExact16Clipboard(data) else {
                    throw IOError.unsupportedFormat("this exact 16-bit clipboard layout")
                }
                source = decoded
            } else {
                source = try DocumentIO.decodeExternalClipboardImage(data, into: destination, settings: settings)
            }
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

    /// Places an opened image through the same worker as Paste.
    @discardableResult
    func placeImage(_ source: Document, named name: String, centeredAt point: CGPoint) -> Task<Void, Never>? {
        guard allows(.paste) else { return nil }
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
        guard allows(.paste), !urls.isEmpty else { return }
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
        Self.insertNewLayer(layer, into: &destination)
        return transferPrecisionMessage(from: originalFormat, to: format)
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
            let data = try DocumentIO.encodeFloat32Clipboard(normalized, size: area.size, profile: source.colorProfile)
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
