import ChromaCore
import ChromaIO
import ChromaRender
import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Foundation
import Testing

/// Independent adversarial tests for:
/// 1. Palette contract, three-layer capability gating & keyboard shortcuts across all phase-2/3/4 tools
///    and every color mode/depth (including cross-window mode switching).
/// 2. `.chroma` round-trips of paths, slices, color samplers and artboards (old files open, new fields absent
///    when empty, damaged manifests rejected cleanly without crashing).
/// 3. PSD and PSB round-trips of paths, Unicode `pths` names, active path selection, slices, color samplers
///    and artboards (absent when empty, damaged optional resources never crash and adjacent resources recover).
@MainActor
@Suite(.serialized) struct Phase234FileRoundTripAndGatingAdversarialTests {
    static let phase234Tools: [ToolID] = [
        .pen, .freeformPen, .curvaturePen, .addAnchorPoint, .deleteAnchorPoint, .convertPoint,
        .pathSelection, .directSelection,
        .mixerBrush, .magneticLasso, .perspectiveCrop,
        .remove, .patch, .contentAwareMove,
        .artboard,
    ]

    static let legalModeDepths: [(ColorMode, BitDepth)] = [
        (.rgb, .eight), (.rgb, .sixteen), (.rgb, .thirtyTwo),
        (.grayscale, .eight), (.grayscale, .sixteen), (.grayscale, .thirtyTwo),
        (.lab, .eight), (.lab, .sixteen),
        (.bitmap, .one),
        (.cmyk, .eight), (.cmyk, .sixteen),
    ]

    private func makeSession(mode: ColorMode = .rgb, depth: BitDepth = .eight,
                             size: IntSize = IntSize(width: 64, height: 64),
                             app: AppModel = AppModel()) throws -> EditorSession {
        app.openWindow = nil
        if mode == .cmyk {
            return try app.createInkDocument(NewDocumentSpec(name: "CMYK", size: size, colorMode: .cmyk, bitDepth: depth),
                                             profile: .generic())
        }
        return app.createDocument(NewDocumentSpec(name: "Doc", size: size, colorMode: mode, bitDepth: depth))
    }

    // MARK: - Three-layer gating matrix, shortcuts & cross-window mode switch

