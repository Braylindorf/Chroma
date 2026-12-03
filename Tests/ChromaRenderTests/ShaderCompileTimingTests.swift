import Foundation
import Testing
@testable import ChromaRender

@Suite struct ShaderCompileTimingTests {
    @Test func logsLibraryCompileTime() throws {
        let t0 = Date()
        _ = try MetalContext()
        print("SHADER_COMPILE_SECONDS", Date().timeIntervalSince(t0))
    }
}
