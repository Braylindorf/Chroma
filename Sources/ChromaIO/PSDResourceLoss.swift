import ChromaCore
import Foundation

/// Save policy for document records the writer omits. Supported resources go through
/// PSDReader.Resources first. Only known defaults, caches and preferences are safe to discard.
struct PSDResourceLoss {
    // Resolve duplicates of other resources only after reading the whole section, in either order.
    private var coloredGuides: ByteReader?
    private var animation: ByteReader?
    private var standaloneMetadata = false

    // Only the first extra plane can supply merged opacity. Its name is localized,
    // so a usable channel ID takes precedence over both name resources.
    private var pascalAlpha: Bool?
    private var unicodeAlpha: Bool?
    private var savedByID: Bool?
    var firstExtraIsSaved: Bool { savedByID ?? unicodeAlpha ?? pascalAlpha ?? false }

    func conflicts(guides: [Guide], light: GlobalLight, keepsXMP: Bool) -> Bool {
        if standaloneMetadata && !keepsXMP { return true }
        if var body = coloredGuides, (try? Self.guideLoss(&body, guides: guides)) != false { return true }
        if var body = animation, (try? Self.stillImage(&body, light: light)) != true { return true }
        return false
    }

    mutating func image(_ id: Int, body: ByteReader) -> Bool {
        var body = body
        switch id {
        case 1000...1003, 1020, 1023, 1027: return false // Obsolete layout records and print preferences.
        case 1006:
            if let count = try? body.u8(), count > 0, let name = try? body.bytes(Int(count)) {
                pascalAlpha = !name.elementsEqual("Transparency".utf8)
            }
            return false
        case 1045:
            if let count = try? body.u32(), count > 0, let name = try? body.bytes(count * 2) {
                let length = name.suffix(2).elementsEqual([0, 0]) ? count - 1 : count
                if length > 0 {
                    unicodeAlpha = length != 12 || String(data: name.prefix(24), encoding: .utf16BigEndian) != "Transparency"
                }
            }
            return false
        case 1053:
            // Ignore missing IDs. If duplicate lists disagree, retain visible
            // transparency regardless of resource order and keep Save As protection.
            if let id = try? body.u32() {
                savedByID = id != 0 && savedByID != false
            }
            return false
        case 1007, 1077: return false // Display settings also describe merged transparency.
        case 1008, 1040: return body.remaining != 1 || (try? body.u8()) != 0 // Pascal caption or watermark flag.
        case 1009...1017, 1019, 1021, 1043, 1062, 1071, 1082...1085, 10000: return false // Background and print settings.
        case 1022, 1024, 1069, 1076, 1078, 1097: return false // Selection, panel disclosure, onion skin and guide IDs.
        case 1029, 1030, 1052, 1086, 1087, 7002...7006: return false // Output, synchronization and autosave settings.
        case 1033, 1036, 1044, 1046, 1047, 1057, 1061, 1066, 1067: return false // Previews, ID seed, palette, version and digest.
        case 1026:
            // One 16-bit link ID per layer record, including group dividers. Even disabled links
            // retain their membership. Inspect every slot before the tree collapses the dividers.
            return !body.remaining.isMultiple(of: 2) || body.data[body.offset..<body.end].contains { $0 != 0 }
        case 1072:
            // A valid enabled flag alone cannot link a layer with ID zero.
            return body.data[body.offset..<body.end].contains { $0 > 1 }
        case 1028, 1034, 1035, 1058, 1059:
            // Standalone copies normally duplicate XMP, which may occur later in the section.
            if !standaloneMetadata { standaloneMetadata = Self.hasMetadata(id, body: body) }
            return false
        case 1051: // A Unicode workflow URL can be empty with or without the terminator.
            switch (try? body.u32(), body.remaining) {
            case (0, 0): return false
            case (1, 2): return (try? body.u16()) != 0
            default: return true
            }
        case 1054: return body.remaining != 4 || (try? body.u32()) != 0 // Slice URL list.
        case 1065: return (try? PSDDescriptor.listsLayerComps(&body)) != false
        case 1070, 1074: // HDR toning or measurement scale. Only a verifiably empty descriptor is safe.
            return Self.descriptorLoss(body) { $0.entries.isEmpty }
        case 1075: return Self.descriptorLoss(body, empty: Self.inactiveTimeline)
        case 1080: return Self.descriptorLoss(body) { $0.itemCounts["countGroupList"] == 0 }
        case 1092:
            guard coloredGuides == nil else { return true }
            coloredGuides = body
            return false
        case 1018, 7000, 7001, 8000: return true // Duotone information, variables, data sets and active workflow.
        case 2999: // A clipping assignment is independent of the active path.
            guard (try? body.u8()) == 0, [0, 1, 6, 7].contains(body.remaining) else { return true }
            return body.remaining == 1 && (try? body.u8()) != 0
        case 3000: return Self.descriptorLoss(body, empty: Self.onlyPathIndices)
        case 4000...4999:
            // Plug-in IDs are assigned in file order. The four-byte key identifies the payload.
            guard let key = try? body.tag() else { return true }
            if key == "mani" {
                guard animation == nil else { return true }
                animation = body
                return false
            }
            return (try? Self.settingsOnly(key, &body)) != true
        default: return true
        }
    }

