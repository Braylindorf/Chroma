import ChromaCore
import CoreGraphics
import Foundation

/// Document paths in the PSD image resources section.
enum PSDPathResources {
    static let workPathID = 1025
    static let selectionID = 1088
    static let savedPathIDs = 2000...2997
    private static let recordBytes = 26
    private static let scale = 16_777_216.0 // Signed 8.24 fixed point.

    private enum Fit { case fits, tooFar, invalid }

    /// Whether `write` can encode every coordinate of `path`.
    private static func fit(_ path: VectorPath, size: IntSize) -> Fit {
        var fit = Fit.fits
        for anchor in path.subpaths.lazy.flatMap(\.anchors) {
            for point in [anchor.inHandle, anchor.point, anchor.outHandle] {
                guard point.x.isFinite, point.y.isFinite else { return .invalid }
                if encoded(point.x, extent: size.width) == nil || encoded(point.y, extent: size.height) == nil { fit = .tooFar }
            }
        }
        return fit
    }

    /// The Work Path and saved paths that reach past what the format can hold on this canvas.
    static func distantPaths(in document: Document) -> [VectorPath] {
        ([document.workPath].compactMap(\.self) + document.paths).filter { fit($0, size: document.size) == .tooFar }
    }

    /// How messages refer to a path. An imported one can have an empty name.
    static func displayName(_ path: VectorPath) -> String { path.name.isEmpty ? "Unnamed path" : path.name }

    /// Names the first document path the format can't hold, before anything is written.
    static func validate(_ document: Document) throws {
        for path in [document.workPath].compactMap(\.self) + document.paths {
            switch fit(path, size: document.size) {
            case .fits: continue
            case .tooFar:
                throw IOError.writeFailed("the path “\(displayName(path))” is too far from the canvas. PSD paths can reach up to "
                    + "128 times the canvas width or height. Move or delete the path, or save a Chroma document instead.")
            case .invalid:
                throw IOError.writeFailed("the path “\(displayName(path))” has a point without a valid position. Delete the path and try again.")
            }
        }
    }

    static func read(_ body: inout ByteReader, name: String, size: IntSize) throws -> VectorPath {
        guard body.remaining % recordBytes == 0 else { throw IOError.corrupt("truncated PSD path record") }
        var path = VectorPath(name: name)
        var initialFill: Bool?
        while body.remaining > 0 {
            var record = try body.section(recordBytes)
            let selector = try record.u16()
            switch selector {
            case 0, 3:
                let count = try record.u16()
                guard count <= body.remaining / recordBytes else { throw IOError.corrupt("truncated PSD subpath") }
                let code = Int16(try record.i16())
                let rule = try record.u16()
                // Older length records reserve both fields as zero and use one even-odd component.
                let legacy = code == 0 && rule == 0
                let operation = legacy ? nil : Operation(rawValue: code)?.pathOperation
                let closed = selector == 0
                let linked = closed ? 1 : 4
                let fillRule: PathComponentFillRule? = rule == 1 || legacy ? .evenOdd : nil
                var subpath = Subpath(isClosed: closed, operation: operation, fillRule: fillRule)
                subpath.anchors.reserveCapacity(count)
                for _ in 0..<count {
                    let knot = try body.u16()
                    guard knot == linked || knot == linked + 1 else { throw IOError.corrupt("invalid PSD knot selector") }
                    let incoming = try readPoint(&body, size: size)
                    let anchor = try readPoint(&body, size: size)
                    let outgoing = try readPoint(&body, size: size)
                    subpath.anchors.append(PathAnchor(anchor, in: incoming, out: outgoing,
                                                      kind: knot == linked ? .smooth : .corner))
                }
                path.subpaths.append(subpath)
            case 1, 2, 4, 5:
                throw IOError.corrupt("PSD knot without a subpath")
            case 8:
                let flag = try record.u16()
                if flag <= 1 { initialFill = flag == 1 }
            default:
                break // Clipboard data and future standalone records.
            }
        }
        if path.subpaths.first?.operation == .combine,
           path.subpaths.first?.fillRule == nil, initialFill != true,
           !path.subpaths.dropFirst().contains(where: \.usesBooleanGeometry) {
            // The conventional first Combine record also encodes a single implicit winding component.
            path.subpaths[0].operation = nil
        }
        if let initialFill, initialFill != path.startsFilled { path.initialFill = initialFill }
        return path
    }

