import ChromaCore
import ChromaIO
import ChromaTools
@testable import ChromaUI
import Foundation
import ImageIO
import Testing

@MainActor @Suite(.serialized) struct CMYKCommandAvailabilityTests {
    @Test func toolbarOptionsDriveNativeSelection() throws {
        let s = AppModel().createDocument(.init(size: .init(width: 36, height: 32), background: .transparent, colorMode: .cmyk))
        s.options.paint.brush.diameter = 19
        s.setActiveTool(.rectangularMarquee)
        s.setSelection(Selection(rect: .init(x: 0, y: 0, width: 2, height: 2), canvas: s.document.size), name: "First")
        SelectionModeControl.mode(for: s).wrappedValue = .add
        s.options.selection.marqueeStyle = .fixedSize
        s.options.selection.fixedWidth = 4
        s.options.selection.fixedHeight = 3
        #expect(OptionsBar.marqueeStyle(for: s) == .fixedSize)
        let event = ToolEvent(location: CGPoint(x: 12, y: 11), modifiers: .control)
        s.activeTool.mouseDown(event, s)
        s.activeTool.mouseUp(ToolEvent(location: CGPoint(x: 14, y: 13), modifiers: .control), s)
        #expect(s.document.selectionCoverage(0, 0) == 1)
        #expect(s.document.selectionCoverage(13, 12) == 1)
        #expect(s.document.selectionCoverage(18, 16) == 0)
        #expect(s.app.toolOptions.selection.mode == .replace)
    }

    @Test(arguments: CMYKFormat.allCases)
    func nativeLayerCapabilities(format: CMYKFormat) {
        for operation in [InkOperation.merge, .maskApplication] {
            #expect(operation.reason(mode: .cmyk, depth: format.depth) == nil)
            #expect(operation.reason(mode: .cmyk, depth: .thirtyTwo) == "Native CMYK requires 8 or 16 bits per channel.")
        }
        #expect(InkOperation.clipping.reason(mode: .cmyk, depth: format.depth) == "Clipping masks are unavailable for native CMYK plates.")
    }

    @Test func quickExportAvailabilityMatchesNativeWriter() throws {
        let encoders = CGImageDestinationCopyTypeIdentifiers() as? [String] ?? []
        for type in ExportFormat.allCases {
            #expect((type.unavailableReason(in: .cmyk) == nil) == [.chroma, .psd, .tiff, .jpeg].contains(type))
            let expected = switch type {
            case .avif: encoders.contains("public.avif")
            case .webp: encoders.contains("org.webmproject.webp")
            default: true
            }
            #expect((type.unavailableReason(in: .rgb) == nil) == expected)
        }
        let s = AppModel().createDocument(.init(size: .init(width: 2, height: 2), colorMode: .cmyk))
        let reason = try #require(ExportFormat.png.unavailableReason(in: .cmyk))
        DocumentActions.quickExportPNG(s)
        #expect(s.statusMessage == reason)
    }
}