    static func global(_ key: String, block: ByteReader) -> Bool {
        var body = block
        switch key {
        case "Layr", "Lr16", "Lr32", "Mtrn", "Mt16", "Mt32", "pths", "Patt", "Pat2", "Pat3":
            return false // Layer planes, transparency, path names and patterns have their own readers.
        case "FMsk", "LMsk", "cinf", "artd", "FEid", "FXid": return false // Overlay colors, compositor, board layout and filter caches.
        case "sn2P": return body.remaining != 4 || (try? body.u32()) != 0 // Aligned rendering.
        case "anFX", "PxSc": return descriptorLoss(body) { $0.entries.isEmpty } // Animation effects and pixel source.
        case "PxSD": return body.remaining != 8 || (try? body.u64()) != 0 // Sized video or 3D source.
        case "Anno":
            // Annotation version 2.1, followed by a 32-bit count. Notes have canvas positions.
            return body.remaining != 8 || (try? body.u32()) != 0x00020001 || (try? body.u32()) != 0
        case "TlpD":
            return descriptorLoss(body) {
                $0.scalar("timelapseRecordingState") == 0 && $0.itemCounts["timelapseSegments"] == 0
            }
        case "GenI":
            return descriptorLoss(body) { $0.scalar("isUsingGenTech") == 0 && $0.itemCounts["externalModelList"] == 0 }
        case "CAI ":
            guard (try? body.u32()) == 3 else { return true }
            return descriptorLoss(body, padding: 8) { $0.boolean("enab") == false && $0.text("generationalGuid") == "" }
        case "OCIO": return descriptorLoss(body) { ["icc", "none"].contains($0.text("Knd ") ?? "") }
        default: return true
        }
    }

    // The colored guide list duplicates 1032 in ordinary files. A missing or different
    // position list would lose guides. Guide colors and IDs alone are display state.
    private static func guideLoss(_ body: inout ByteReader, guides: [Guide]) throws -> Bool {
        guard try body.u32() == 2 else { return true }
        try body.skip(8)
        guard try body.u32() == guides.count, body.remaining == guides.count * 9 else { return true }
        for guide in guides {
            guard try Double(body.i32()) / 32 == guide.position,
                  try body.u8() == (guide.orientation == .vertical ? 0 : 1) else { return true }
            try body.skip(4)
        }
        return false
    }

    private static func descriptorLoss(_ body: ByteReader, padding: Int = 0, empty: (PSDDescriptor) -> Bool) -> Bool {
        // Bound the work spent proving an optional record is empty.
        var body = body
        guard body.remaining <= PhotoMetadata.maximumByteCount, let descriptor = try? PSDDescriptor.readVersioned(&body),
              body.remaining <= padding, body.data[body.offset..<body.end].allSatisfy({ $0 == 0 }) else { return true }
        return !empty(descriptor)
    }

