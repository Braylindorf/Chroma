import AppKit
import ChromaCore
import ChromaIO
import ChromaRender
import ChromaTools
@testable import ChromaUI
import Foundation
import ImageIO
import Observation
import SwiftUI
import Testing

/// What the Export, Color Range and New Document dialogs tell the person: switches, reasons, problems and tooltips.
@MainActor @Suite(.serialized) struct DialogStateTests {
    nonisolated static let documents: [(ColorMode, BitDepth)] = ColorMode.allCases.flatMap { mode in
        mode.supportedDepths.map { (mode, $0) }
    }
    nonisolated static let size = IntSize(width: 24, height: 16)

    // MARK: Export

    /// Exports every format from every kind of document with the switch off and on, and reads the depth back from
    /// the file. The switch shows what the file holds, and is disabled exactly when it can't change that.
    @Test(arguments: documents) func sixteenBitSwitchMatchesTheExportedFile(mode: ColorMode, depth: BitDepth) throws {
        let document = try Self.document(mode, depth)
        for format in ExportFormat.allCases where format.unavailableReason(in: mode) == nil {
            var written: [Int] = []
            for requested in [false, true] {
                let choice = ExportDepth(format, depth: depth, requested: requested)
                let bits = try Self.exportedBits(document, format, sixteenBit: choice.isSixteenBit)
                let higherPrecision = format == .avif ? 10 : 16
                #expect(choice.isSixteenBit == (bits == higherPrecision),
                        "\(format) from \(mode) \(depth), switch \(requested): shows \(choice.isSixteenBit), file holds \(bits) bits")
                written.append(bits)
            }
            let choice = ExportDepth(format, depth: depth, requested: true)
            #expect((choice.fixedReason != nil) == (written[0] == written[1]),
                    "\(format) from \(mode) \(depth) writes \(written) bits, reason \(choice.fixedReason ?? "nil")")
            if format == .hdr {
                #expect(choice.fixedReason == "Radiance uses RGBE with a shared exponent.")
            } else if let reason = choice.fixedReason {
                #expect(reason.hasSuffix(" \(written[0]) bit\(written[0] == 1 ? "" : "s") per channel."), "\(format) from \(mode) \(depth)")
                // These can hold more than the document does, so the reason is the document, not the format.
                if format.isLayered || format == .tiff { #expect(reason.hasPrefix("\(format.displayName) keeps this document's ")) }
            }
        }
    }

    @Test(arguments: documents, [false, true])
    func chromaExportKeepsTheDocumentsDepthAndPixels(choice: (ColorMode, BitDepth), requested: Bool) throws {
        let (mode, depth) = choice
        let document = try Self.document(mode, depth)
        let state = ExportDepth(.chroma, depth: depth, requested: requested)
        #expect(state.isSixteenBit == (depth == .sixteen))
        let copy = try Self.exported(document, .chroma, sixteenBit: state.isSixteenBit) { try DocumentIO.read(from: $0) }
        #expect(copy.colorMode == mode && copy.bitDepth == depth && copy.pixelFormat == document.pixelFormat)
        let before = try Self.tileBytes(document), after = try Self.tileBytes(copy)
        #expect(!before.isEmpty && before == after)
    }

    /// The switch in the dialog itself, for the format each document opens with.
    @Test(arguments: documents) func exportDialogShowsTheSwitchState(mode: ColorMode, depth: BitDepth) async throws {
        let session = try Self.session(mode, depth)
        let format: ExportFormat = mode == .cmyk ? .tiff : .png
        let expected = ExportDepth(format, depth: depth, requested: depth == .sixteen)
        let host = HostedDialog(ExportDialog().environment(session).environment(session.app))
        defer { host.close() }
        let toggle = try await host.element("16 bits per channel") { $0.help == expected.fixedReason ?? "" && $0.isOn == expected.isSixteenBit }
        #expect(toggle.isOn == (depth == .sixteen))
        #expect(toggle.isEnabled == (expected.fixedReason == nil))
        #expect(toggle.help == expected.fixedReason ?? "")
    }

    /// Scale and Embed color profile are offered when they change the file, and say why when they can't.
    @Test(arguments: documents) func profileAndScaleReasonsMatchTheExportedFile(mode: ColorMode, depth: BitDepth) throws {
        var document = try Self.document(mode, depth)
        if mode == .rgb { document.colorProfile = .displayP3 }
        for format in ExportFormat.allCases where format.unavailableReason(in: mode) == nil {
            let profile = format.profileReason(in: mode), scale = format.scaleReason(in: mode)
            if profile == nil {
                let files = try [true, false].map { embed in try Self.exported(document, format, embedProfile: embed) { try Data(contentsOf: $0) } }
                #expect(files[0] != files[1], "\(format) from \(mode) \(depth) ignores Embed color profile")
            }
            if scale == nil {
                let width: Int? = try Self.exported(document, format, scale: 0.5) { url in
                    if format == .bmp { return try Self.bmpLayout(url).width }
                    let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
                    let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
                    return properties?[kCGImagePropertyPixelWidth] as? Int
                }
                #expect(width == Self.size.width / 2, "\(format) from \(mode) \(depth)")
            }
            let fixedOff = format == .psd && (mode == .bitmap || mode == .lab)
            #expect((profile != nil) == (format == .chroma || format.isHDR || mode == .cmyk || fixedOff))
            #expect(scale == (format.isLayered ? "\(format.displayName) saves at full size." : mode == .cmyk ? "CMYK documents export at full size." : nil))
        }
        if mode != .cmyk {
            let copy = try Self.exported(document, .chroma, embedProfile: false) { try DocumentIO.read(from: $0) }
            #expect(copy.colorProfile == document.colorProfile, "Chroma always keeps the profile")
        }
    }

    @Test(arguments: [ColorMode.bitmap, .lab], [false, true])
    func psdShowsWhyTheProfileSwitchIsOff(mode: ColorMode, dark: Bool) async throws {
        _ = NSApplication.shared
        let app = AppModel()
        app.profileLibrary = ProfileLibrary(settings: ColorSettings(defaults: TestDefaults.make("psd-profile-dialog")), files: [])
        let document = try Self.document(mode, mode == .bitmap ? .one : .eight)
        let session = EditorSession(document: document, name: "PSD profile", app: app)
        let host = HostedDialog(ExportDialog(initialFormat: .psd)
            .environment(session).environment(\.colorScheme, dark ? .dark : .light))
        defer { host.close() }
        let help = try #require(ExportFormat.psd.profileReason(in: mode))
        let toggle = try await host.element("Embed color profile") { $0.help == help }
        #expect(!toggle.isEnabled && !toggle.isOn)
        #expect(host.elements.contains { $0.label == help })
    }

    @Test(.enabled(if: (CGImageDestinationCopyTypeIdentifiers() as? [String])?.contains("public.avif") == true,
                   "ImageIO has no AVIF encoder."), arguments: [false, true])
    func avifDialogDescribesColorAndAlphaDepth(dark: Bool) async throws {
        _ = NSApplication.shared
        let session = try Self.session(.rgb, .sixteen)
        let host = HostedDialog(ExportDialog(initialFormat: .avif)
            .environment(session).environment(\.colorScheme, dark ? .dark : .light))
        defer { host.close() }
        let toggle = try await host.element("10 bits per color channel") { $0.isEnabled }
        #expect(toggle.help == "AVIF uses 8-bit transparency. Turn off to export 8-bit color.")
        #expect(host.elements.contains { $0.label == "Embed color profile" && $0.help == "Turn off to use sRGB coding." })
    }

    @Test(arguments: [false, true])
    func cmykJPEGShowsItsExportSettings(dark: Bool) async throws {
        _ = NSApplication.shared
        let defaults = TestDefaults.make("cmyk-jpeg-dialog")
        let app = AppModel(swatchDefaults: defaults)
        app.preferences = GeneralPreferences(defaults: defaults)
        let document = Document(size: Self.size, inkFormat: .cmyk16, profile: try .generic())
        let session = EditorSession(document: document, name: "CMYK JPEG", app: app, viewDefaults: defaults)
        let host = HostedDialog(ExportDialog(initialFormat: .jpeg)
            .environment(session).environment(\.colorScheme, dark ? .dark : .light))
        defer { host.close() }
        let ready = await eventually {
            host.elements.contains { $0.label == "16 bits per channel" && $0.help == "JPEG exports at 8 bits per channel." }
        }
        try #require(ready)
        #expect(host.elements.contains { $0.label == "16 bits per channel" && !$0.isOn && !$0.isEnabled })
        #expect(host.elements.contains { $0.label == "Embed color profile" && $0.isOn && !$0.isEnabled
            && $0.help == "CMYK files embed the working profile." })
        #expect(host.elements.contains { $0.label == "Quality" && $0.isEnabled })
        #expect(host.elements.contains { $0.label == "Scale" && !$0.isEnabled })
    }

    @Test(arguments: [false, true])
    func tiffCompressionMenuIsSpecificToTIFF(dark: Bool) async throws {
        let session = Self.hdrSession(.eight)
        let tiff = HostedDialog(ExportDialog(initialFormat: .tiff)
            .environment(session).environment(\.colorScheme, dark ? .dark : .light))
        let found = await eventually { tiff.elements.contains { $0.label == "TIFF compression" } }
        #expect(found)
        #expect(tiff.elements.contains { $0.help == "Choose how TIFF pixel data is stored. LZW and ZIP preserve all sample values." })
        tiff.close()

        let png = HostedDialog(ExportDialog(initialFormat: .png)
            .environment(session).environment(\.colorScheme, dark ? .dark : .light))
        defer { png.close() }
        let ready = await eventually { png.elements.contains { $0.label == "16 bits per channel" } }
        #expect(ready)
        #expect(!png.elements.contains { $0.label == "TIFF compression" })
    }

    @Test(arguments: [BitDepth.eight, .sixteen, .thirtyTwo], [false, true])
    func openEXRDialogDefaultsToTheDocumentsFloatPrecision(depth: BitDepth, dark: Bool) async throws {
        _ = NSApplication.shared
        let session = Self.hdrSession(depth)
        let host = HostedDialog(ExportDialog(initialFormat: .exr)
            .environment(session).environment(\.colorScheme, dark ? .dark : .light))
        defer { host.close() }
        let label = "Half float (16 bits per channel)"
        let toggleFound = await eventually { host.elements.contains { $0.label == label } }
        try #require(toggleFound)
        let toggle = try #require(host.elements.first { $0.label == label })
        #expect(toggle.isEnabled && toggle.isOn == (depth != .thirtyTwo))
        #expect(toggle.help == "Turn off to export full float (32 bits per channel).")
        let embedFound = await eventually { host.elements.contains { $0.label == "Include RGB chromaticities" } }
        try #require(embedFound)
        let embed = try #require(host.elements.first { $0.label == "Include RGB chromaticities" })
        #expect(!embed.isEnabled && embed.help == "OpenEXR stores RGB chromaticities in its header without an ICC profile.")
    }

    @Test(arguments: [false, true])
    func radianceDialogExplainsSharedExponentAndWhiteBackdrop(dark: Bool) async throws {
        _ = NSApplication.shared
        let session = Self.hdrSession(.thirtyTwo)
        let host = HostedDialog(ExportDialog(initialFormat: .hdr)
            .environment(session).environment(\.colorScheme, dark ? .dark : .light))
        defer { host.close() }
        let toggleFound = await eventually { host.elements.contains { $0.label == "16 bits per channel" } }
        try #require(toggleFound)
        let toggle = try #require(host.elements.first { $0.label == "16 bits per channel" })
        #expect(!toggle.isEnabled && !toggle.isOn && toggle.help == "Radiance uses RGBE with a shared exponent.")
        let text = "Radiance has no transparency. Transparent areas export over white."
        let helpFound = await eventually { host.elements.contains { $0.label == text } }
        try #require(helpFound)
        let help = try #require(host.elements.first { $0.label == text })
        #expect(help.help == text)
    }

    @Test(arguments: [false, true])
    func photoMetadataControlsShowSharingPolicyInBothAppearances(dark: Bool) async throws {
        _ = NSApplication.shared
        let defaults = TestDefaults.make("photo-metadata-dialog-\(dark)")
        let preferences = GeneralPreferences(defaults: defaults)
        #expect(preferences.exportMetadata == .all)
        let session = try Self.session(.rgb, .eight)
        session.app.preferences = preferences
        let supported = HostedDialog(ExportDialog(initialFormat: .png)
            .environment(session).environment(\.colorScheme, dark ? .dark : .light))
        defer { supported.close() }
        let defaultHelp = "Include GPS coordinates and other location tags in this export."
        let defaultLocation = await eventually {
            supported.elements.contains { $0.label == "Include location" && $0.help == defaultHelp && $0.isEnabled && !$0.isOn }
        }
        #expect(defaultLocation)
        #expect(supported.elements.contains { $0.label == "Metadata" && $0.help == "Choose which photo details to share." && $0.isEnabled })

        preferences.exportMetadata = .copyrightAndContact
        #expect(GeneralPreferences(defaults: defaults).exportMetadata == .copyrightAndContact)
        let restricted = await eventually {
            supported.elements.contains { $0.label == "Include location" && !$0.isEnabled && !$0.isOn
                && $0.help == "Choose All metadata to include location." }
        }
        #expect(restricted)

        let unsupported = HostedDialog(ExportDialog(initialFormat: .bmp)
            .environment(session).environment(\.colorScheme, dark ? .dark : .light))
        defer { unsupported.close() }
        let reason = try #require(ExportFormat.bmp.metadataUnavailableReason)
        let disabled = await eventually {
            unsupported.elements.contains { $0.label == "Metadata" && !$0.isEnabled && $0.help == reason }
                && unsupported.elements.contains { $0.label == "Include location" && !$0.isEnabled && !$0.isOn && $0.help == reason }
        }
        #expect(disabled)
        #expect(preferences.exportMetadata == .copyrightAndContact)
    }

    /// Quick Export, slices and artboards have no location checkbox, and the dialog's counts only beside All.
    @Test func exportsShareWhatThePersonChose() {
        let preferences = GeneralPreferences(defaults: TestDefaults.make("photo-metadata-sharing"))
        for choice in ExportMetadata.allCases {
            preferences.exportMetadata = choice
            var options = ExportOptions()
            options.includeLocation = true
            preferences.share(in: &options)
            #expect(options.metadata == choice && !options.includeLocation)
            preferences.share(in: &options, includingLocation: true)
            #expect(options.metadata == choice && options.includeLocation == (choice == .all))
        }
    }

    @Test(arguments: [BitDepth.eight, .sixteen, .thirtyTwo])
    func editedPhotoExportsFromSessionAndCopySharesOnlyPixels(depth: BitDepth) async throws {
        _ = NSApplication.shared
        var photo = try Self.document(.rgb, depth)
        let metadata = try #require(PhotoMetadata(xmpPacket: Data("""
            <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
            <rdf:Description rdf:about="" xmlns:tiff="http://ns.adobe.com/tiff/1.0/" xmlns:exif="http://ns.adobe.com/exif/1.0/">
              <tiff:Make>SessionCamera</tiff:Make><exif:GPSLatitude>13,30N</exif:GPSLatitude>
            </rdf:Description></rdf:RDF></x:xmpmeta>
            """.utf8)))
        photo.photoMetadata = metadata
        let app = AppModel()
        let session = EditorSession(document: photo, name: "Photo", app: app)
        let size = IntSize(width: 12, height: 8)
        session.resizeImage(to: size, interpolation: .nearestNeighbor, resolution: 144)
        #expect(session.document.size == size && session.document.photoMetadata == metadata)
        session.undo()
        #expect(session.document.size == photo.size && session.document.photoMetadata == metadata)
        session.redo()
        #expect(session.document.size == size && session.document.photoMetadata == metadata)
        session.resizeImage(to: size, interpolation: .nearestNeighbor, resolution: 144)
        #expect(session.document.photoMetadata == metadata)

        let captured = session.committedDocument
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: url) }
        try await DocumentActions.runExport(format: .png) {
            var options = ExportOptions()
            options.sixteenBit = depth == .sixteen
            try DocumentActions.exportDocument(captured, format: .png, options: options, to: url)
        }.get()
        let exported = try DocumentIO.read(from: url)
        let packet = String(decoding: try #require(exported.photoMetadata).xmpPacket, as: UTF8.self)
        #expect(exported.size == size && packet.contains("SessionCamera") && !packet.contains("GPSLatitude"))

        // Saving is not sharing: the file the person keeps still knows where the photo was taken.
        for format in [SaveFormat.chroma, .psd] {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).\(format == .psd ? "psd" : "chroma")")
            defer { try? FileManager.default.removeItem(at: file) }
            #expect(await withCheckedContinuation { done in DocumentActions.write(session, to: file, format: format) { done.resume(returning: $0) } })
            let saved = try #require(DocumentIO.read(from: file).photoMetadata)
            #expect(String(decoding: saved.xmpPacket, as: UTF8.self).contains("GPSLatitude"), "\(format)")
        }

        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        session.copy(to: board)
        let png = try #require(board.data(forType: .png))
        #expect(png.range(of: Data("SessionCamera".utf8)) == nil)
        if let native = board.data(forType: EditorSession.float32ClipboardType) {
            #expect(try DocumentIO.decodeFloat32Clipboard(native).photoMetadata == nil)
        }
        let destination = EditorSession(document: Document(size: size), name: "New", app: app)
        #expect(destination.document.photoMetadata == nil)
        let paste = try #require(destination.paste(from: board))
        await paste.value
        #expect(destination.document.layers.count == 2 && destination.document.photoMetadata == nil)
        let placement = try #require(destination.placeImage(photo, named: "Placed", centeredAt: .zero))
        await placement.value
        #expect(destination.document.layers.count == 3 && destination.document.photoMetadata == nil)
    }

    private static func hdrSession(_ depth: BitDepth) -> EditorSession {
        let app = AppModel()
        app.profileLibrary = ProfileLibrary(settings: ColorSettings(defaults: TestDefaults.make("hdr-export-dialog")), files: [])
        return EditorSession(document: Document(size: size, pixelFormat: depth.pixelFormat), name: "HDR", app: app)
    }

    // MARK: Color Range

    private struct Unreadable: Error, CustomStringConvertible { var description: String { "The tile is missing." } }
    private nonisolated static let area = IntRect(size: size)

    private nonisolated static func image(_ code: UInt16) -> ColorRangeImage {
        var raster = RasterContent(format: .rgba16u)
        raster.editExact16(in: area) { _, _ in SIMD4(code, code, code, .max) }
        return ColorRangeImage(raster: raster, canvas: size)
    }

    @Test func failedCompositeReadSaysWhyAndANewReadClearsIt() async {
        let read = ColorRangeRead()
        #expect(read.problem == nil)
        await read.read { throw Unreadable() }
        #expect(read.image == nil)
        #expect(read.problem == "Couldn’t sample the composite: The tile is missing.")

        let (gate, open) = AsyncStream<Void>.makeStream()
        let release = DispatchSemaphore(value: 0)
        let next = Task {
            await read.read {
                open.finish()
                release.wait()
                return Self.image(40_001)
            }
        }
        for await _ in gate {}
        #expect(read.problem == nil && read.image == nil, "The problem clears when the new read starts")
        release.signal()
        await next.value
        #expect(read.problem == nil)
        #expect(read.image?.color(at: .zero)?.r == Float(40_001) / 65_535)
    }

    /// The dialog's task is cancelled when the document changes, and its replacement starts right away. The old
    /// read can finish after the new one, by throwing or with pixels.
    @Test(arguments: [false, true]) func cancelledReadNeverReplacesANewerResult(lateFailure: Bool) async {
        let read = ColorRangeRead()
        let (gate, open) = AsyncStream<Void>.makeStream()
        let release = DispatchSemaphore(value: 0)
        let old = Task {
            await read.read {
                open.finish()
                release.wait()
                if lateFailure { throw Unreadable() }
                try Task.checkCancellation()
                return Self.image(1)
            }
        }
        for await _ in gate {}
        old.cancel()
        await read.read { Self.image(40_001) }
        #expect(read.image?.color(at: .zero)?.r == Float(40_001) / 65_535)
        release.signal()
        await old.value
        #expect(read.problem == nil)
        #expect(read.image?.color(at: .zero)?.r == Float(40_001) / 65_535)
    }

    @Test func aReadCancelledWithNothingAfterItIsNotAProblem() async {
        let read = ColorRangeRead()
        let (gate, open) = AsyncStream<Void>.makeStream()
        let release = DispatchSemaphore(value: 0)
        let only = Task {
            await read.read {
                open.finish()
                release.wait()
                try Task.checkCancellation()
                return Self.image(1)
            }
        }
        for await _ in gate {}
        only.cancel()
        release.signal()
        await only.value
        #expect(read.problem == nil && read.image == nil)
    }

    @Test func aFailedPreviewKeepsItsReasonUntilTheNextRead() async throws {
        let session = try Self.session(.rgb, .eight)
        let sampler = session.compositeSampler
        #expect(sampler.problem == nil)
        await sampler.refresh(session, debounce: .zero) { _ in throw Unreadable() }?.value
        #expect(sampler.problem == "Couldn’t sample the composite: The tile is missing." && sampler.preview == nil)
        let next = sampler.refresh(session, debounce: .zero)
        #expect(sampler.problem == nil, "The problem clears when the new read starts")
        await next?.value
        #expect(sampler.problem == nil && sampler.preview != nil)
        #expect(sampler.refresh(session, debounce: .zero) == nil, "Nothing changed since the last read")
    }

    @Test func aReplacedPreviewReadIsNotAProblem() async throws {
        let session = try Self.session(.rgb, .eight)
        let sampler = session.compositeSampler
        let old = sampler.refresh(session, debounce: .zero) { _ in throw Unreadable() }
        session.newLayer()
        let new = sampler.refresh(session, debounce: .zero)
        await old?.value
        await new?.value
        #expect(new != nil && sampler.problem == nil && sampler.preview != nil)
    }

    @Test(arguments: [ColorMode.rgb, .lab]) func colorRangeDialogShowsTheProblemAndDisablesOK(mode: ColorMode) async throws {
        let session = try Self.session(mode, .sixteen)
        let problem = "Couldn’t sample the composite: The tile is missing."
        let host = HostedDialog(ColorRangeDialog(read: { _ in throw Unreadable() }).environment(session).environment(session.app))
        defer { host.close() }
        let ok = try await host.element("OK") { !$0.isEnabled }
        #expect(!ok.isEnabled)
        #expect(ok.help == problem)
        let shown = host.elements.map(\.label)
        #expect(shown.contains("Problem: \(problem)"), "\(shown)")
        #expect(!shown.contains("Selection preview: white is selected"))
    }

    @Test(arguments: [ColorMode.rgb, .lab], [BitDepth.eight, .sixteen])
    func colorRangeDialogEnablesOKWhenTheCompositeReads(mode: ColorMode, depth: BitDepth) async throws {
        let session = try Self.session(mode, depth)
        let host = HostedDialog(ColorRangeDialog().environment(session).environment(session.app))
        defer { host.close() }
        let ok = try await host.element("OK") { $0.isEnabled }
        #expect(ok.isEnabled && ok.help == "")
        #expect(host.elements.contains { $0.label == "Selection preview: white is selected" })
        #expect(!host.elements.contains { $0.label.hasPrefix("Problem:") })
    }

    // MARK: New Document

    @Test(arguments: ColorMode.allCases) func bitDepthTooltipSaysWhatTheModeOffersOrWhyItIsFixed(mode: ColorMode) async throws {
        let expected = switch mode {
        case .bitmap: "Bitmap is always 1 bit."
        case .grayscale: "Bits per channel. Grayscale offers 8-bit, 16-bit, 32-bit."
        case .rgb: "Bits per channel. RGB Color offers 8-bit, 16-bit, 32-bit."
        case .cmyk: "Bits per channel. CMYK Color offers 8-bit, 16-bit."
        case .lab: "Bits per channel. Lab Color offers 8-bit, 16-bit."
        }
        let host = HostedDialog(BitDepthMenu(mode: mode, depth: .constant(mode.defaultDepth)))
        defer { host.close() }
        let menu = try await host.element("Bit depth") { $0.help == expected }
        #expect(menu.help == expected)
        #expect(menu.isEnabled == (mode != .bitmap))
    }

    // MARK: Fill

    @Test func solidFillDialogEnablesMaskFillAndDisablesPreserveTransparency() async throws {
        let session = fillSession(maskTarget: true)
        let host = HostedDialog(FillDialog().environment(session).environment(session.app))
        defer { host.close() }
        let preserve = try await host.element("Preserve transparency") { !$0.isEnabled }
        #expect(preserve.help == "Layer masks have no transparency to preserve.")
        #expect(!preserve.isOn)
        let ok = try await host.element("OK") { $0.isEnabled }
        #expect(ok.isEnabled)
    }

    @Test(arguments: [false, true])
    func contentAwareFillDialogStartsWithSamplingOff(_ maskTarget: Bool) async throws {
        let session = fillSession(maskTarget: maskTarget)
        let host = HostedDialog(FillDialog(contents: .contentAware).environment(session).environment(session.app))
        defer { host.close() }
        let help = maskTarget ? "Layer masks sample their own coverage." : "Sample the visible composite and write to the active layer."
        let sample = try await host.element("Sample All Layers") { $0.help == help && $0.isEnabled == !maskTarget }
        #expect(sample.help == help)
        #expect(sample.isEnabled == !maskTarget)
        #expect(!sample.isOn)
        let ok = try await host.element("OK") { $0.isEnabled }
        #expect(ok.isEnabled)
    }

    private func fillSession(maskTarget: Bool) -> EditorSession {
        _ = NSApplication.shared
        let app = AppModel()
        app.profileLibrary = ProfileLibrary(settings: ColorSettings(defaults: TestDefaults.make("fill-dialog")), files: [])
        var doc = ChromaCore.Document(size: Self.size, pixelFormat: .rgba8)
        if let id = doc.activeLayerID {
            doc.updateLayer(id) { $0.mask = LayerMask(size: Self.size) }
        }
        doc.selection = Selection(rect: IntRect(x: 4, y: 4, width: 8, height: 8), canvas: Self.size)
        let session = EditorSession(document: doc, name: "Fill", app: app)
        if maskTarget { session.paintTarget = .mask }
        return session
    }

    // MARK: Fixtures

    private static func session(_ mode: ColorMode, _ depth: BitDepth) throws -> EditorSession {
        EditorSession(document: try document(mode, depth), name: "Dialog state", app: AppModel())
    }

    /// One layer of native samples that fewer bits per channel can't hold.
    private static func document(_ mode: ColorMode, _ depth: BitDepth) throws -> ChromaCore.Document {
        let app = AppModel()
        let spec = NewDocumentSpec(size: size, colorMode: mode, bitDepth: depth)
        let session = mode == .cmyk ? try app.createInkDocument(spec, profile: .generic()) : app.createDocument(spec)
        var document = session.document
        try #require(document.colorMode == mode && document.bitDepth == depth)
        let id = try #require(document.layers.first?.id)
        if let format = document.inkFormat {
            document.updateLayer(id) { layer in
                _ = layer.withInks { raster in
                    raster.edit(area) { p, _ in
                        let code = UInt16((p.x * 2741 + p.y * 977) % Int(format.maximum))
                        return CMYKSample(ink: SIMD4(code, format.maximum - code, code / 2, code / 3), alpha: format.maximum)
                    }
                }
            }
            return document
        }
        document.updateLayer(id) { layer in
            _ = layer.withPixels { raster in
                let format = raster.surface.format
                _ = raster.surface.editTileBytes(at: TileCoord(x: 0, y: 0)) { bytes in
                    for y in 0..<size.height {
                        for x in 0..<size.width {
                            let t = Float((x * 7127 + y * 3191) % 65_521) / 65_521
                            let color: SIMD4<Float> = switch mode {
                            case .bitmap: t < 0.5 ? SIMD4(0, 0, 0, 1) : SIMD4(1, 1, 1, 1)
                            case .grayscale: SIMD4(t, t, t, 1)
                            default: SIMD4(t, 1 - t, t / 2, 1)
                            }
                            PixelConversion.write(color, to: bytes, at: y * Tile.size + x, format: format)
                        }
                    }
                    return true
                }
            }
        }
        return document
    }

    private static func tileBytes(_ document: ChromaCore.Document) throws -> [TileCoord: [UInt8]] {
        let layer = try #require(document.layers.first)
        if let inks = layer.inkRaster {
            let samples = (0..<size.height).flatMap { y in (0..<size.width).map { inks.sample(at: IntPoint(x: $0, y: y)) } }
            return [TileCoord(x: 0, y: 0): samples.flatMap { s in
                [s.ink.x, s.ink.y, s.ink.z, s.ink.w, s.alpha].flatMap { [UInt8($0 >> 8), UInt8($0 & 255)] }
            }]
        }
        return try #require(layer.raster).surface.tiles.mapValues { $0.withUnsafeBytes { Array($0) } }
    }

    private static func exported<T>(_ document: ChromaCore.Document, _ format: ExportFormat, sixteenBit: Bool = false,
                                    scale: Double = 1, embedProfile: Bool = true,
                                    _ read: (URL) throws -> T) throws -> T {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).\(format.fileExtension)")
        defer { try? FileManager.default.removeItem(at: url) }
        var options = ExportOptions()
        options.sixteenBit = sixteenBit
        if format == .exr { options.exrPrecision = sixteenBit ? .half : .full }
        options.scale = scale
        options.embedColorProfile = embedProfile
        try DocumentActions.exportDocument(document, format: format, options: options, to: url)
        return try read(url)
    }

    private static func bmpLayout(_ url: URL) throws -> (width: Int, bitsPerPixel: Int) {
        // ImageIO does not report dimensions or depth for a BMP with an embedded ICC.
        let header = try Data(contentsOf: url, options: .mappedIfSafe).prefix(54)
        try #require(header.count == 54 && header.prefix(2) == Data("BM".utf8))
        let width = header[18..<22].reversed().reduce(0) { ($0 << 8) | Int($1) }
        let bits = Int(header[28]) | Int(header[29]) << 8
        return (width, bits)
    }

    /// Bits per channel in the file, read from the file rather than through Chroma's own importers where it can be.
    private static func exportedBits(_ document: ChromaCore.Document, _ format: ExportFormat, sixteenBit: Bool) throws -> Int {
        try exported(document, format, sixteenBit: sixteenBit) { url in
            switch format {
            case .chroma: return try DocumentIO.read(from: url).bitDepth.rawValue
            case .psd:
                let header = try Data(contentsOf: url).prefix(26)
                return Int(header[22]) << 8 | Int(header[23])
            case .tiff: return try #require(bitsPerSample(Data(contentsOf: url)))
            case .bmp:
                let layout = try bmpLayout(url)
                try #require(layout.bitsPerPixel == 24)
                return layout.bitsPerPixel / 3
            case .hdr:
                let header = try Data(contentsOf: url).prefix(1024)
                try #require(header.range(of: Data("\nFORMAT=32-bit_rle_rgbe\n".utf8)) != nil)
                return 8 // RGBE stores three byte mantissas and a shared exponent.
            default:
                let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
                let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
                return try #require(properties[kCGImagePropertyDepth] as? Int)
            }
        }
    }
}

/// The first value of a TIFF's BitsPerSample field. ImageIO reports an unpacked depth for bilevel files.
private func bitsPerSample(_ file: Data) -> Int? {
    let bytes = [UInt8](file), little = bytes.first == UInt8(ascii: "I")
    func number(_ offset: Int, _ count: Int) -> Int? {
        guard offset >= 0, offset + count <= bytes.count else { return nil }
        let field = bytes[offset..<offset + count]
        return (little ? Array(field.reversed()) : Array(field)).reduce(0) { $0 << 8 | Int($1) }
    }
    guard let directory = number(4, 4), let entries = number(directory, 2) else { return nil }
    for entry in (0..<entries).map({ directory + 2 + $0 * 12 }) where number(entry, 2) == 258 {
        guard let count = number(entry + 4, 4) else { return nil }
        return count <= 2 ? number(entry + 8, 2) : number(entry + 8, 4).flatMap { number($0, 2) }
    }
    return nil
}

/// A view in an off-screen window, read through the accessibility tree: the labels, values, enabled states and help
/// tags the person gets. SwiftUI builds that tree only once an assistive client asks for it.
@MainActor private final class HostedDialog {
    struct Element {
        /// Its label, or the text a plain text element reads out as its value.
        var label: String
        var help: String
        var isEnabled: Bool
        var isOn: Bool
    }

    private let window: NSWindow
    private let host: NSView

    init(_ view: some View) {
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        window = NSWindow(contentRect: NSRect(origin: CGPoint(x: -6000, y: 0), size: host.frame.size), styleMask: [.titled],
                          backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        self.host = host
        AssistiveClient.begin(self)
        host.layoutSubtreeIfNeeded()
    }

    func close() {
        window.close()
        AssistiveClient.end(self)
    }

    var elements: [Element] {
        var found: [Element] = []
        // SwiftUI's nodes answer the accessibility methods without declaring the protocol.
        func visit(_ item: Any, _ level: Int) {
            guard level < 40, let node = item as? NSObject else { return }
            let methods = node as AnyObject
            let read = NSSelectorFromString("accessibilityValue")
            let value = node.responds(to: read) ? node.perform(read)?.takeUnretainedValue() : nil
            // A menu drawn in SwiftUI has its name as a title.
            let title = NSSelectorFromString("accessibilityTitle")
            let titled = node.responds(to: title) ? node.perform(title)?.takeUnretainedValue() : nil
            let names = [methods.accessibilityLabel?() ?? nil, titled as? String ?? (titled as? NSAttributedString)?.string]
            let label = names.compactMap(\.self).first { !$0.isEmpty } ?? ""
            found.append(Element(label: label.isEmpty ? value as? String ?? "" : label, help: (methods.accessibilityHelp?() ?? nil) ?? "",
                                 isEnabled: methods.isAccessibilityEnabled?() ?? false,
                                 isOn: (value as? NSNumber)?.boolValue ?? ((value as? String) == "On")))
            for child in (methods.accessibilityChildren?() ?? nil) ?? [] { visit(child, level + 1) }
        }
        visit(host, 0)
        return found
    }

    /// The element with `label`, once `settled` holds for it or after 5 seconds as it is, so a failure shows its state.
    func element(_ label: String, settled: (Element) -> Bool) async throws -> Element {
        for _ in 0..<250 {
            if let match = elements.first(where: { $0.label == label }), settled(match) { return match }
            try await Task.sleep(for: .milliseconds(20))
        }
        return try #require(elements.first { $0.label == label }, "\(elements)")
    }
}
