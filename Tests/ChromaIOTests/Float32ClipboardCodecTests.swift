import ChromaCore
@testable import ChromaIO
import Darwin
import Foundation
import ObjectiveC
import Testing

@Suite struct Float32ClipboardCodecTests {
    private let size = IntSize(width: 3, height: 2)
    private let pixel = SIMD4<Float>(2.30987, -0.01293, 0.28913, 0.910023)

    @Test func inMemoryClipboardOmitsPreviewButReadsTheLegacyEncoding() throws {
        var raster = RasterContent(format: .rgba32f)
        raster.surface.fill(premultiplied: pixel, in: IntRect(size: size))
        let profile = WorkingColorProfile.displayP3
        let data = try DocumentIO.encodeFloat32Clipboard(raster, size: size, profile: profile)
        #expect(try previewLength(data) == 0)
        #expect(try DocumentIO.decodeFloat32Clipboard(data).activeLayer?.raster?.pixel(atDocument: .zero) == pixel)
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("legacy.chroma")
            let doc = Document(size: size, workingProfile: profile, pixelFormat: .rgba32f,
                               layers: [Layer(name: "Clipboard", content: .pixels(raster))])
            try NativeDocument.write(doc, to: url)
            let legacy = try Data(contentsOf: url)
            #expect(try previewLength(legacy) > 0)
            let reopened = try DocumentIO.decodeFloat32Clipboard(legacy)
            #expect(reopened.colorProfile.digest == profile.digest)
            #expect(reopened.activeLayer?.raster?.pixel(atDocument: .zero) == pixel)
        }
    }

    @Test func privateReaderRefusesOutOfBoundsTilesAndNonImageLayout() throws {
        var raster = RasterContent(format: .rgba32f)
        raster.surface.fill(premultiplied: pixel, in: IntRect(x: Tile.size, y: 0, width: 1, height: 1))
        let doc = Document(size: size, pixelFormat: .rgba32f,
                           layers: [Layer(name: "Offset", content: .pixels(raster))])
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("invalid.chroma")
            try NativeDocument.write(doc, to: url)
            #expect(throws: IOError.self) { try DocumentIO.decodeFloat32Clipboard(Data(contentsOf: url)) }
            var layered = doc
            layered.layers.append(Layer(name: "Non-image", content: .solidColor(.black)))
            try NativeDocument.write(layered, to: url)
            #expect(throws: IOError.self) { try DocumentIO.decodeFloat32Clipboard(Data(contentsOf: url)) }
        }
    }

    @Test(arguments: [
        (SIMD4<Float>(.nan, 0, 0, 1), IntPoint.zero, ColorMode.rgb),
        (SIMD4<Float>(0, .infinity, 0, 1), IntPoint.zero, ColorMode.rgb),
        (SIMD4<Float>(0.2, 0.2, 0.2, 1.5), IntPoint.zero, ColorMode.rgb),
        (SIMD4<Float>(0.2, 0.2, 0.2, -0.1), IntPoint.zero, ColorMode.rgb),
        (SIMD4<Float>(0.2, 0.3, 0.2, 1), IntPoint.zero, ColorMode.grayscale),
        (SIMD4<Float>(0.2, 0.2, 0.2, 1), IntPoint(x: 5, y: 0), ColorMode.rgb),
    ])
    func privateReaderRefusesSamplesItCannotPaste(sample: SIMD4<Float>, at point: IntPoint, mode: ColorMode) throws {
        var raster = RasterContent(format: .rgba32f)
        raster.surface.fill(premultiplied: SIMD4<Float>(0.4, 0.4, 0.4, 1), in: IntRect(size: size))
        raster.surface.fill(premultiplied: sample, in: IntRect(x: point.x, y: point.y, width: 1, height: 1))
        let data = try DocumentIO.encodeFloat32Clipboard(raster, size: size, profile: .sRGB, mode: mode)
        #expect(throws: IOError.self) { try DocumentIO.decodeFloat32Clipboard(data) }
    }

    @Test func encodingNeverTouchesTheTemporaryDirectory() async {
        await #expect(processExitsWith: .success) {
            try withIOTestDirectory { directory in
                // Foundation can ignore TMPDIR on macOS. Redirect its getter in this child only.
                let getter = try #require(class_getInstanceMethod(FileManager.self, #selector(getter: FileManager.temporaryDirectory)))
                let redirect: @convention(block) (FileManager) -> NSURL = { _ in directory as NSURL }
                let implementation = imp_implementationWithBlock(redirect)
                let original = method_setImplementation(getter, implementation)
                defer {
                    method_setImplementation(getter, original)
                    imp_removeBlock(implementation)
                }
                try #require(FileManager.default.temporaryDirectory == directory)
                let fd = open(directory.path, O_EVTONLY)
                try #require(fd >= 0)
                defer { close(fd) }
                let queue = kqueue()
                try #require(queue >= 0)
                defer { close(queue) }
                var change = kevent(ident: UInt(fd), filter: Int16(EVFILT_VNODE), flags: UInt16(EV_ADD | EV_CLEAR),
                                    fflags: UInt32(NOTE_WRITE), data: 0, udata: nil)
                try #require(kevent(queue, &change, 1, nil, 0, nil) == 0)

                let size = IntSize(width: 3, height: 2)
                var raster = RasterContent(format: .rgba32f)
                raster.surface.fill(premultiplied: SIMD4<Float>(1.7, 1.7, 1.7, 0.9), in: IntRect(size: size))
                _ = try DocumentIO.encodeFloat32Clipboard(raster, size: size, profile: .sRGB)

                var event = kevent()
                var nonblocking = timespec()
                try #require(kevent(queue, nil, 0, &event, 1, &nonblocking) == 0)
            }
        }
    }

    private func previewLength(_ data: Data) throws -> Int {
        var header = ByteReader(data)
        try header.skip(12)
        let manifestOffset = try header.u64()
        let manifestLength = try header.u64()
        _ = try header.u32()
        let preview = try header.u32()
        var directory = ByteReader(data)
        try directory.skip(manifestOffset + manifestLength + preview * 24 + 8)
        return try directory.u64()
    }
}