    private static func onlyPathIndices(_ descriptor: PSDDescriptor) -> Bool {
        func list(_ descriptor: PSDDescriptor, _ key: String, check: (PSDDescriptor) -> Bool) -> Bool {
            let items = descriptor.objects(key)
            return descriptor.entries.count == 1 && descriptor.itemCounts[key] == items.count && items.allSatisfy(check)
        }
        return list(descriptor, "keyRootDescriptorList") { root in
            list(root, "keyDescriptorList") { item in
                item.entries.allSatisfy { $0.0 == "keyOriginIndex" || $0.0 == "keyShapeInvalidated" }
            }
        }
    }

    /// Some legacy XMP wrappers cannot be imported. Only discard one if its XML proves
    /// that every property is an identifier, including properties written as attributes.
    static func onlyXMPIdentifiers(_ bytes: Data) -> Bool {
        guard bytes.count <= PhotoMetadata.maximumByteCount,
              let xml = String(data: bytes, encoding: .utf8), !xml.contains("<!DOCTYPE"),
              let document = try? XMLDocument(xmlString: xml, options: .nodeLoadExternalEntitiesNever),
              let root = document.rootElement() else { return false }

        let rdf = "http://www.w3.org/1999/02/22-rdf-syntax-ns#"
        let meta = "adobe:ns:meta/"
        func identifier(_ node: XMLNode) -> Bool {
            node.uri == "http://ns.adobe.com/xap/1.0/mm/"
                && ["DocumentID", "InstanceID", "VersionID"].contains(node.localName ?? "")
        }
        func children(_ parent: XMLElement, match: (XMLElement) -> Bool) -> Bool {
            (parent.children ?? []).allSatisfy { child in
                if let element = child as? XMLElement { return match(element) }
                return child.kind == .comment
                    || (child.kind == .text && child.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) == "")
            }
        }
        func identifiers(_ tree: XMLElement) -> Bool {
            guard tree.uri == rdf, tree.localName == "RDF", (tree.attributes ?? []).isEmpty else { return false }
            return children(tree) { description in
                guard description.uri == rdf, description.localName == "Description",
                      (description.attributes ?? []).allSatisfy({
                          identifier($0) || $0.name == "about" || ($0.uri == rdf && $0.localName == "about")
                      }) else { return false }
                return children(description) { property in
                    identifier(property) && (property.attributes ?? []).isEmpty
                        && (property.children ?? []).allSatisfy { $0.kind == .text }
                }
            }
        }
        if root.uri == rdf { return identifiers(root) }
        return root.uri == meta && (root.localName == "xapmeta" || root.localName == "xmpmeta")
            && (root.attributes ?? []).allSatisfy { $0.uri == meta && $0.localName == "xaptk" }
            && children(root, match: identifiers)
    }

    private static func hasMetadata(_ id: Int, body: ByteReader) -> Bool {
        var body = body
        switch id {
        case 1028: return (try? emptyIPTC(&body)) != true
        case 1034: return body.remaining != 1 || (try? body.u8()) != 0 // Copyright flag.
        case 1035: return body.remaining > 0 // Copyright URL.
        default: return (try? derivedEXIF(body)) != true
        }
    }

    private static func emptyIPTC(_ body: inout ByteReader) throws -> Bool {
        while body.remaining > 0 {
            guard try body.u8() == 0x1c else { return false }
            switch (try body.u16(), try body.u16()) {
            case (0x015a, 3): try body.skip(3) // Coded character set.
            case (0x0200, 2): try body.skip(2) // Record version.
            default: return false
            }
        }
        return true
    }

    /// Standalone EXIF often contains only the writer, date, orientation, resolution and sample layout.
    /// Descriptive, camera and location tags need protection when the document has no XMP packet.
    private static func derivedEXIF(_ body: ByteReader) throws -> Bool {
        guard body.remaining <= PhotoMetadata.maximumByteCount else { return false }
        let data = Data(body.data[body.offset..<body.end])
        let main = try TIFFDirectory(data)
        func only(_ directory: TIFFDirectory, _ tags: Set<Int>) -> Bool {
            directory.fields.allSatisfy { tags.contains(RasterICC.number(data, $0, 2, little: directory.little)) }
        }
        guard only(main, [256, 257, 258, 259, 262, 274, 277, 282, 283, 296, 305, 306, 0x8769]) else { return false }
        guard let offset = try main.scalar(0x8769, in: data) else { return true }
        return try only(TIFFDirectory(data, at: offset), [0x9000, 0xa001, 0xa002, 0xa003])
    }
}

