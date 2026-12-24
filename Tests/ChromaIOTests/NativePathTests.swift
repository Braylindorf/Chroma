import ChromaCore
import CoreGraphics
import Foundation
import Testing
@testable import ChromaIO

@Suite struct NativePathTests {
    @Test func optionalPathsRoundTripWithoutChangingContainerVersion() throws {
        try withIOTestDirectory { directory in
            var doc = Document(size: IntSize(width: 48, height: 36), pixelFormat: .rgba8)
            let plain = directory.appendingPathComponent("plain.chroma")
            try DocumentIO.writeNative(doc, to: plain)
            let oldManifest = try NativeAnnotationsTests.manifest(plain)
            for key in ["workPath", "paths", "activePathID"] { #expect(oldManifest[key] == nil) }
            let old = try DocumentIO.read(from: plain)
            #expect(old.workPath == nil && old.paths.isEmpty && old.activePathID == nil)

            let anchor = PathAnchor(CGPoint(x: -4.5, y: 9), in: CGPoint(x: -8, y: 5),
                                    out: CGPoint(x: 2, y: 11), kind: .smooth)
            let subpath = Subpath(anchors: [anchor, PathAnchor(CGPoint(x: 49, y: 23))], isClosed: true)
            doc.workPath = VectorPath(name: "Work Path", subpaths: [subpath])
            let saved = VectorPath(name: "Cutout", subpaths: [subpath, Subpath(anchors: [anchor])])
            doc.paths = [saved, VectorPath(name: "Empty")]
            doc.activePathID = saved.id
            let url = directory.appendingPathComponent("paths.chroma")
            try DocumentIO.writeNative(doc, to: url)
            let originalHeader = try Data(contentsOf: plain).prefix(12)
            let newHeader = try Data(contentsOf: url).prefix(12)
            #expect(newHeader == originalHeader)
            let loaded = try DocumentIO.read(from: url)
            #expect(loaded.workPath == doc.workPath)
            #expect(loaded.paths == doc.paths)
            #expect(loaded.activePathID == saved.id)
        }
    }

    @Test func rejectsInvalidPathCoordinatesAndDuplicateIDs() throws {
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("invalid.chroma")
            let valid = Document(size: IntSize(width: 8, height: 8))
            try DocumentIO.writeNative(valid, to: url)
            let previous = try Data(contentsOf: url)
            let path = VectorPath(name: "Duplicate")
            let invalid = VectorPath(name: "Work Path", subpaths: [
                Subpath(anchors: [PathAnchor(CGPoint(x: Double.nan, y: 3))])
            ])
            for duplicate in [false, true] {
                var doc = valid
                doc.workPath = duplicate ? path : invalid
                doc.paths = duplicate ? [path] : []
                #expect(throws: IOError.self) { try DocumentIO.writeNative(doc, to: url) }
                #expect(try Data(contentsOf: url) == previous)

                // Exercise the loader independently now that Save refuses both inputs.
                let encoder = JSONEncoder()
                encoder.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "+Inf", negativeInfinity: "-Inf", nan: "NaN")
                let stored = try JSONSerialization.jsonObject(with: encoder.encode(doc.workPath))
                do {
                    _ = try NativeDamageTests().reading(from: valid) { manifest in
                        manifest["workPath"] = stored
                        if duplicate { manifest["paths"] = [stored] }
                    }
                    Issue.record("Read invalid document paths")
                } catch IOError.corrupt(let reason) {
                    #expect(reason.contains(duplicate ? "duplicate document path ID" : "non-finite document path"))
                }
            }
        }
    }
}
