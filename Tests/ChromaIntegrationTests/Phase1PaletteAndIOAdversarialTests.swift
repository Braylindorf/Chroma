import ChromaCore
import ChromaIO
import ChromaRender
import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Foundation
import Testing

/// Independent adversarial tests for the phase-1 palette contract, three-layer capability gating across
/// every color mode and legal depth, cross-window tool/mode interaction, and `.chroma` round-trips of
/// color samplers and user slices (including independent binary header + manifest inspection).
@MainActor
@Suite(.serialized) struct Phase1PaletteAndIOAdversarialTests {
    static let phase1Tools: [ToolID] = [
        .singleRowMarquee, .singleColumnMarquee, .selectionBrush, .objectSelection,
        .colorSampler, .ruler, .slice, .sliceSelect,
        .healingBrush, .redEye, .patternStamp, .colorReplacement, .backgroundEraser, .magicEraser,
    ]

    static let legalModeDepths: [(ColorMode, BitDepth)] = [
        (.rgb, .eight), (.rgb, .sixteen), (.rgb, .thirtyTwo),
        (.grayscale, .eight), (.grayscale, .sixteen), (.grayscale, .thirtyTwo),
        (.lab, .eight), (.lab, .sixteen),
        (.bitmap, .one),
        (.cmyk, .eight), (.cmyk, .sixteen),
    ]

    private func makeSession(mode: ColorMode, depth: BitDepth, size: IntSize = IntSize(width: 64, height: 64),
                             app: AppModel = AppModel()) throws -> EditorSession {
        app.openWindow = nil
        if mode == .cmyk {
            let spec = NewDocumentSpec(name: "CMYK", size: size, colorMode: .cmyk, bitDepth: depth)
            return try app.createInkDocument(spec, profile: .generic())
        }
        let spec = NewDocumentSpec(name: "Doc", size: size, colorMode: mode, bitDepth: depth)
        return app.createDocument(spec)
    }

    // MARK: - Palette contract & three-layer gating

    @Test func phase1ToolsAreAllBuiltAndPresentInPaletteAndShortcuts() {
        for id in Self.phase1Tools {
            #expect(id.isBuilt, "\(id) must not be in ToolID.unbuilt")
            #expect(!ToolID.unbuilt.contains(id))
            #expect(ToolID.built.contains(id))
            #expect(id.group.tools.contains(id))
        }
        // Every group is in exactly one palette cluster, and every ToolID is in exactly one group.
        let clusteredGroups = ToolPalette.clusters.flatMap { $0 }
        #expect(Set(clusteredGroups).count == clusteredGroups.count)
        #expect(Set(clusteredGroups) == Set(ToolID.Group.allCases))
        let groupedTools = ToolID.Group.allCases.flatMap(\.tools)
        #expect(Set(groupedTools).count == groupedTools.count)
        #expect(Set(groupedTools) == Set(ToolID.allCases))
    }