    /// The editable path of a layer's vector mask. An inverted mask, or records Chroma doesn't define,
    /// leave the file's cached coverage in use.
    static func vectorMask(_ body: inout ByteReader, size: IntSize, explicitInitialFill: Bool = false,
                           onRecovery: () -> Void = {}, onLoss: () -> Void = {}) throws -> VectorMask? {
        guard try body.u32() == 3 else { return nil }
        let flags = try body.u32()
        guard flags & ~6 == 0 else { return nil }
        // The block length may include alignment to four bytes. Never pass a partial
        // record to the path decoder, and protect unfamiliar tails on readable paths.
        let remainder = body.remaining % recordBytes
        var records = try body.section(body.remaining - remainder)
        if remainder > 0 {
            onRecovery()
            let tail = try body.bytes(remainder)
            if remainder != 2 || records.remaining.isMultiple(of: 4) || tail.contains(where: { $0 != 0 }) { onLoss() }
        }
        var check = records
        var started = false
        var initialFill: Bool?
        var leadingContinuation = false
        while check.remaining > 0 {
            var record = try check.section(recordBytes)
            switch try record.u16() {
            case 0, 3:
                let count = try record.u16()
                let operation = try record.i16()
                guard count > 0, (-1...3).contains(operation), (1...2).contains(try record.u16()) else { return nil }
                if !started { leadingContinuation = operation == -1 }
                started = true
                try check.skip(count * recordBytes)
            case 6: break
            case 8:
                let flag = try record.u16()
                guard flag <= 1 else { return nil }
                initialFill = flag == 1
            case 1, 2, 4, 5: return nil // Detached knot.
            default:
                guard started else { return nil }
                onRecovery()
                onLoss() // A future standalone record follows a complete contour.
            }
        }
        var path = try read(&records, name: "Vector Mask", size: size)
        if !started {
            // With no contours, even a zero fill is significant. Missing selector 8
            // leaves coverage unknown, so keep the existing fallback for that case.
            guard let initialFill else { return nil }
            path.initialFill = initialFill
            if !explicitInitialFill { onRecovery() }
        }
        // Selector 8 describes the empty mask. Once drawn, the first component
        // establishes coverage. A leading Subtract cuts a hole, Intersect keeps
        // its interior, and Combine and Exclude both start on an empty plane.
        let nativePlane = explicitInitialFill && remainder == 0
        if !nativePlane && leadingContinuation && path.startsFilled {
            onLoss() // There is no preceding operation to continue.
        }
        if !nativePlane, let first = path.subpaths.first?.operation {
            let full = first == .subtract || first == .intersect
            if path.startsFilled != full {
                path.initialFill = full
                onLoss() // Rewriting changes the empty mask's original fill flag.
            }
        }
        // A fixed-point rounding error at an integer edge can change the enclosing
        // pixel bounds and shift a layer-aligned gradient across the entire mask.
        func snap(_ point: CGPoint) -> CGPoint {
            func coordinate(_ value: Double, extent: Int) -> Double {
                let integral = value.rounded()
                return abs(value - integral) <= Double(extent) / (2 * scale) ? integral : value
            }
            return CGPoint(x: coordinate(point.x, extent: size.width), y: coordinate(point.y, extent: size.height))
        }
        mapPoints(in: &path, snap)
        return VectorMask(path: path, isEnabled: flags & 4 == 0, isLinked: flags & 2 == 0)
    }