private extension PSDResourceLoss {
    // An inactive timeline still carries a frame rate, work area and duration.
    static func inactiveTimeline(_ timeline: PSDDescriptor) -> Bool {
        for (key, value) in timeline.entries {
            switch (key, value) {
            case ("frameRate", .number(let rate)) where rate.isFinite: continue
            case ("Vrsn", .number(1)), ("LCnt", .number),
                 ("enab", .boolean(false)), ("hasMotion", .boolean(false)): continue
            case ("globalTrackList", .list(let tracks)) where tracks.isEmpty: continue
            case ("audioClipGroupList", .object(let groups)):
                guard groups.entries.count == 1, groups.itemCounts["audioClipGroupList"] == 0 else { return false }
            case (_, .object(let time)) where ["frameStep", "time", "duration", "workInTime", "workOutTime"].contains(key):
                guard time.entries.count == 2, time.scalar("numerator") != nil,
                      let denominator = time.scalar("denominator"), denominator > 0 else { return false }
            default: return false
            }
        }
        return true
    }

    static func settingsOnly(_ key: String, _ body: inout ByteReader) throws -> Bool {
        switch key {
        case "mset": return !descriptorLoss(body) { $0.type == "null" } // Web output settings.
        case "ms4w": return body.remaining == 4
        case "mopt":
            guard try body.u32() == 3 else { return false }
            let count = try body.u32()
            for _ in 0..<count {
                try body.skip(1138) // Fixed export options and palette before each sized target descriptor.
                let target = try body.section(body.u32())
                if descriptorLoss(target, empty: { $0.type == "TargetSettings" }) { return false }
            }
            return body.remaining == 0
        case "mfri":
            // Version 2 declares 16 bytes of frame counts and indices. Some writers append
            // 40 bytes of private padding outside that declared length.
            guard [24, 64].contains(body.remaining), try body.u32() == 2, try body.u32() == 16 else { return false }
            return try body.u32() <= 1 && body.u32() == 0 && body.u32() <= 1 && body.u32() == 0
        default: return false
        }
    }

    static func stillImage(_ body: inout ByteReader, light: GlobalLight) throws -> Bool {
        guard try body.tag() == "IRFR" else { return false }
        var chunks = try body.section(body.u32())
        guard [0, 12, 40].contains(body.remaining), try chunks.tag() == "8BIM", try chunks.tag() == "AnDs" else { return false }
        let descriptor = try chunks.section(chunks.u32())
        if descriptorLoss(descriptor, padding: 3, empty: { singleFrame($0, light: light) }) { return false }
        if chunks.remaining == 0 { return true }
        guard try chunks.tag() == "8BIM", try chunks.tag() == "Roll", try chunks.u32() == 8 else { return false }
        return try chunks.remaining == 8 && chunks.u64() == 0
    }

    /// One still frame and its matching default frame set are common even without animation.
    static func singleFrame(_ descriptor: PSDDescriptor, light: GlobalLight) -> Bool {
        let frames = descriptor.objects("FrIn"), sets = descriptor.objects("FSts")
        guard descriptor.entries.count == 3, descriptor.scalar("AFSt") == 0,
              descriptor.itemCounts["FrIn"] == 1, descriptor.itemCounts["FSts"] == 1,
              let frame = frames.first, let id = frame.scalar("FrID"),
              let set = sets.first, set.entries.count == 4, set.scalar("FsID") == 0,
              set.scalar("AFrm") == 0, let loops = set.scalar("LCnt"), UInt32(exactly: loops) != nil,
              case .list(let ids)? = set.entries.first(where: { $0.0 == "FsFr" })?.1,
              ids.count == 1, case .number(let reference) = ids.first else { return false }
        for (key, value) in frame.entries {
            switch (key, value) {
            case ("FrID", .number): continue
            case ("FrDl", .number(let delay)) where UInt32(exactly: delay) != nil: continue
            case ("FrGA", .number(light.angle)), ("FrGL", .number(light.altitude)): continue
            default: return false
            }
        }
        return id == reference
    }
}