    @Test func allToolsAreBuiltAndThreeLayerGateMatchesAcrossAllModesAndDepths() throws {
        #expect(ToolID.unbuilt.isEmpty, "All palette tools should now be built")
        for (mode, depth) in Self.legalModeDepths {
            let app = AppModel()
            let s = try makeSession(mode: mode, depth: depth, app: app)
            let baseHistory = s.history.entries.count
            for id in Self.phase234Tools {
                let paletteReason = id.unavailableReason(mode: mode, depth: depth)
                app.activeToolID = .hand
                s.statusMessage = nil
                s.setActiveTool(id)

                if let paletteReason {
                    #expect(app.activeToolID == .hand, "\(id) should not activate in \(mode)/\(depth)")
                    #expect(s.statusMessage == paletteReason,
                            "\(id) in \(mode)/\(depth): dispatch '\(s.statusMessage ?? "nil")' != palette '\(paletteReason)'")
                    // Engine layer via CMYK/normal factory must refuse with a message and zero history change.
                    s.statusMessage = nil
                    let tool = mode == .cmyk ? ToolFactory.makeCMYK(id) : ToolFactory.make(id)
                    tool.mouseDown(ToolEvent(location: CGPoint(x: 16, y: 16)), s)
                    tool.mouseDragged(ToolEvent(location: CGPoint(x: 32, y: 32)), s)
                    tool.mouseUp(ToolEvent(location: CGPoint(x: 32, y: 32)), s)
                    s.endPendingToolEdits()
                    #expect(s.history.entries.count == baseHistory, "\(id) mutated history in \(mode)/\(depth)")
                    #expect(s.statusMessage != nil && !s.statusMessage!.isEmpty,
                            "\(id) direct engine call gave no message in \(mode)/\(depth)")
                    // Also check raw ToolFactory.make(id) on CMYK does not silently mutate CMYK!
                    if mode == .cmyk {
                        s.statusMessage = nil
                        let raw = ToolFactory.make(id)
                        raw.mouseDown(ToolEvent(location: CGPoint(x: 16, y: 16)), s)
                        raw.mouseDragged(ToolEvent(location: CGPoint(x: 32, y: 32)), s)
                        raw.mouseUp(ToolEvent(location: CGPoint(x: 32, y: 32)), s)
                        s.endPendingToolEdits()
                        #expect(s.history.entries.count == baseHistory, "raw \(id) mutated CMYK history")
                    }
                } else {
                    #expect(app.activeToolID == id, "\(id) should activate in \(mode)/\(depth)")
                    #expect(s.statusMessage == nil)
                }
            }
        }
    }

    @Test func crossWindowModeSwitchAndBrushShortcutsForPhase234() throws {
        let app = AppModel()
        let rgb = try makeSession(mode: .rgb, depth: .eight, app: app)
        let cmyk = try makeSession(mode: .cmyk, depth: .eight, app: app)

        // Select RGB-only phase-2/3/4 tools in RGB window, then click in CMYK window.
        for toolID in [ToolID.mixerBrush, .perspectiveCrop, .remove, .patch, .contentAwareMove, .artboard] {
            rgb.setActiveTool(toolID)
            #expect(app.activeToolID == toolID)
            let hBefore = cmyk.history.entries.count
            cmyk.statusMessage = nil
            let t = cmyk.activeTool
            t.mouseDown(ToolEvent(location: CGPoint(x: 16, y: 16)), cmyk)
            t.mouseDragged(ToolEvent(location: CGPoint(x: 32, y: 32)), cmyk)
            t.mouseUp(ToolEvent(location: CGPoint(x: 32, y: 32)), cmyk)
            cmyk.endPendingToolEdits()
            #expect(cmyk.history.entries.count == hBefore)
            #expect(cmyk.statusMessage == toolID.unavailableReason(mode: .cmyk, depth: .eight))
        }

        // [ / ] shortcuts work on Mixer Brush and Remove; Shift-[ / Shift-] works on Mixer Brush.
        rgb.setActiveTool(.mixerBrush)
        let mbBefore = rgb.options.paint.mixerBrush.brush.diameter
        rgb.stepBrushSize(up: true)
        #expect(rgb.options.paint.mixerBrush.brush.diameter > mbBefore)
        rgb.options.paint.mixerBrush.brush.hardness = 0.5
        rgb.stepBrushHardness(up: true)
        #expect(rgb.options.paint.mixerBrush.brush.hardness > 0.5)

        rgb.setActiveTool(.remove)
        let rmBefore = rgb.options.contentAware.removeDiameter
        rgb.stepBrushSize(up: true)
        #expect(rgb.options.contentAware.removeDiameter > rmBefore)
    }

    // MARK: - Independent .chroma container parser & mutator

    private func parseChroma(_ data: Data) throws -> (major: UInt16, minor: UInt16, manifestOffset: Int, json: Data, dir: Data) {
        #expect(data.count >= 36)
        let magic = Data([0x43, 0x48, 0x52, 0x4f, 0x4d, 0x41, 0x0d, 0x0a])
        #expect(data.prefix(8) == magic)
        func u16(_ o: Int) -> UInt16 { UInt16(data[o]) << 8 | UInt16(data[o + 1]) }
        func u64(_ o: Int) -> UInt64 { (0..<8).reduce(0) { ($0 << 8) | UInt64(data[o + $1]) } }
        let major = u16(8), minor = u16(10)
        let offset = Int(u64(12)), length = Int(u64(20))
        #expect(offset >= 36 && offset + length <= data.count)
        return (major, minor, offset, data.subdata(in: offset..<(offset + length)), data.subdata(in: (offset + length)..<data.count))
    }

    private func rebuildChroma(_ original: Data, newJSON: Data, overrideMinor: UInt16? = nil) throws -> Data {
        let parsed = try parseChroma(original)
        var out = original.subdata(in: 0..<parsed.manifestOffset)
        if let minor = overrideMinor {
            out[10] = UInt8(minor >> 8)
            out[11] = UInt8(minor & 0xFF)
        }
        var len = UInt64(newJSON.count).bigEndian
        withUnsafeBytes(of: &len) { out.replaceSubrange(20..<28, with: $0) }
        out.append(newJSON)
        out.append(parsed.dir)
        return out
    }

    private func tempURL(_ ext: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("chroma-adv-\(UUID().uuidString).\(ext)")
    }

    @Test func chromaRoundTripEmptyOmitsFieldsLegacyOpensAndDamagedManifestsThrowCleanly() throws {
        // 1. Clean RGB8 document emits version 1.5 and OMITS workPath, paths, activePathID, slices, colorSamplers, artboard!
        let clean = Document(size: IntSize(width: 32, height: 32), background: .white)
        let cleanURL = tempURL("chroma")
        defer { try? FileManager.default.removeItem(at: cleanURL) }
        try DocumentIO.writeNative(clean, to: cleanURL)
        let cleanData = try Data(contentsOf: cleanURL)
        let parsedClean = try parseChroma(cleanData)
        #expect(parsedClean.major == 1 && parsedClean.minor == 5)
        let cleanObj = try #require(JSONSerialization.jsonObject(with: parsedClean.json) as? [String: Any])
        for absentKey in ["workPath", "paths", "activePathID", "slices", "colorSamplers"] {
            #expect(cleanObj[absentKey] == nil, "Empty document must omit '\(absentKey)' from .chroma manifest")
        }
        let storedLayers = try #require(cleanObj["layers"] as? [[String: Any]])
        #expect(storedLayers.first?["artboard"] == nil, "Ordinary layer must omit 'artboard' key")

        // 2. Old file (minor 0/1/2 without those fields) opens cleanly!
        var legacyObj = cleanObj
        legacyObj.removeValue(forKey: "workingICC")
        legacyObj["colorProfile"] = ColorProfile.sRGB.rawValue
        legacyObj.removeValue(forKey: "pixelFormat")
        legacyObj.removeValue(forKey: "globalLight")
        let legacyJSON = try JSONSerialization.data(withJSONObject: legacyObj)
        let legacyURL = tempURL("chroma")
        defer { try? FileManager.default.removeItem(at: legacyURL) }
        try rebuildChroma(cleanData, newJSON: legacyJSON, overrideMinor: 2).write(to: legacyURL)
        let openedLegacy = try DocumentIO.read(from: legacyURL)
        #expect(openedLegacy.paths.isEmpty && openedLegacy.workPath == nil && openedLegacy.slices.isEmpty && openedLegacy.colorSamplers.isEmpty)

        // 3. Rich document with workPath, saved paths (smooth/corner + off-canvas + Unicode), slices, samplers & artboards!
        var rich = Document(size: IntSize(width: 100, height: 80), background: .white)
        let offCanvas = PathAnchor(CGPoint(x: -25.5, y: 120.25), in: CGPoint(x: -35, y: 110), out: CGPoint(x: -15, y: 130), kind: .smooth)
        let workPath = VectorPath(name: "Work Path", subpaths: [Subpath(anchors: [offCanvas, PathAnchor(CGPoint(x: 40, y: 40))], isClosed: false)])
        let saved1 = VectorPath(name: "日本語パス 🎨", subpaths: [Subpath(anchors: [
            PathAnchor(CGPoint(x: 10, y: 10), in: CGPoint(x: 5, y: 10), out: CGPoint(x: 15, y: 10), kind: .smooth),
            PathAnchor(CGPoint(x: 50, y: 10)),
            PathAnchor(CGPoint(x: 50, y: 50)),
        ], isClosed: true)])
        rich.workPath = workPath
        rich.paths = [saved1]
        rich.activePathID = saved1.id
        rich.colorSamplers = [ColorSampler(at: CGPoint(x: 12.5, y: 20.5)), ColorSampler(at: CGPoint(x: 60.5, y: 40.5))]
        rich.slices = [Slice(rect: IntRect(x: 5, y: 5, width: 30, height: 25), name: "Banner")]
        var child = Layer.pixels("Inside")
        child.withPixels { $0.surface.fill(premultiplied: SIMD4(1, 0, 0, 1), in: IntRect(x: 10, y: 10, width: 10, height: 10)) }
        let board = Layer.artboard("Board 1", Artboard(rect: IntRect(x: 10, y: 10, width: 40, height: 40), background: .color(RGBA(r: 0.2, g: 0.4, b: 0.6))), children: [child])
        rich.layers.append(board)

        let richURL = tempURL("chroma")
        defer { try? FileManager.default.removeItem(at: richURL) }
        try DocumentIO.writeNative(rich, to: richURL)
        let richData = try Data(contentsOf: richURL)
        let restored = try DocumentIO.read(from: richURL)
        #expect(restored.workPath == workPath)
        #expect(restored.paths == [saved1])
        #expect(restored.activePathID == saved1.id)
        #expect(restored.colorSamplers == rich.colorSamplers)
        #expect(restored.slices == rich.slices)
        #expect(restored.layers.last?.artboard == board.artboard)
        #expect(restored.layers.last?.children?.count == 1)

        // 4. Damaged manifests must NEVER crash — must throw IOError.corrupt or sanitize cleanly!
        let parsedRich = try parseChroma(richData)
        let baseObj = try #require(JSONSerialization.jsonObject(with: parsedRich.json) as? [String: Any])
        let badURL = tempURL("chroma")
        defer { try? FileManager.default.removeItem(at: badURL) }

        func writeMutated(_ mutate: (inout [String: Any]) -> Void) throws {
            var obj = baseObj
            mutate(&obj)
            let data = try JSONSerialization.data(withJSONObject: obj)
            try rebuildChroma(richData, newJSON: data).write(to: badURL)
        }

        // 4a. Dangling activePathID clears to nil cleanly.
        try writeMutated { $0["activePathID"] = UUID().uuidString }
        let dangling = try DocumentIO.read(from: badURL)
        #expect(dangling.activePathID == nil)

        // 4b. Duplicate path IDs -> IOError.corrupt.
        try writeMutated { obj in
            if let paths = obj["paths"] as? [Any], let first = paths.first {
                obj["paths"] = [first, first]
            }
        }
        #expect(throws: IOError.self) { _ = try DocumentIO.read(from: badURL) }

        // 4c. Non-finite path coordinate ("NaN") -> IOError.corrupt.
        try writeMutated { obj in
            if var wp = obj["workPath"] as? [String: Any],
               var subs = wp["subpaths"] as? [[String: Any]],
               var anchors = subs[0]["anchors"] as? [[String: Any]] {
                anchors[0]["point"] = ["NaN", 10]
                subs[0]["anchors"] = anchors
                wp["subpaths"] = subs
                obj["workPath"] = wp
            }
        }
        #expect(throws: IOError.self) { _ = try DocumentIO.read(from: badURL) }

        // 4d. Artboard on a non-group pixel layer -> IOError.corrupt.
        try writeMutated { obj in
            if var layers = obj["layers"] as? [[String: Any]] {
                layers[0]["artboard"] = layers[1]["artboard"]
                obj["layers"] = layers
            }
        }
        #expect(throws: IOError.self) { _ = try DocumentIO.read(from: badURL) }

        // 4e. Nested artboard (artboard inside a group) -> IOError.corrupt.
        try writeMutated { obj in
            if var layers = obj["layers"] as? [[String: Any]],
               var boardLayer = layers.last,
               var content = boardLayer["content"] as? [String: Any],
               var group = content["group"] as? [String: Any] {
                var innerBoard = boardLayer
                innerBoard["id"] = UUID().uuidString
                group["_0"] = [innerBoard]
                content["group"] = group
                boardLayer["content"] = content
                layers[layers.count - 1] = boardLayer
                obj["layers"] = layers
            }
        }
        #expect(throws: IOError.self) { _ = try DocumentIO.read(from: badURL) }

        // 4f. Invalid artboard zero width -> IOError.corrupt.
        try writeMutated { obj in
            if var layers = obj["layers"] as? [[String: Any]],
               var ab = layers[layers.count - 1]["artboard"] as? [String: Any],
               var rect = ab["rect"] as? [String: Any] {
                rect["width"] = 0
                ab["rect"] = rect
                layers[layers.count - 1]["artboard"] = ab
                obj["layers"] = layers
            }
        }
        #expect(throws: IOError.self) { _ = try DocumentIO.read(from: badURL) }
    }

    // MARK: - Independent PSD / PSB parser & round-trip + corruption tests

    private struct PSDResourceBlock {
        var signature: String
        var id: UInt16
        var name: Data
        var body: Data
    }

    /// Reads the Image Resources section of a PSD or PSB without using Chroma's PSDReader.
    private func readPSDResources(_ data: Data) throws -> (version: UInt16, resourcesRange: Range<Int>, blocks: [PSDResourceBlock]) {
        func u16(_ o: Int) -> UInt16 { UInt16(data[o]) << 8 | UInt16(data[o + 1]) }
        func u32(_ o: Int) -> Int {
            (0..<4).reduce(0) { ($0 << 8) | Int(data[o + $1]) }
        }
        #expect(String(decoding: data.prefix(4), as: UTF8.self) == "8BPS")
        let version = u16(4)
        var pos = 26 // Fixed PSD/PSB header
        let colorModeLen = u32(pos); pos += 4 + colorModeLen
        let resLen = u32(pos); pos += 4
        let resStart = pos
        let resEnd = pos + resLen
        var blocks: [PSDResourceBlock] = []
        while pos < resEnd {
            let sig = String(decoding: data[pos..<(pos + 4)], as: UTF8.self); pos += 4
            let id = u16(pos); pos += 2
            let nameLen = Int(data[pos]); pos += 1
            let name = data.subdata(in: pos..<(pos + nameLen)); pos += nameLen
            if (nameLen + 1) % 2 != 0 { pos += 1 }
            let bodyLen = u32(pos); pos += 4
            let body = data.subdata(in: pos..<(pos + bodyLen)); pos += bodyLen
            if bodyLen % 2 != 0 { pos += 1 }
            blocks.append(PSDResourceBlock(signature: sig, id: id, name: name, body: body))
        }
        return (version, (resStart - 4)..<resEnd, blocks)
    }

    private func rebuildPSD(_ original: Data, resourcesRange: Range<Int>, blocks: [PSDResourceBlock]) -> Data {
        var resData = Data()
        for b in blocks {
            resData.append(contentsOf: b.signature.utf8)
            resData.append(UInt8(b.id >> 8)); resData.append(UInt8(b.id & 0xFF))
            resData.append(UInt8(b.name.count))
            resData.append(b.name)
            if (b.name.count + 1) % 2 != 0 { resData.append(0) }
            var len = UInt32(b.body.count).bigEndian
            withUnsafeBytes(of: &len) { resData.append(contentsOf: $0) }
            resData.append(b.body)
            if b.body.count % 2 != 0 { resData.append(0) }
        }
        var sectionLen = UInt32(resData.count).bigEndian
        var replacement = Data()
        withUnsafeBytes(of: &sectionLen) { replacement.append(contentsOf: $0) }
        replacement.append(resData)
        var out = Data()
        out.append(original.subdata(in: 0..<resourcesRange.lowerBound))
        out.append(replacement)
        out.append(original.subdata(in: resourcesRange.upperBound..<original.count))
        return out
    }

    @Test func psdAndPsbRoundTripPathsUnicodeSlicesSamplersArtboardsAndDepths() throws {
        // 1. Clean PSD emits NO path/slice/sampler resources (1025, 1050, 1073, 1088, 2000..2997).
        let clean = Document(size: IntSize(width: 32, height: 32), background: .white)
        let flatClean = Compositor().flatten(clean)
        let cleanPSD = tempURL("psd")
        defer { try? FileManager.default.removeItem(at: cleanPSD) }
        try DocumentIO.writePSD(clean, flattened: flatClean, to: cleanPSD)
        let (_, _, cleanBlocks) = try readPSDResources(Data(contentsOf: cleanPSD))
        let forbidden: Set<UInt16> = [1025, 1050, 1073, 1088, 2000]
        #expect(cleanBlocks.allSatisfy { !forbidden.contains($0.id) },
                "Clean PSD should omit empty annotation/path resources, found \(cleanBlocks.map(\.id))")

        // 2. Round-trip across RGB8 PSD, RGB16 PSD, RGB32 PSD, PSB, Bitmap PSD, and CMYK8 PSD!
        let cases: [(ColorMode, BitDepth, String)] = [
            (.rgb, .eight, "psd"),
            (.rgb, .sixteen, "psd"),
            (.rgb, .thirtyTwo, "psd"),
            (.rgb, .eight, "psb"),
            (.bitmap, .one, "psd"),
            (.cmyk, .eight, "psd"),
            (.cmyk, .sixteen, "psb"),
        ]
        for (mode, depth, ext) in cases {
            let app = AppModel()
            let s = try makeSession(mode: mode, depth: depth, size: IntSize(width: 80, height: 64), app: app)
            let unicodeName = "パス名_Émoji_✨_" + String(repeating: "あ", count: 10)
            let openSub = Subpath(anchors: [
                PathAnchor(CGPoint(x: -10, y: 12), in: CGPoint(x: -15, y: 8), out: CGPoint(x: -5, y: 16), kind: .smooth),
                PathAnchor(CGPoint(x: 40, y: 32), kind: .corner),
            ], isClosed: false)
            let closedSub = Subpath(anchors: [
                PathAnchor(CGPoint(x: 10, y: 10)),
                PathAnchor(CGPoint(x: 50, y: 10)),
                PathAnchor(CGPoint(x: 50, y: 40)),
            ], isClosed: true)
            let wp = VectorPath(name: "Work Path", subpaths: [openSub])
            let sp1 = VectorPath(name: unicodeName, subpaths: [closedSub, openSub])
            let sp2 = VectorPath(name: "Second Path", subpaths: [closedSub])

            s.perform("Seed PSD Metadata") { d in
                d.workPath = wp
                d.paths = [sp1, sp2]
                d.activePathID = sp1.id
                d.colorSamplers = [ColorSampler(at: CGPoint(x: 12.5, y: 20.5)), ColorSampler(at: CGPoint(x: 65.5, y: 40.5))]
                d.slices = [Slice(rect: IntRect(x: 4, y: 6, width: 30, height: 20), name: "Header")]
                if mode != .cmyk && mode != .bitmap {
                    let child = Layer.pixels("InsideBoard", format: d.pixelFormat)
                    d.layers.append(Layer.artboard("Card", Artboard(rect: IntRect(x: 10, y: 10, width: 40, height: 30)), children: [child]))
                }
            }

            let url = tempURL(ext)
            defer { try? FileManager.default.removeItem(at: url) }
            if mode == .cmyk {
                try DocumentIO.exportInks(s.document, format: ext == "psb" ? .psb : .psd, options: ExportOptions(), to: url)
            } else {
                let comp = try Compositor.exportSource(for: s.document)
                try DocumentIO.writePSD(s.document, composite: comp, options: ExportOptions(), to: url)
            }

            let raw = try Data(contentsOf: url)
            let (ver, _, blocks) = try readPSDResources(raw)
            #expect(ver == (ext == "psb" ? 2 : 1))
            #expect(blocks.contains { $0.id == 1025 })
            #expect(blocks.contains { $0.id == 2000 })
            #expect(blocks.contains { $0.id == 2001 })
            #expect(blocks.contains { $0.id == 1088 })
            #expect(blocks.contains { $0.id == 1050 })
            #expect(blocks.contains { $0.id == 1073 })

            let readBack = try DocumentIO.read(from: url)
            #expect(readBack.workPath?.subpaths.count == 1, "\(mode)/\(depth) .\(ext) lost Work Path")
            #expect(readBack.paths.count == 2, "\(mode)/\(depth) .\(ext) lost saved paths")
            #expect(readBack.paths[0].name == unicodeName,
                    "\(mode)/\(depth) .\(ext) lost Unicode path name: got '\(readBack.paths[0].name)'")
            #expect(readBack.activePath?.name == unicodeName,
                    "\(mode)/\(depth) .\(ext) lost activePath selection")
            let a0 = try #require(readBack.workPath?.subpaths.first?.anchors.first)
            #expect(a0.kind == .smooth && abs(a0.point.x - (-10)) < 1e-3 && abs(a0.point.y - 12) < 1e-3,
                    "Off-canvas smooth anchor didn't round-trip in \(mode)/\(depth) .\(ext): \(a0)")
            #expect(readBack.slices.count == 1 && readBack.slices[0].name == "Header" && readBack.slices[0].rect == IntRect(x: 4, y: 6, width: 30, height: 20))
            #expect(readBack.colorSamplers.count == 2)
            #expect(abs(readBack.colorSamplers[0].x - 12.5) < 0.1 && abs(readBack.colorSamplers[0].y - 20.5) < 0.1)
            if mode != .cmyk && mode != .bitmap {
                // Artboard group and its child survive PSD as ordinary group + child.
                let group = readBack.layers.first { $0.name == "Card" }
                #expect(group?.isGroup == true && group?.children?.first?.name == "InsideBoard")
            }
        }
    }

    @Test func psdDamagedOptionalPathSliceSamplerResourcesNeverCrashAndRecoverNeighbors() throws {
        var doc = Document(size: IntSize(width: 64, height: 64), background: .white)
        let spGood = VectorPath(name: "GoodPath", subpaths: [Subpath(anchors: [
            PathAnchor(CGPoint(x: 10, y: 10)), PathAnchor(CGPoint(x: 40, y: 10)), PathAnchor(CGPoint(x: 40, y: 40)),
        ], isClosed: true)])
        doc.workPath = VectorPath(name: "Work Path", subpaths: [Subpath(anchors: [PathAnchor(CGPoint(x: 5, y: 5)), PathAnchor(CGPoint(x: 15, y: 15))], isClosed: false)])
        doc.paths = [spGood, spGood]
        doc.paths[0].name = "CorruptMe"
        doc.paths[1].id = UUID()
        doc.paths[1].name = "Survivor"
        doc.slices = [Slice(rect: IntRect(x: 4, y: 4, width: 20, height: 20), name: "KeepSlice")]
        doc.colorSamplers = [ColorSampler(at: CGPoint(x: 20.5, y: 20.5))]

        let url = tempURL("psd")
        let badURL = tempURL("psd")
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: badURL)
        }
        try DocumentIO.writePSD(doc, flattened: Compositor().flatten(doc), to: url)
        let orig = try Data(contentsOf: url)
        let (_, range, blocks) = try readPSDResources(orig)

        // Corrupt 1025 (truncated 7 bytes), 2000 (invalid knot without subpath), 1088 (garbage),
        // 1050 (bad version 99), 1073 (wrong length), while KEEPING 2001 ("Survivor") valid!
        var mutated = blocks
        for i in mutated.indices {
            switch mutated[i].id {
            case 1025: mutated[i].body = Data([0, 1, 2, 3, 4, 5, 6])
            case 2000: mutated[i].body = Data([0, 1] + [UInt8](repeating: 0, count: 24)) // knot selector 1 without subpath
            case 1088: mutated[i].body = Data([0xFF, 0xFF, 0x00, 0x01])
            case 1050: mutated[i].body = Data([0, 0, 0, 99, 1, 2, 3])
            case 1073: mutated[i].body = Data([0, 0, 0, 3, 0, 0, 0, 5, 0xAA])
            default: break
            }
        }
        try rebuildPSD(orig, resourcesRange: range, blocks: mutated).write(to: badURL)
        let recovered = try DocumentIO.read(from: badURL)
        #expect(recovered.workPath == nil)
        #expect(recovered.slices.isEmpty)
        #expect(recovered.colorSamplers.isEmpty)
        #expect(recovered.paths.count == 1, "Valid saved path 2001 must survive corrupt 2000")
        #expect(recovered.paths.first?.name == "Survivor",
                "Unicode pths name alignment must survive corrupt path 2000 (got '\(recovered.paths.first?.name ?? "nil")')")
    }

    @Test func psdEdgeCasesEmptyLayersDuplicatePathNamesFloatSamplersAndLegacy1038() throws {
        // 1. Empty layer tree PSD with Unicode saved path, duplicate-named saved paths, and float32 sampler coordinates!
        var doc = Document(size: IntSize(width: 64, height: 64), background: nil)
        doc.layers = []
        let dup1 = VectorPath(name: "Same", subpaths: [Subpath(anchors: [PathAnchor(CGPoint(x: 5, y: 5)), PathAnchor(CGPoint(x: 20, y: 20))], isClosed: false)])
        let dup2 = VectorPath(name: "Same", subpaths: [Subpath(anchors: [PathAnchor(CGPoint(x: 30, y: 5)), PathAnchor(CGPoint(x: 40, y: 20))], isClosed: false)])
        let uni = VectorPath(name: "Étoile ★", subpaths: [Subpath(anchors: [PathAnchor(CGPoint(x: 10, y: 40)), PathAnchor(CGPoint(x: 50, y: 40))], isClosed: false)])
        doc.paths = [dup1, dup2, uni]
        doc.activePathID = dup1.id // Ambiguous name: 1088 should NOT be emitted!
        // x=12.1 cannot be represented exactly in 28.4 fixed point (12.1 * 16 = 193.6) -> exercises v3 float32 record!
        doc.colorSamplers = [ColorSampler(at: CGPoint(x: 12.1, y: 20.3))]
        doc.slices = [Slice(rect: IntRect(x: 2, y: 2, width: 16, height: 16), name: "EmptyTreeSlice")]

        let url = tempURL("psd")
        defer { try? FileManager.default.removeItem(at: url) }
        try DocumentIO.writePSD(doc, flattened: Compositor().flatten(doc), to: url)
        let raw = try Data(contentsOf: url)
        let (_, range, blocks) = try readPSDResources(raw)
        #expect(!blocks.contains { $0.id == 1088 }, "Ambiguous duplicate path name must not emit resource 1088")

        let readEmpty = try DocumentIO.read(from: url)
        #expect(readEmpty.layers.isEmpty)
        #expect(readEmpty.paths.map(\.name) == ["Same", "Same", "Étoile ★"])
        #expect(readEmpty.activePathID == nil)
        #expect(readEmpty.slices.count == 1 && readEmpty.slices[0].name == "EmptyTreeSlice")
        #expect(readEmpty.colorSamplers.count == 1)
        #expect(abs(readEmpty.colorSamplers[0].x - 12.5) < 0.6 && abs(readEmpty.colorSamplers[0].y - 20.5) < 0.6)

        // 2. Legacy resource 1038 (v1 fixed-point samplers) loads cleanly when 1073 is absent!
        var legacy1038 = Data()
        func appendU32(_ v: UInt32) { var b = v.bigEndian; withUnsafeBytes(of: &b) { legacy1038.append(contentsOf: $0) } }
        func appendI32(_ v: Int32) { var b = v.bigEndian; withUnsafeBytes(of: &b) { legacy1038.append(contentsOf: $0) } }
        appendU32(1) // version 1
        appendU32(1) // 1 sampler
        appendI32(Int32(30 * 16)) // y = 30.0
        appendI32(Int32(15 * 16)) // x = 15.0
        legacy1038.append(contentsOf: [0, 0]) // colorSpace = RGB

        var blocks1038 = blocks.filter { $0.id != 1073 }
        blocks1038.append(PSDResourceBlock(signature: "8BIM", id: 1038, name: Data(), body: legacy1038))
        let legacyURL = tempURL("psd")
        defer { try? FileManager.default.removeItem(at: legacyURL) }
        try rebuildPSD(raw, resourcesRange: range, blocks: blocks1038).write(to: legacyURL)
        let readLegacy = try DocumentIO.read(from: legacyURL)
        #expect(readLegacy.colorSamplers.count == 1)
        #expect(abs(readLegacy.colorSamplers[0].x - 15.5) < 0.6 && abs(readLegacy.colorSamplers[0].y - 30.5) < 0.6)

        // 3. .chroma v1.5 (Float32 + Artboard + Paths) and v1.4 (CMYK16 + Paths + Slices + Samplers) round-trip!
        let app = AppModel()
        let f32 = try makeSession(mode: .rgb, depth: .thirtyTwo, size: IntSize(width: 48, height: 48), app: app)
        f32.addArtboard(size: IntSize(width: 32, height: 32), background: .color(RGBA(r: 0.25, g: 0.5, b: 0.75)))
        f32.perform("Add Path") { $0.editPath(uni) }
        let f32URL = tempURL("chroma")
        defer { try? FileManager.default.removeItem(at: f32URL) }
        try DocumentIO.writeNative(f32.document, to: f32URL)
        let parsedF32 = try parseChroma(Data(contentsOf: f32URL))
        #expect(parsedF32.minor == 5)
        let readF32 = try DocumentIO.read(from: f32URL)
        #expect(readF32.bitDepth == .thirtyTwo && readF32.workPath?.name == uni.name && readF32.layers.contains { $0.artboard != nil })

        let cmyk16 = try makeSession(mode: .cmyk, depth: .sixteen, size: IntSize(width: 48, height: 48), app: app)
        cmyk16.perform("Add CMYK Metadata") { d in
            d.paths = [uni]
            d.activePathID = uni.id
            d.slices = [Slice(rect: IntRect(x: 4, y: 4, width: 20, height: 20), name: "Press")]
            d.colorSamplers = [ColorSampler(at: CGPoint(x: 10.5, y: 12.5))]
        }
        let cmykURL = tempURL("chroma")
        defer { try? FileManager.default.removeItem(at: cmykURL) }
        try DocumentIO.writeNative(cmyk16.document, to: cmykURL)
        let parsedC16 = try parseChroma(Data(contentsOf: cmykURL))
        #expect(parsedC16.minor == 4)
        let readC16 = try DocumentIO.read(from: cmykURL)
        #expect(readC16.colorMode == .cmyk && readC16.bitDepth == .sixteen)
        #expect(readC16.paths.first?.name == uni.name && readC16.activePathID == uni.id)
        #expect(readC16.slices.first?.name == "Press" && readC16.colorSamplers.count == 1)
    }
}
