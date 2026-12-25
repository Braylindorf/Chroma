// Shared Metal state and helpers for compositing and filters.
import ChromaCore
import CryptoKit
import Foundation
import Metal

public enum RenderError: Error, CustomStringConvertible {
    case noDevice
    case shaderCompile(String)
    case missingFunction(String)
    case textureAllocation(IntSize)
    case canvasSize(IntSize, limit: Int)
    case commandFailure(String?)
    public var description: String {
        switch self {
        case .noDevice: "This Mac has no Metal device."
        case .shaderCompile(let m): "Shader compile failed: \(m)"
        case .missingFunction(let n): "Missing shader function \(n)"
        case .canvasSize(let size, let limit): "Metal cannot render a \(size) canvas. Both dimensions must be between 1 and \(limit) pixels."
        case .commandFailure(let message): "Metal rendering failed: \(message ?? "Could not create a command encoder or buffer.")"
        case .textureAllocation(let s): "Couldn't allocate a \(s) texture."
        }
    }
}

/// Shared Metal state: device, queue, the compiled shader library and pipeline caches.
public final class MetalContext: @unchecked Sendable {
    public static let shared: MetalContext = {
        do { return try MetalContext() } catch { fatalError("Chroma needs Metal: \(error)") }
    }()

    /// Reuses a validated or compiled shader library across contexts on the same device and source digest.
    private final class LibraryCache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String: any MTLLibrary] = [:]

        func library(for key: String, build: () throws -> any MTLLibrary) throws -> any MTLLibrary {
            lock.lock()
            if let existing = entries[key] {
                lock.unlock()
                return existing
            }
            lock.unlock()
            let built = try build()
            lock.lock()
            defer { lock.unlock() }
            if let existing = entries[key] { return existing }
            entries[key] = built
            return built
        }
    }
    private static let libraryCache = LibraryCache()

    public let device: any MTLDevice
    public let queue: any MTLCommandQueue
    public let library: any MTLLibrary
    let metal4Frames: Metal4FrameQueue?
    let layerTextures = LayerTextureStore()
    let profileDisplays = ProfileDisplayCache()
    let displayOverview = DisplayOverview()

    private let lock = NSLock()
    private var dummyTexture: (any MTLTexture)?
    private var dummyResidency: Metal4Residency.Lease?
    private var computeCache: [String: any MTLComputePipelineState] = [:]
    private var renderCache: [String: any MTLRenderPipelineState] = [:]

    public convenience init() throws {
        try self.init(frameBackend: ProcessInfo.processInfo.environment["CHROMA_METAL_BACKEND"])
    }

    init(frameBackend: String?) throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw RenderError.noDevice
        }
        self.device = device
        self.queue = queue
        // Metal 4 is the display backend on GPUs that support it; `CHROMA_METAL_BACKEND=legacy` keeps the
        // legacy queue as a fallback and A/B switch.
        self.metal4Frames = frameBackend == "legacy" ? nil : Metal4FrameQueue(device: device)
        let source = ShaderSources.complete
        let sourceDigest = Self.sha256(Data(source.utf8))
        let cacheKey = "\(device.registryID)|\(sourceDigest)"
        library = try Self.libraryCache.library(for: cacheKey) {
            for resources in Self.shaderResourceDirectories() {
                if let bundled = Self.bundledLibrary(device: device, sourceDigest: sourceDigest, resources: resources) {
                    return bundled
                }
            }
            let options = MTLCompileOptions()
            options.mathMode = .fast
            options.languageVersion = .version3_2
            do {
                return try device.makeLibrary(source: source, options: options)
            } catch {
                throw RenderError.shaderCompile("\(error)")
            }
        }
    }

    private static func shaderResourceDirectories() -> [URL] {
        var directories: [URL] = []
        if let path = ProcessInfo.processInfo.environment["CHROMA_SHADERS_DIR"], !path.isEmpty {
            directories.append(URL(fileURLWithPath: path, isDirectory: true))
        }
        if let bundleResources = Bundle.main.resourceURL {
            directories.append(bundleResources)
        }
        return directories
    }

    static func bundledLibrary(device: any MTLDevice, source: String, resources: URL?) -> (any MTLLibrary)? {
        bundledLibrary(device: device, sourceDigest: sha256(Data(source.utf8)), resources: resources)
    }

    private static func bundledLibrary(device: any MTLDevice, sourceDigest: String, resources: URL?) -> (any MTLLibrary)? {
        guard let resources,
              let manifest = try? String(contentsOf: resources.appendingPathComponent("ChromaShaders.sha256"), encoding: .utf8)
        else { return nil }
        let hashes = manifest.split(whereSeparator: \.isWhitespace)
        guard hashes.count == 2, hashes[0] == sourceDigest,
              let bytes = try? Data(contentsOf: resources.appendingPathComponent("ChromaShaders.metallib")),
              hashes[1] == sha256(bytes),
              let library = try? device.makeLibrary(data: bytes.withUnsafeBytes { DispatchData(bytes: $0) })
        else { return nil }
        library.label = "Chroma bundled shaders"
        return library
    }

    private static func sha256(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    /// Cached compute pipeline for a kernel function name.
    public func computePipeline(_ name: String) throws -> any MTLComputePipelineState {
        lock.lock(); defer { lock.unlock() }
        if let p = computeCache[name] { return p }
        guard let fn = library.makeFunction(name: name) else { throw RenderError.missingFunction(name) }
        let p = try device.makeComputePipelineState(function: fn)
        computeCache[name] = p
        return p
    }

    /// Cached render pipeline (premultiplied source-over blending when `blending` is true).
    public func renderPipeline(vertex: String, fragment: String, pixelFormat: MTLPixelFormat,
                               blending: Bool = false) throws -> any MTLRenderPipelineState {
        let key = "\(vertex)|\(fragment)|\(pixelFormat.rawValue)|\(blending)"
        lock.lock(); defer { lock.unlock() }
        if let p = renderCache[key] { return p }
        guard let v = library.makeFunction(name: vertex) else { throw RenderError.missingFunction(vertex) }
        guard let f = library.makeFunction(name: fragment) else { throw RenderError.missingFunction(fragment) }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = v
        d.fragmentFunction = f
        d.colorAttachments[0].pixelFormat = pixelFormat
        if blending {
            let a = d.colorAttachments[0]!
            a.isBlendingEnabled = true
            a.rgbBlendOperation = .add; a.alphaBlendOperation = .add
            a.sourceRGBBlendFactor = .one; a.sourceAlphaBlendFactor = .one
            a.destinationRGBBlendFactor = .oneMinusSourceAlpha; a.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        }
        let p = try device.makeRenderPipelineState(descriptor: d)
        renderCache[key] = p
        return p
    }

    /// Private-storage-free texture usable from CPU and GPU (Apple silicon unified memory).
    public func makeTexture(width: Int, height: Int, format: MTLPixelFormat = .rgba16Float,
                            usage: MTLTextureUsage = [.shaderRead, .shaderWrite, .renderTarget]) throws -> any MTLTexture {
        try makeTexture(width: width, height: height, format: format, usage: usage, mipmapped: false)
    }

    private func makeTexture(width: Int, height: Int, format: MTLPixelFormat, usage: MTLTextureUsage,
                             mipmapped: Bool) throws -> any MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: max(1, width),
                                                        height: max(1, height), mipmapped: mipmapped)
        d.usage = usage
        d.storageMode = .shared
        guard let t = device.makeTexture(descriptor: d) else { throw RenderError.textureAllocation(IntSize(width: width, height: height)) }
        return t
    }

    /// Uploads a PixelBuffer into a new rgba16Float texture.
    public func makeTexture(_ buffer: PixelBuffer) throws -> any MTLTexture {
        let t = try makeTexture(width: buffer.width, height: buffer.height)
        upload(buffer, to: t, at: .zero)
        return t
    }

    /// Writes `buffer` into `texture` with its top-left at `origin` (clipped to the texture).
    public func upload(_ buffer: PixelBuffer, to texture: any MTLTexture, at origin: IntPoint) {
        let r = IntRect(origin: origin, size: buffer.size).intersection(IntRect(x: 0, y: 0, width: texture.width, height: texture.height))
        guard !r.isEmpty else { return }
        let sub = (r.size == buffer.size) ? buffer : buffer.cropped(to: r.offsetBy(dx: -origin.x, dy: -origin.y))
        let region = MTLRegionMake2D(r.x, r.y, r.width, r.height)
        if texture.pixelFormat == .rgba32Float {
            let floats = sub.data.map(Float.init)
            floats.withUnsafeBytes { raw in
                texture.replace(region: region, mipmapLevel: 0, withBytes: raw.baseAddress!,
                                bytesPerRow: r.width * PixelFormat.rgba32f.bytesPerPixel)
            }
        } else {
            sub.data.withUnsafeBytes { raw in
                texture.replace(region: region, mipmapLevel: 0, withBytes: raw.baseAddress!, bytesPerRow: sub.bytesPerRow)
            }
        }
    }

    /// Copies a floating-point RGBA texture into a half-float working buffer. The texture must be shared and idle.
    public func readback(_ texture: any MTLTexture, rect: IntRect? = nil) -> PixelBuffer {
        let r = (rect ?? IntRect(x: 0, y: 0, width: texture.width, height: texture.height))
            .intersection(IntRect(x: 0, y: 0, width: texture.width, height: texture.height))
        var out = PixelBuffer(width: max(0, r.width), height: max(0, r.height))
        guard !r.isEmpty else { return out }
        let region = MTLRegionMake2D(r.x, r.y, r.width, r.height)
        if texture.pixelFormat == .rgba32Float {
            let pixels = [Float](unsafeUninitializedCapacity: r.area * 4) { buffer, initialized in
                texture.getBytes(buffer.baseAddress!, bytesPerRow: r.width * PixelFormat.rgba32f.bytesPerPixel,
                                 from: region, mipmapLevel: 0)
                initialized = buffer.count
            }
            out.data = pixels.map(Float16.init)
        } else {
            let bpr = out.bytesPerRow
            out.data.withUnsafeMutableBytes { raw in
                texture.getBytes(raw.baseAddress!, bytesPerRow: bpr, from: region, mipmapLevel: 0)
            }
        }
        return out
    }
}