    /// Aligned shapes round the origin and size of the path independently. The vertices
    /// and handles keep their relative positions within that frame.
    static func alignedShape(_ vector: VectorMask) -> VectorMask {
        let frame = vector.drawing.boundingBoxOfPath
        guard !frame.isEmpty, frame.width.rounded() > 0, frame.height.rounded() > 0 else { return vector }
        let origin = CGPoint(x: frame.minX.rounded(), y: frame.minY.rounded())
        let size = CGSize(width: frame.width.rounded(), height: frame.height.rounded())
        guard origin != frame.origin || size != frame.size else { return vector }
        // Divide first so the far edge lands exactly on the pixel boundary. Even one
        // extra ULP can change a layer-aligned gradient's enclosing rectangle.
        func align(_ point: CGPoint) -> CGPoint {
            CGPoint(x: origin.x + (point.x - frame.minX) / frame.width * size.width,
                    y: origin.y + (point.y - frame.minY) / frame.height * size.height)
        }
        var path = vector.path
        mapPoints(in: &path, align)
        return vector.replacingOutline(with: path) ?? vector
    }

    private static func mapPoints(in path: inout VectorPath, _ map: (CGPoint) -> CGPoint) {
        for i in path.subpaths.indices {
            for j in path.subpaths[i].anchors.indices {
                var anchor = path.subpaths[i].anchors[j]
                anchor.point = map(anchor.point)
                anchor.inHandle = map(anchor.inHandle)
                anchor.outHandle = map(anchor.outHandle)
                path.subpaths[i].anchors[j] = anchor
            }
        }
    }

    static func writeVectorMask(_ mask: VectorMask, size: IntSize, allowingProjectedOutline: Bool = false) throws -> Data? {
        // As on read, every contour needs at least one anchor.
        guard let path = mask.affinePath ?? (allowingProjectedOutline ? mask.outline : nil),
              !path.subpaths.isEmpty || path.initialFill != nil,
              path.subpaths.allSatisfy({ !$0.anchors.isEmpty }) else { return nil }
        var data = Data()
        data.appendBE(UInt32(3))
        let flags: UInt32 = (mask.isLinked ? 0 : 2) | (mask.isEnabled ? 0 : 4)
        data.appendBE(flags)
        data.append(try write(path, size: size))
        return data
    }

    private enum Operation: Int16 {
        case exclude = 0, combine = 1, subtract = 2, intersect = 3

        init(_ operation: PathOperation) {
            switch operation {
            case .exclude: self = .exclude
            case .combine: self = .combine
            case .subtract: self = .subtract
            case .intersect: self = .intersect
            }
        }

        var pathOperation: PathOperation {
            switch self {
            case .exclude: .exclude
            case .combine: .combine
            case .subtract: .subtract
            case .intersect: .intersect
            }
        }
    }

    private static func readPoint(_ body: inout ByteReader, size: IntSize) throws -> CGPoint {
        let y = Double(try body.i32()) / scale * Double(size.height)
        let x = Double(try body.i32()) / scale * Double(size.width)
        return CGPoint(x: x, y: y)
    }

    static func write(_ path: VectorPath, size: IntSize) throws -> Data {
        var body = Data()
        body.appendBE(UInt16(6)) // Path fill rule.
        body.append(Data(count: 24))
        body.appendBE(UInt16(8))
        body.appendBE(UInt16(path.startsFilled ? 1 : 0))
        body.append(Data(count: 22))
        let implicitWinding = !path.usesBooleanGeometry
        var componentRule: PathComponentFillRule?
        for (index, subpath) in path.subpaths.enumerated() {
            guard let count = UInt16(exactly: subpath.anchors.count) else {
                throw IOError.writeFailed("a PSD subpath can hold at most 65,535 anchors")
            }
            body.appendBE(UInt16(subpath.isClosed ? 0 : 3))
            body.appendBE(count)
            let operation = subpath.operation.map(Operation.init)?.rawValue
            body.appendBE(operation ?? (index == 0 && implicitWinding ? 1 : -1))
            if index == 0 || subpath.operation != nil { componentRule = subpath.fillRule }
            body.appendBE(UInt16((subpath.fillRule ?? componentRule) == .evenOdd ? 1 : 2))
            body.append(Data(count: 18))
            let linked = subpath.isClosed ? 1 : 4
            for anchor in subpath.anchors {
                body.appendBE(UInt16(anchor.kind == .smooth ? linked : linked + 1))
                for point in [anchor.inHandle, anchor.point, anchor.outHandle] {
                    try appendCoordinate(point.y, extent: size.height, to: &body)
                    try appendCoordinate(point.x, extent: size.width, to: &body)
                }
            }
        }
        return body
    }

