import ChromaCore
import Metal
import Testing
@testable import ChromaRender

@Suite struct AdjustmentTableTests {
    private static func settings(_ brightness: Float, earlier: Bool = false) -> BrightnessContrastParams {
        var params = BrightnessContrastParams(brightness: brightness, contrast: 12)
        params.usesEarlierFormula = earlier
        return params
    }

    /// Every pass has an `AdjustmentGPU` of its own.
    @Test func passesShareTheirTables() throws {
        let tables = BrightnessContrastTables(), context = MetalContext.shared
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 1, height: 1, mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite]
        let input = try #require(context.device.makeTexture(descriptor: descriptor))
        let output = try #require(context.device.makeTexture(descriptor: descriptor))
        for _ in 0..<3 {
            let command = try #require(context.queue.makeCommandBuffer()), gpu = AdjustmentGPU(context: context, tables: tables)
            for params in [Self.settings(-45), Self.settings(-45, earlier: true), Self.settings(45)] {
                try gpu.encode(.brightnessContrast(params), input: input, output: output, commandBuffer: command)
            }
            command.commit()
        }
        #expect(tables.counts == (3, 3))
    }

    @Test func aSliderBuildsOneTableAFrame() {
        let tables = BrightnessContrastTables()
        for frame in 0..<200 {
            for layer in 0..<7 { _ = tables.rows(for: Self.settings(-10 - Float(layer))) }
            _ = tables.rows(for: Self.settings(-40 - Float(frame) / 2))
        }
        #expect(tables.counts == (207, BrightnessContrastTables.limit))
    }

    @Test func tablesStayApartWhenManyEncodersAskAtOnce() async {
        let tables = BrightnessContrastTables(), values = (0..<100).map { Float($0) - 50 }
        await withTaskGroup(of: Void.self) { group in
            for start in 0..<8 {
                group.addTask {
                    for index in values.indices {
                        let value = values[(index + start * 13) % values.count], params = Self.settings(value, earlier: start % 2 == 1)
                        let rows = tables.rows(for: params), middle = (rows.count - 1) / 2
                        let expected = AdjustmentMath.apply(.brightnessContrast(params), to: SIMD4(0.5, 0.5, 0.5, 1)).x
                        #expect(rows.count == (value < 0 && start % 2 == 0 ? 4097 : 1025) && rows[0].y == Float(rows.count - 1))
                        #expect(abs(rows[middle].x - expected) < 1e-5)
                    }
                }
            }
        }
        #expect(tables.counts.kept == BrightnessContrastTables.limit)
    }
}