extension MetalContext {
    /// Uploads an immutable single-channel image or a crop of it.
    func makeGrayTexture(_ buffer: GrayBuffer, rect: IntRect, mipmapped: Bool = false) throws -> (any MTLTexture)? {
        guard !rect.isEmpty else { return nil }
        let texture = try makeTexture(width: rect.width, height: rect.height, format: .r8Unorm, usage: .shaderRead,
                                      mipmapped: mipmapped)
        buffer.data.withUnsafeBytes { raw in
            guard let start = raw.baseAddress else { return }
            texture.replace(region: MTLRegionMake2D(0, 0, rect.width, rect.height), mipmapLevel: 0,
                            withBytes: start.advanced(by: rect.y * buffer.width + rect.x), bytesPerRow: buffer.width)
        }
        return texture
    }

    /// Uploads mask coverage at its stored precision.
    func makeMaskTexture(_ mask: LayerMask, rect: IntRect, mipmapped: Bool = false) throws -> (any MTLTexture)? {
        guard !rect.isEmpty else { return nil }
        guard let (words, source) = mask.wordPlane(for: rect) else {
            let (bytes, source) = mask.bytePlane(for: rect)
            return try makeGrayTexture(bytes, rect: source, mipmapped: mipmapped)
        }
        let texture = try makeTexture(width: rect.width, height: rect.height, format: .r16Unorm, usage: .shaderRead,
                                      mipmapped: mipmapped)
        words.data.withUnsafeBufferPointer { raw in
            guard let start = raw.baseAddress else { return }
            texture.replace(region: MTLRegionMake2D(0, 0, rect.width, rect.height), mipmapLevel: 0,
                            withBytes: start + source.y * words.size.width + source.x, bytesPerRow: words.size.width * 2)
        }
        return texture
    }

}

