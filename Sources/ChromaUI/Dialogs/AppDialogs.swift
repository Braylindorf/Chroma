// File ▸ Export and About.
import AppKit
import ChromaCore
import ChromaIO
import ChromaTools
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Export

/// The higher-precision switch for a format and document, with the reason when the depth is fixed.
struct ExportDepth: Equatable {
    /// Whether the format’s higher-precision option is selected.
    var isSixteenBit: Bool
    /// Why the switch can't change the file. Nil when it can.
    var fixedReason: String?

    /// `depth` is the document's, and `requested` is what the person last chose for a format that offers the choice.
    init(_ format: ExportFormat, depth: BitDepth, requested: Bool) {
        // TIFF and PSD widen 8 bits on request and otherwise keep the document's depth.
        let keepsDepth = format == .chroma || (depth != .eight && (format == .tiff || format == .psd))
        if format == .exr {
            isSixteenBit = requested
            fixedReason = nil
        } else if format == .hdr {
            isSixteenBit = false
            fixedReason = "Radiance uses RGBE with a shared exponent."
        } else if keepsDepth {
            isSixteenBit = depth == .sixteen
            fixedReason = "\(format.displayName) keeps this document's \(depth.rawValue) bit\(depth == .one ? "" : "s") per channel."
        } else if format == .png || format == .tiff || format == .psd || format == .avif {
            isSixteenBit = requested
            fixedReason = nil
        } else {
            isSixteenBit = false
            fixedReason = "\(format.displayName) exports at 8 bits per channel."
        }
    }
}

extension ExportFormat {
    /// Why Scale can't change the file. Nil when it can.
    func scaleReason(in mode: ColorMode) -> String? {
        if isLayered { return "\(displayName) saves at full size." }
        return mode == .cmyk ? "CMYK documents export at full size." : nil
    }
}

struct ExportDialog: View {
    @Environment(EditorSession.self) private var session
    @Environment(\.closeDialog) private var close
    @State private var format: ExportFormat
    @State private var quality = 90.0
    @State private var scale = 100.0
    @State private var sixteenBit = false
    @State private var exrHalf: Bool?
    @State private var embedProfile = true
    @State private var includeLocation = false
    @State private var error: String?
    @State private var isExporting = false

    init(initialFormat: ExportFormat = .png) {
        _format = State(initialValue: initialFormat)
    }

    var body: some View {
        let doc = session.snapshot
        let exact = session.menuFacts.exact16Reason != nil
        let depth = ExportDepth(format, depth: doc.bitDepth, requested: format == .exr ? (exrHalf ?? (doc.bitDepth != .thirtyTwo)) : sixteenBit)
        let profileReason = format.profileReason(for: doc)
        let profileValue = format.fixedProfileSetting(for: doc)
        let outputScale = format.scaleReason(in: doc.colorMode) == nil ? scale : 100
        let w = max(1, Int((Double(doc.size.width) * outputScale / 100).rounded()))
        let h = max(1, Int((Double(doc.size.height) * outputScale / 100).rounded()))
        DialogFrame(title: "Export", okTitle: "Export…", okDisabledReason: format.unavailableReason(in: doc.colorMode, size: doc.size), width: 400, onOK: export, onCancel: { close() }) {
            VStack(alignment: .leading, spacing: Theme.space3) {
                ChromaMenuPicker(label: "Format", selection: $format) {
                    ForEach(ExportFormat.allCases.filter { $0.unavailableReason(in: doc.colorMode) == nil }) { Text($0.displayName).tag($0) }
                }
                NumericSliderRow(label: "Quality", value: $quality, range: 0...100, unit: "%",
                                 help: "Higher quality preserves more detail and makes a larger file.")
                    .disabled(because: format.supportsQuality ? nil : "\(format.displayName) has no quality setting.")
                NumericSliderRow(label: "Scale", value: $scale, range: 1...400, unit: "%", scale: .power(1.5))
                    .disabled(because: format.scaleReason(in: doc.colorMode))
                if format == .exr {
                    Toggle("Half float (16 bits per channel)", isOn: Binding(get: { depth.isSixteenBit }, set: { exrHalf = $0 }))
                        .toggleStyle(.chroma)
                        .help("Turn off to export full float (32 bits per channel).")
                } else if format == .avif {
                    Toggle("10 bits per color channel", isOn: $sixteenBit)
                        .toggleStyle(.chroma)
                        .help("AVIF uses 8-bit transparency. Turn off to export 8-bit color.")
                } else {
                    Toggle("16 bits per channel", isOn: Binding(get: { depth.isSixteenBit }, set: { sixteenBit = $0 }))
                        .toggleStyle(.chroma)
                        .disabled(because: depth.fixedReason)
                }
                if format == .tiff {
                    ChromaMenuPicker(label: "TIFF compression",
                                     selection: Binding(get: { session.app.preferences.tiffCompression },
                                                        set: { session.app.preferences.tiffCompression = $0 })) {
                        ForEach(TIFFCompression.allCases, id: \.self) { Text($0.displayName).tag($0) }
                    }
                    .help("Choose how TIFF pixel data is stored. LZW and ZIP preserve all sample values.")
                }
                Toggle(format.isHDR ? "Include RGB chromaticities" : "Embed color profile",
                       isOn: Binding(get: { profileValue ?? embedProfile }, set: { embedProfile = $0 }))
                    .toggleStyle(.chroma)
                    .help(profileReason ?? (format == .avif ? "Turn off to use sRGB coding." : "Include the color profile for the exported pixels."))
                    .disabled(because: profileReason)
                if let profileReason, profileValue == false || format.isHDR {
                    Text(profileReason).font(Theme.textLabel).foregroundStyle(Theme.muted)
                }
                metadataControls
                FactRow(label: "Output", value: format.isLayered ? "\(doc.size.width) × \(doc.size.height) px, with layers"
                                                                  : "\(w) × \(h) px")
                if !format.supportsTransparency {
                    let help = "\(format.displayName) has no transparency. Transparent areas export over white."
                    Text(help).font(Theme.textLabel).foregroundStyle(Theme.muted).help(help)
                }
                if let error { InlineError(text: error) }
            }
        }
        .onAppear {
            if exact {
                if format == .png { format = session.quickPNGReason == nil ? .png : .chroma }
                sixteenBit = true
            } else if doc.colorMode == .cmyk {
                if format.unavailableReason(in: doc.colorMode) != nil { format = .tiff }
                sixteenBit = doc.bitDepth == .sixteen
            }
        }
        .disabled(isExporting)
        .interactiveDismissDisabled(isExporting)
        .onChange(of: format) { _, _ in error = nil }
    }