    @Test func threeLayerGateMatchesAcrossAllModesAndLegalDepths() throws {
        for (mode, depth) in Self.legalModeDepths {
            let app = AppModel()
            let s = try makeSession(mode: mode, depth: depth, app: app)
            let baseHistory = s.history.entries.count
            for id in Self.phase1Tools + Array(ToolID.unbuilt) {
                let paletteReason = id.unavailableReason(mode: mode, depth: depth)
                app.activeToolID = .hand
                s.statusMessage = nil
                s.setActiveTool(id)

                if let paletteReason {
                    // Dispatch layer must refuse with the exact same reason.
                    #expect(app.activeToolID == .hand, "\(id) selected in \(mode)/\(depth)")
                    #expect(s.statusMessage == paletteReason,
                            "\(id) in \(mode)/\(depth): dispatch '\(s.statusMessage ?? "nil")' != palette '\(paletteReason)'")
                    // Engine layer: direct tool invocation must also refuse without mutating history.
                    s.statusMessage = nil
                    let directTool = mode == .cmyk ? ToolFactory.makeCMYK(id) : ToolFactory.make(id)
                    directTool.mouseDown(ToolEvent(location: CGPoint(x: 16, y: 16)), s)
                    directTool.mouseUp(ToolEvent(location: CGPoint(x: 16, y: 16)), s)
                    s.endPendingToolEdits()
                    #expect(s.history.entries.count == baseHistory, "\(id) mutated history in \(mode)/\(depth)")
                    #expect(s.statusMessage != nil && !s.statusMessage!.isEmpty,
                            "\(id) direct engine call gave no refusal message in \(mode)/\(depth)")
                    if id.isBuilt {
                        // Also verify raw ToolFactory.make(id) on CMYK does not silently edit CMYK.
                        s.statusMessage = nil
                        let rawTool = ToolFactory.make(id)
                        rawTool.mouseDown(ToolEvent(location: CGPoint(x: 16, y: 16)), s)
                        rawTool.mouseUp(ToolEvent(location: CGPoint(x: 16, y: 16)), s)
                        s.endPendingToolEdits()
                        #expect(s.history.entries.count == baseHistory, "raw \(id) mutated history in \(mode)/\(depth)")
                    }
                } else {
                    #expect(app.activeToolID == id, "\(id) should be selectable in \(mode)/\(depth)")
                    #expect(s.statusMessage == nil, "\(id) unexpected status in \(mode)/\(depth): \(s.statusMessage ?? "")")
                }
            }
        }
    }

    @Test func illegalCMYKDepthsAreRefusedByUnavailableReason() {
        for depth in [BitDepth.one, BitDepth.thirtyTwo] {
            for id in Self.phase1Tools {
                let reason = id.unavailableReason(mode: .cmyk, depth: depth)
                #expect(reason != nil, "\(id) should be refused for illegal CMYK/\(depth)")
            }
        }
    }

    @Test func shortcutCyclingSkipsUnavailableAndUnbuiltToolsInEveryMode() throws {
        for (mode, depth) in Self.legalModeDepths {
            let app = AppModel()
            let s = try makeSession(mode: mode, depth: depth, app: app)
            for group in ToolID.Group.allCases {
                let expected = group.tools.filter { $0.unavailableReason(mode: mode, depth: depth) == nil }
                app.activeToolID = .hand
                s.statusMessage = nil
                let handled = s.selectTool(forShortcut: group.shortcut, cycle: false)
                #expect(handled)
                if expected.isEmpty {
                    #expect(app.activeToolID == .hand)
                    #expect(s.statusMessage != nil, "empty slot \(group) in \(mode)/\(depth) must explain why")
                } else {
                    var seen: [ToolID] = [app.activeToolID]
                    #expect(expected.contains(app.activeToolID))
                    for _ in 1..<expected.count {
                        #expect(s.selectTool(forShortcut: group.shortcut, cycle: true))
                        seen.append(app.activeToolID)
                    }
                    #expect(Set(seen) == Set(expected), "slot \(group) in \(mode)/\(depth) visited \(seen) vs \(expected)")
                }
            }
        }
    }

    @Test func crossWindowModeSwitchBlocksToolIncompatibleWithTargetWindow() throws {
        let app = AppModel()
        let rgb = try makeSession(mode: .rgb, depth: .eight, app: app)
        let gray = try makeSession(mode: .grayscale, depth: .eight, app: app)
        let cmyk = try makeSession(mode: .cmyk, depth: .eight, app: app)

        // Select Red Eye and Color Replacement in RGB window, then click in Grayscale and CMYK windows.
        for toolID in [ToolID.redEye, .colorReplacement] {
            rgb.setActiveTool(toolID)
            #expect(app.activeToolID == toolID)
            for other in [gray, cmyk] {
                let historyBefore = other.history.entries.count
                other.statusMessage = nil
                let t = other.activeTool
                t.mouseDown(ToolEvent(location: CGPoint(x: 20, y: 20)), other)
                t.mouseDragged(ToolEvent(location: CGPoint(x: 30, y: 30)), other)
                t.mouseUp(ToolEvent(location: CGPoint(x: 30, y: 30)), other)
                other.endPendingToolEdits()
                #expect(other.history.entries.count == historyBefore)
                #expect(other.statusMessage == toolID.unavailableReason(mode: other.document.colorMode, depth: other.document.bitDepth))
            }
        }

        // Select Healing Brush / Pattern Stamp / Background Eraser / Magic Eraser in RGB, click in CMYK.
        for toolID in [ToolID.healingBrush, .patternStamp, .backgroundEraser, .magicEraser] {
            rgb.setActiveTool(toolID)
            let historyBefore = cmyk.history.entries.count
            cmyk.statusMessage = nil
            let t = cmyk.activeTool
            t.mouseDown(ToolEvent(location: CGPoint(x: 20, y: 20)), cmyk)
            t.mouseUp(ToolEvent(location: CGPoint(x: 20, y: 20)), cmyk)
            cmyk.endPendingToolEdits()
            #expect(cmyk.history.entries.count == historyBefore)
            #expect(cmyk.statusMessage == toolID.unavailableReason(mode: .cmyk, depth: .eight))
        }
    }

    @Test func brushKeyboardShortcutsCoverPhase1BrushTools() throws {
        let app = AppModel()
        let s = try makeSession(mode: .rgb, depth: .eight, app: app)

        // [ / ] for size on every brush-like phase-1 tool.
        for toolID in [ToolID.healingBrush, .patternStamp, .colorReplacement, .backgroundEraser] {
            s.setActiveTool(toolID)
            let kp = try #require(EditorSession.brushKeyPath(for: toolID))
            let beforeSize = s.options[keyPath: kp].diameter
            s.stepBrushSize(up: true)
            #expect(s.options[keyPath: kp].diameter > beforeSize, "stepBrushSize up failed for \(toolID)")
            s.stepBrushSize(up: false)
            #expect(s.options[keyPath: kp].diameter == beforeSize, "stepBrushSize down failed for \(toolID)")

            s.options[keyPath: kp].hardness = 0.5
            s.stepBrushHardness(up: true)
            #expect(s.options[keyPath: kp].hardness > 0.5, "stepBrushHardness up failed for \(toolID)")
            s.stepBrushHardness(up: false)
            #expect(s.options[keyPath: kp].hardness == 0.5, "stepBrushHardness down failed for \(toolID)")
        }

        // Selection Brush: [ / ] steps size, Shift-[ / Shift-] should step hardness.
        s.setActiveTool(.selectionBrush)
        let beforeSelSize = s.options.selection.selectionBrushDiameter
        s.stepBrushSize(up: true)
        #expect(s.options.selection.selectionBrushDiameter > beforeSelSize)
        s.options.selection.selectionBrushHardness = 0.5
        s.stepBrushHardness(up: true)
        #expect(s.options.selection.selectionBrushHardness > 0.5,
                "Shift-] should increase Selection Brush hardness (was \(s.options.selection.selectionBrushHardness))")

        // Magic Eraser: digit quick opacity should adjust magicEraserOpacity rather than layer opacity.
        s.setActiveTool(.magicEraser)
        let layerOpacityBefore = s.document.activeLayer?.opacity ?? 1
        s.options.paint.magicEraserOpacity = 1.0
        s.setQuickOpacity(0.5)
        #expect(abs(s.options.paint.magicEraserOpacity - 0.5) < 0.01,
                "Quick opacity for Magic Eraser should set magicEraserOpacity, not layer opacity")
        #expect(s.document.activeLayer?.opacity == layerOpacityBefore)
    }

    // MARK: - Independent .chroma binary container + JSON manifest parser

    /// Parses the `.chroma` 36-byte big-endian header and extracts raw manifest JSON without Chroma's decoder.
    private func parseChromaHeaderAndManifest(_ data: Data) throws -> (major: UInt16, minor: UInt16, manifestOffset: Int, manifestJSON: Data, trailingDirectory: Data) {
        #expect(data.count >= 36)
        let magic = Data([0x43, 0x48, 0x52, 0x4f, 0x4d, 0x41, 0x0d, 0x0a])
        #expect(data.prefix(8) == magic)
        func u16(_ offset: Int) -> UInt16 {
            UInt16(data[offset]) << 8 | UInt16(data[offset + 1])
        }
        func u64(_ offset: Int) -> UInt64 {
            var v: UInt64 = 0
            for i in 0..<8 { v = (v << 8) | UInt64(data[offset + i]) }
            return v
        }
        let major = u16(8)
        let minor = u16(10)
        let manifestOffset = Int(u64(12))
        let manifestSize = Int(u64(20))
        let manifestEnd = manifestOffset + manifestSize
        #expect(manifestOffset >= 36 && manifestEnd <= data.count)
        return (major, minor, manifestOffset, data.subdata(in: manifestOffset..<manifestEnd), data.subdata(in: manifestEnd..<data.count))
    }

    /// Rebuilds a `.chroma` binary blob with a modified manifest JSON (updating manifest length in the header).
    private func rebuildChroma(_ original: Data, newManifestJSON: Data, overrideMinor: UInt16? = nil) throws -> Data {
        let parsed = try parseChromaHeaderAndManifest(original)
        var out = original.subdata(in: 0..<parsed.manifestOffset)
        if let minor = overrideMinor {
            out[10] = UInt8(minor >> 8)
            out[11] = UInt8(minor & 0xFF)
        }
        var len = UInt64(newManifestJSON.count).bigEndian
        withUnsafeBytes(of: &len) { bytes in
            out.replaceSubrange(20..<28, with: bytes)
        }
        out.append(newManifestJSON)
        out.append(parsed.trailingDirectory)
        return out
    }

    @Test func chromaManifestOmitsSamplerAndSliceFieldsWhenEmptyAcrossAllModes() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("chroma-adv-io-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        for (mode, depth) in Self.legalModeDepths {
            let s = try makeSession(mode: mode, depth: depth)
            let url = dir.appendingPathComponent("empty-\(mode.rawValue)-\(depth.rawValue).chroma")
            try DocumentIO.writeNative(s.document, to: url)
            let data = try Data(contentsOf: url)
            let parsed = try parseChromaHeaderAndManifest(data)
            let obj = try #require(try JSONSerialization.jsonObject(with: parsed.manifestJSON) as? [String: Any])
            #expect(obj["colorSamplers"] == nil, "colorSamplers must be absent when empty in \(mode)/\(depth)")
            #expect(obj["slices"] == nil, "slices must be absent when empty in \(mode)/\(depth)")
        }
    }

    @Test func chromaRoundTripsSamplersAndSlicesAcrossAllModesAndDepths() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("chroma-adv-rt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let samplers = [
            ColorSampler(at: CGPoint(x: 0.5, y: 0.5)),
            ColorSampler(at: CGPoint(x: 31.5, y: 17.5)),
            ColorSampler(at: CGPoint(x: 63.5, y: 63.5)),
        ]
        let slices = [
            Slice(rect: IntRect(x: 10, y: 20, width: 30, height: 15), name: "hero"),
            Slice(rect: IntRect(x: 0, y: 0, width: 12, height: 12), name: nil),
            Slice(rect: IntRect(x: 5, y: 20, width: 10, height: 10), name: "badge"),
        ]

        for (mode, depth) in Self.legalModeDepths {
            let s = try makeSession(mode: mode, depth: depth)
            s.document.colorSamplers = samplers
            s.document.slices = slices
            let url = dir.appendingPathComponent("full-\(mode.rawValue)-\(depth.rawValue).chroma")
            try DocumentIO.writeNative(s.document, to: url)

            // Independent manifest check: fields exist in JSON.
            let raw = try Data(contentsOf: url)
            let parsed = try parseChromaHeaderAndManifest(raw)
            let obj = try #require(try JSONSerialization.jsonObject(with: parsed.manifestJSON) as? [String: Any])
            #expect((obj["colorSamplers"] as? [Any])?.count == 3)
            #expect((obj["slices"] as? [Any])?.count == 3)

            // Round-trip through DocumentIO.read preserves exact IDs, order, coordinates, rects, names.
            let reopened = try DocumentIO.read(from: url)
            #expect(reopened.colorSamplers == samplers, "samplers mismatch in \(mode)/\(depth)")
            #expect(reopened.slices == slices, "slices mismatch in \(mode)/\(depth)")
        }
    }

    @Test func chromaOldFilesWithoutNewFieldsOpenAndCorruptAnnotationsAreSanitized() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("chroma-adv-old-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let s = try makeSession(mode: .rgb, depth: .eight, size: IntSize(width: 50, height: 40))
        let baseURL = dir.appendingPathComponent("base.chroma")
        try DocumentIO.writeNative(s.document, to: baseURL)
        let baseData = try Data(contentsOf: baseURL)
        let parsed = try parseChromaHeaderAndManifest(baseData)
        var obj = try #require(try JSONSerialization.jsonObject(with: parsed.manifestJSON) as? [String: Any])
        obj.removeValue(forKey: "colorSamplers")
        obj.removeValue(forKey: "slices")
        var legacy = obj
        legacy.removeValue(forKey: "workingICC")
        legacy["colorProfile"] = ColorProfile.sRGB.rawValue
        let strippedJSON = try JSONSerialization.data(withJSONObject: legacy)

        // Old minor 2 file without colorSamplers / slices keys opens cleanly.
        let legacyURL = dir.appendingPathComponent("legacy-v12.chroma")
        try rebuildChroma(baseData, newManifestJSON: strippedJSON, overrideMinor: 2).write(to: legacyURL)
        let legacyDoc = try DocumentIO.read(from: legacyURL)
        #expect(legacyDoc.colorSamplers.isEmpty)
        #expect(legacyDoc.slices.isEmpty)

        // Inject adversarial annotations: 14 samplers (limit 10), off-canvas, negative, NaN, +Inf;
        // slices partially outside, completely outside, zero width, negative height.
        var badSamplers: [[String: Any]] = []
        badSamplers.append(["id": UUID().uuidString, "x": -1.5, "y": 5.5])
        badSamplers.append(["id": UUID().uuidString, "x": 50.0, "y": 5.5])
        badSamplers.append(["id": UUID().uuidString, "x": "NaN", "y": 5.5])
        badSamplers.append(["id": UUID().uuidString, "x": "+Inf", "y": 5.5])
        for i in 0..<12 {
            badSamplers.append(["id": UUID().uuidString, "x": Double(i) + 0.5, "y": 10.5])
        }
        let clippedID = UUID()
        let badSlices: [[String: Any]] = [
            ["id": clippedID.uuidString, "rect": ["x": -10, "y": 30, "width": 25, "height": 20], "name": "clipped"],
            ["id": UUID().uuidString, "rect": ["x": 60, "y": 60, "width": 10, "height": 10]],
            ["id": UUID().uuidString, "rect": ["x": 5, "y": 5, "width": 0, "height": 10]],
            ["id": UUID().uuidString, "rect": ["x": 5, "y": 5, "width": 10, "height": -5]],
        ]
        obj["colorSamplers"] = badSamplers
        obj["slices"] = badSlices
        let adversarialJSON = try JSONSerialization.data(withJSONObject: obj)
        let badURL = dir.appendingPathComponent("adversarial.chroma")
        try rebuildChroma(baseData, newManifestJSON: adversarialJSON).write(to: badURL)

        let sanitized = try DocumentIO.read(from: badURL)
        #expect(sanitized.colorSamplers.count == ColorSampler.limit)
        #expect(sanitized.colorSamplers.allSatisfy { sanitized.bounds.cgRect.contains($0.location) })
        #expect(sanitized.slices.count == 1)
        #expect(sanitized.slices[0].id == clippedID)
        #expect(sanitized.slices[0].rect == IntRect(x: 0, y: 30, width: 15, height: 10))
        #expect(sanitized.slices[0].name == "clipped")
    }
}