extension MetalContext {
    func compositeDummy() throws -> any MTLTexture {
        lock.lock()
        defer { lock.unlock() }
        if let dummyTexture { return dummyTexture }
        let texture = try makeTexture(width: 1, height: 1, usage: .shaderRead)
        dummyTexture = texture
        dummyResidency = registerDisplayResource(texture)
        return texture
    }
}

func dispatch(_ encoder: any MTLComputeCommandEncoder, pipeline: any MTLComputePipelineState, size: IntSize) {
    let width = pipeline.threadExecutionWidth
    let height = min(8, pipeline.maxTotalThreadsPerThreadgroup / width)
    encoder.dispatchThreads(MTLSize(width: size.width, height: size.height, depth: 1),
                            threadsPerThreadgroup: MTLSize(width: width, height: height, depth: 1))
}

extension MetalContext {
    func makeDisplayBuffer(bytes: UnsafeRawPointer, length: Int) -> (any MTLBuffer)? {
        if let buffer = metal4Frames?.displayHeaps?.makeBuffer(length: length) {
            buffer.contents().copyMemory(from: bytes, byteCount: length)
            return buffer
        }
        return device.makeBuffer(bytes: bytes, length: length, options: .storageModeShared)
    }

    func makeDisplayTexture(_ descriptor: MTLTextureDescriptor,
                            usage: DisplayHeapPool.Usage = .display) -> (any MTLTexture)? {
        metal4Frames?.displayHeaps?.makeTexture(descriptor, usage: usage) ?? device.makeTexture(descriptor: descriptor)
    }

    func makeCompositeTexture(_ size: IntSize, storage: MTLStorageMode, mipmapped: Bool = false,
                              forDisplay: Bool = false, format: MTLPixelFormat = .rgba16Float) throws -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format,
            width: size.width, height: size.height, mipmapped: mipmapped)
        descriptor.storageMode = storage
        descriptor.usage = [.shaderRead, .shaderWrite]
        let texture = forDisplay ? makeDisplayTexture(descriptor) : device.makeTexture(descriptor: descriptor)
        guard let result = texture else { throw RenderError.textureAllocation(size) }
        return result
    }

    func mipViews(of texture: any MTLTexture) throws -> [any MTLTexture] {
        guard texture.mipmapLevelCount > 1 else { return [] }
        return try (0..<texture.mipmapLevelCount).map { level in
            guard let view = texture.makeTextureView(pixelFormat: texture.pixelFormat, textureType: .type2D,
                                                     levels: level..<(level + 1), slices: 0..<1) else {
                throw RenderError.textureAllocation(IntSize(width: texture.width, height: texture.height))
            }
            return view
        }
    }
}

extension PixelFormat {
    var metalFormat: MTLPixelFormat {
        switch self { case .rgba8: .rgba8Unorm; case .rgba16f: .rgba16Float; case .rgba16u: .rgba16Unorm; case .rgba32f: .rgba32Float }
    }
}