    private var metadataControls: some View {
        let preferences = session.app.preferences
        let reason = format.metadataUnavailableReason
        let locationReason = reason ?? (preferences.exportMetadata == .all ? nil : "Choose All metadata to include location.")
        return Group {
            ChromaMenuPicker(label: "Metadata",
                             selection: Binding(get: { reason == nil ? preferences.exportMetadata : .none },
                                                set: { preferences.exportMetadata = $0 })) {
                ForEach(ExportMetadata.allCases) { Text($0.displayName).tag($0) }
            }
            .help(reason ?? "Choose which photo details to share.")
            .disabled(because: reason)
            Toggle("Include location", isOn: Binding(get: { locationReason == nil && includeLocation },
                                                     set: { includeLocation = $0 }))
                .toggleStyle(.chroma)
                .help(locationReason ?? "Include GPS coordinates and other location tags in this export.")
                .disabled(because: locationReason)
        }
    }

    private func export() {
        let snapshot = session.snapshot
        if let reason = format.unavailableReason(in: snapshot.colorMode, size: snapshot.size) {
            error = reason
            return
        }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(session.displayName).\(format.fileExtension)"
        if let t = format == .chroma ? DocumentIO.chromaType
            : format.imageIODestinationType ?? UTType(filenameExtension: format.fileExtension) {
            panel.allowedContentTypes = [t]
        }
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url?.resolvingSymlinksInPath() else { return }
        var opts = ExportOptions()
        opts.quality = quality / 100
        opts.scale = format.scaleReason(in: snapshot.colorMode) == nil ? scale / 100 : 1
        opts.tiffCompression = session.app.preferences.tiffCompression
        session.app.preferences.share(in: &opts, includingLocation: includeLocation)
        opts.sixteenBit = ExportDepth(format, depth: snapshot.bitDepth, requested: sixteenBit).isSixteenBit
        if format == .exr { opts.exrPrecision = (exrHalf ?? (snapshot.bitDepth != .thirtyTwo)) ? .half : .full }
        opts.embedColorProfile = format.fixedProfileSetting(for: snapshot) ?? embedProfile
        opts.labConversion = session.app.colorSettings.conversion
        let format = self.format
        let options = opts
        isExporting = true
        error = nil
        session.showMessage("Exporting “\(url.lastPathComponent)”…")
        session.afterPendingToolEdits {
            let doc = session.document
            let export = DocumentActions.export(from: session, to: [url], format: format) {
                try DocumentActions.exportDocument(doc, format: format, options: options, to: url)
            }
            Task {
                let result = await export.value
                isExporting = false
                switch result {
                case .success:
                    session.showMessage("Exported “\(url.lastPathComponent)”")
                    close()
                case .failure(is DocumentActions.WriteCancelled):
                    session.showMessage("“\(url.lastPathComponent)” wasn't exported")
                case .failure(let failure):
                    session.showMessage("Couldn't export “\(url.lastPathComponent)”")
                    error = failure.localizedDescription
                }
            }
        }
    }
}

// MARK: - About

struct AboutDialog: View {
    var body: some View {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = info?["CFBundleVersion"] as? String
        InfoDialogFrame(title: "About Chroma", width: 340) {
            HStack(spacing: Theme.space3) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 64, height: 64).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Theme.space1) {
                    Text("Chroma").font(Theme.textTitle)
                    Text("Version \(version)" + (build.map { " (\($0))" } ?? "")).font(Theme.textData).foregroundStyle(Theme.muted)
                    Text("An image editor made for Apple silicon.").font(Theme.textBody).foregroundStyle(Theme.fg)
                }
            }
        }
    }
}