    private static func appendCoordinate(_ value: CGFloat, extent: Int, to body: inout Data) throws {
        guard let encoded = encoded(value, extent: extent) else {
            throw IOError.writeFailed("a path coordinate is outside the PSD 8.24 fixed-point range")
        }
        body.appendBE(encoded)
    }

    /// `value` as a signed 8.24 fraction of the canvas side, or nil when it is out of range or not a number.
    private static func encoded(_ value: CGFloat, extent: Int) -> Int32? {
        Int32(exactly: (Double(value) / Double(extent) * scale).rounded())
    }

    /// Legacy resource name. The document's pths block carries the full Unicode name.
    static func resourceName(_ name: String) -> Data {
        Data(name.unicodeScalars.prefix(255).map { $0.isASCII ? UInt8($0.value) : UInt8(ascii: "?") })
    }

    static func readName(_ bytes: Data) -> String {
        String(data: bytes, encoding: .utf8) ?? String(data: bytes, encoding: .macOSRoman) ?? ""
    }

    static func unicodeNames(_ body: inout ByteReader) throws -> [String?] {
        try PSDDescriptor.readVersioned(&body).objects("pathList").map { $0.text("pathUnicodeName") }
    }

    static func writeUnicodeNames(_ paths: [VectorPath], large: Bool) throws -> Data {
        guard !paths.isEmpty else { return Data() }
        let entries = paths.map { path in
            PSDDescriptor.Value.object(PSDDescriptor(type: "pathInfoClass", entries: [("pathUnicodeName", .text(path.name))]))
        }
        let body = PSDDescriptor(type: "pathsDataClass", entries: [("pathList", .list(entries))]).versionedBytes()
        var tag = Data()
        try PSDStructure.appendTaggedBlock("pths", body, to: &tag, alignment: 4, large: large)
        return tag
    }

    enum Selection {
        case workPath
        case savedPath(String)
        case target

        static func read(_ body: inout ByteReader) throws -> Selection? {
            let references = try PSDDescriptor.readVersioned(&body).references("null")
            guard references.count == 1 else { return nil }
            switch references[0] {
            case .property(type: "Path", key: "WrPt"), .enumerated(type: "Path", kind: "Path", id: "WrPt"):
                return .workPath
            case .named(type: "Path", name: let name):
                return .savedPath(name)
            case .enumerated(type: "Path", kind: "Ordn", id: "Trgt"):
                return .target
            default:
                return nil
            }
        }

        func resolve(in document: Document) -> UUID? {
            switch self {
            case .workPath: return document.workPath?.id
            case .savedPath(let name):
                let matches = document.paths.filter { $0.name == name }
                return matches.count == 1 ? matches.first?.id : nil
            case .target:
                guard document.paths.count + (document.workPath == nil ? 0 : 1) == 1 else { return nil }
                return document.workPath?.id ?? document.paths.first?.id
            }
        }
    }

    static func writeSelection(_ document: Document) -> Data? {
        guard let path = document.activePathID.flatMap(document.path) else { return nil }
        let reference: PSDDescriptor.Reference
        if path.id == document.workPath?.id {
            reference = .property(type: "Path", key: "WrPt")
        } else {
            guard document.paths.lazy.filter({ $0.name == path.name }).prefix(2).count == 1 else { return nil }
            reference = .named(type: "Path", name: path.name)
        }
        return PSDDescriptor(type: "null", entries: [("null", .reference([reference]))]).versionedBytes()
    }
}
