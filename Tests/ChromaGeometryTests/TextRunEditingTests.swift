import AppKit
import ChromaCore
@testable import ChromaTestSupport
import ChromaTools
import Foundation
import Testing
@testable import ChromaUI

@MainActor
struct TextRunEditingTests {
    @Test func inlineTypingAndWholeLayerEditsKeepOverridesThroughUndo() throws {
        _ = NSApplication.shared
        let defaults = TestDefaults.make("text-run-editing")
        let app = AppModel(swatchDefaults: defaults)
        app.profileLibrary = ProfileLibrary(settings: ColorSettings(defaults: defaults), files: [])
        var document = Document(size: .init(width: 240, height: 160), pixelFormat: .rgba16u)
        let text = TextContent(string: "ABC", fontSize: 28)
            .applyingCharacterStyle(.init(fontSize: 42, isUnderlined: true, baselineShift: 4),
                                    to: NSRange(location: 1, length: 1))
        let raster = TextRenderer.render(text, colorSpace: document.colorSpace, format: document.pixelFormat)
        var layer = Layer(name: "Editable", content: .text(text, rendered: raster))
        layer.mask = LayerMask(size: document.size)
        document.layers = [layer]
        document.setActiveLayer(layer.id)
        let session = EditorSession(document: document, name: "Character styles", app: app, viewDefaults: defaults)
        session.beginTextEditing(layerID: layer.id)
        let host = NSView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        let editor = InlineTextEditorController(session: session, layerID: layer.id, hostView: host)
        defer { session.endTextEditing(commit: false) }

        editor.setSelection(anchor: 2, head: 2)
        editor.insert("😀")
        #expect(editor.text.string == "AB😀C")
        #expect(editor.text.runs.first?.range == NSRange(location: 1, length: 3))
        editor.selectAll()
        session.restyleEditedCharacter(.init(fontSize: text.fontSize))
        #expect(editor.text.runs.first?.style.fontSize == nil)
        #expect(editor.text.runs.first?.style.baselineShift == 4)
        #expect(editor.text.runs.first?.style.isUnderlined == true)
        editor.undo()
        #expect(editor.text.runs.first?.style.fontSize == 42)
        editor.redo()
        let edited = editor.text
        session.restyleEditedCharacter(.init(fontSize: text.fontSize))
        #expect(editor.text == edited)
        session.endTextEditing(commit: true)
        #expect(session.committedDocument.activeLayer?.mask?.bounds == layer.mask?.bounds)
        session.undo()
        guard case .text(let restored, _)? = session.document.activeLayer?.content else {
            Issue.record("Undo did not restore the text layer")
            return
        }
        #expect(restored == text)
        session.redo()
        guard case .text(let redone, _)? = session.document.activeLayer?.content else {
            Issue.record("Redo did not restore the text edit")
            return
        }
        #expect(redone == edited)
    }

    @Test func imageResizeAndProfileConversionPreserveCharacterStyles() throws {
        var document = Document(size: .init(width: 120, height: 90), pixelFormat: .rgba32f)
        let red = RGBA(r: 0.8, g: 0.2, b: 0.1)
        let text = TextContent(string: "AB", fontSize: 20)
            .applyingCharacterStyle(.init(fontSize: 32, color: red, baselineShift: -5),
                                    to: NSRange(location: 1, length: 1))
        let raster = TextRenderer.render(text, colorSpace: document.colorSpace, format: document.pixelFormat)
        let layer = Layer(name: "Text", content: .text(text, rendered: raster))
        let fill = Layer(name: "Reference", content: .solidColor(red))
        document.layers = [layer, fill]
        let resized = ImageOps.resizeImage(document, to: .init(width: 240, height: 180), interpolation: .bilinear)
        guard case .text(let larger, _)? = resized.layer(layer.id)?.content else {
            Issue.record("Image Size lost the editable text")
            return
        }
        #expect(larger.fontSize == 40)
        #expect(larger.runs.first?.style.fontSize == 64)
        #expect(larger.runs.first?.style.baselineShift == -10)
        let space = try #require(CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3))
        let icc = try #require(space.copyICCData())
        let profile = try WorkingColorProfile(bytes: icc as Data, origin: .assigned)
        let rgb = try resized.convertingRGBProfile(to: profile)
        guard case .text(let converted, _)? = rgb.layer(layer.id)?.content,
              case .solidColor(let reference)? = rgb.layer(fill.id)?.content else {
            Issue.record("Profile conversion lost an editable layer")
            return
        }
        #expect(converted.runs.first?.style.color == reference)
        #expect(reference != red)
        var gray = rgb
        gray.convertColorMode(to: .grayscale, depth: .sixteen)
        guard case .text(let neutral, _)? = gray.layer(layer.id)?.content,
              case .solidColor(let grayReference)? = gray.layer(fill.id)?.content else {
            Issue.record("Grayscale conversion lost an editable layer")
            return
        }
        #expect(gray.colorMode == .grayscale && gray.bitDepth == .sixteen)
        #expect(neutral.runs.first?.style.color == grayReference)
        #expect(grayReference.r == grayReference.g && grayReference.g == grayReference.b)
        #expect(neutral.runs.first?.style.baselineShift == -10)
    }
}
