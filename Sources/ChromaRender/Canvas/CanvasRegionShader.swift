extension ShaderSources {
    static let canvasRegion = canvasRegion(managed: false)

    static func canvasRegion(managed: Bool, exposure: Bool = false, extendsInput: Bool = false) -> String {
        let fragments = canvasRegionFragment(managed: managed, exposure: exposure, extendsInput: extendsInput)
            + (managed ? "" : canvasRegionFragment(managed: false, exposure: true, extendsInput: false))
        return """
    struct CanvasRegionUniforms {
        float3x3 viewToDoc;
        float2 docSize;
        float2 pointsPerDocumentPixel;
        float4 pasteboard;
        float4 selectionRect;
        float zoom;
        float phase;
        uint showGrid;
        float exposureGain;
        float4 imageRect;
        float4 overviewRect;
        float2 checker;
        float exposureGamma;
    };

    \(fragments)
    \(canvasRegionAnts)
    """
    }

    private static func canvasRegionFragment(managed: Bool, exposure: Bool, extendsInput: Bool) -> String {
        let name = exposure ? "chroma_canvas_exposure_fragment" : "chroma_canvas_region_fragment"
        let conversion = extendsInput ? """
        if (pixel.a > 0) {
            const float4 straight = pixel / pixel.a;
            const float magnitude = max(1.0, max(straight.r, max(straight.g, straight.b)));
            pixel.rgb = applyStages(float4(straight.rgb / magnitude, 1.0), table, curves).rgb * (pixel.a * magnitude);
        } else {
            pixel.rgb = 0;
        }
        """ : "pixel.rgb = pixel.a > 0 ? applyStages(pixel / pixel.a, table, curves).rgb * pixel.a : float3(0);"
        return """

    fragment float4 \(name)(QuadVertexOut in [[stage_in]],
                                                  constant CanvasRegionUniforms &u [[buffer(0)]],
                                                  texture2d<float> image [[texture(0)]],
                                                  texture2d<float> overview [[texture(1)]]
                                                  \(managed ? ", texture3d<float> table [[texture(2)]], device const float* curves [[buffer(1)]]" : "")) {
        const float2 viewPx = in.position.xy;
        const float2 dp = (u.viewToDoc * float3(viewPx, 1.0)).xy;
        const float docPerPixel = length(u.viewToDoc[0].xy);

        if (any(dp < 0.0) || any(dp >= u.docSize)) {
            float2 toEdge = min(dp, u.docSize - dp);
            float outside = length(max(-toEdge, 0.0)) / docPerPixel;
            float shadow = 0.24 * (1.0 - smoothstep(1.0, 4.0, outside));
            return float4(u.pasteboard.rgb * (1.0 - shadow), 1.0);
        }

        // Align to the document axes while keeping an eight-point square on screen.
        const int2 cell = int2(floor(dp * u.pointsPerDocumentPixel / 8.0));
        const float checker = ((cell.x + cell.y) & 1) ? u.checker.x : u.checker.y;
        constexpr sampler nearest(filter::nearest, address::clamp_to_edge);
        constexpr sampler smooth(filter::linear, mip_filter::linear, address::clamp_to_edge);
        const float2 local = dp - u.imageRect.xy;
        float4 pixel(0.0);
        if (all(local >= 0.0) && all(local < u.imageRect.zw)) {
            const float2 uv = local / u.imageRect.zw;
            if (u.zoom >= 2.0) {
                pixel = image.sample(nearest, uv);
            } else {
                const float2 dx = u.viewToDoc[0].xy / u.imageRect.zw;
                const float2 dy = u.viewToDoc[1].xy / u.imageRect.zw;
                const float2 imageSize(image.get_width(), image.get_height());
                const float2 footprint = (abs(dx) + abs(dy)) * imageSize;
                if (all(footprint < 1.0)) {
                    // During magnification, blend only where this device pixel crosses a texel edge.
                    // The remap fits that transition to the pixel footprint with one bilinear lookup.
                    const float2 texel = uv * imageSize;
                    const float2 edge = round(texel);
                    const float2 offset = clamp((texel - edge) / footprint, -0.5, 0.5);
                    pixel = image.sample(smooth, (edge + offset) / imageSize, level(0));
                } else {
                    pixel = image.sample(smooth, uv, gradient2d(dx, dy));
                }
            }
        } else if (all(u.overviewRect.zw > 0.0)) {
            pixel = overview.sample(smooth, (dp - u.overviewRect.xy) / u.overviewRect.zw, level(0));
        }
        \(managed ? conversion : "")
        \(exposure ? canvasExposure : "")
        float3 rgb = pixel.rgb + checker * (1.0 - pixel.a);

        if (u.showGrid) {
            float2 within = fract(dp);
            float2 dist = min(within, 1.0 - within);
            float pixels = min(dist.x, dist.y) / docPerPixel;
            rgb *= 1.0 - 0.23 * (1.0 - smoothstep(0.25, 0.75, pixels));
        }

        return float4(rgb, 1.0);
    }

    """
    }

    private static let canvasExposure = """
        if (u.exposureGamma == 1.0) {
            pixel.rgb *= u.exposureGain;
        } else if (u.exposureGain != 1.0 && pixel.a > 0.0) {
            if (u.exposureGamma > 0.0) {
                pixel.rgb *= pow(u.exposureGain, 1.0 / u.exposureGamma);
            } else {
                const float3 encoded = abs(pixel.rgb / pixel.a);
                const float3 light = select(pow((encoded + 0.055) / 1.055, float3(2.4)), encoded / 12.92, encoded <= 0.04045);
                const float3 gained = light * u.exposureGain;
                const float3 result = select(1.055 * pow(gained, float3(1.0 / 2.4)) - 0.055, 12.92 * gained, gained <= 0.0031308);
                pixel.rgb = copysign(result, pixel.rgb) * pixel.a;
            }
        }
    """

    private static let canvasRegionAnts = """
    fragment float4 chroma_canvas_ants_fragment(QuadVertexOut in [[stage_in]],
                                                constant CanvasRegionUniforms &u [[buffer(0)]],
                                                texture2d<float> edges [[texture(0)]]) {
        const float2 dp = (u.viewToDoc * float3(in.position.xy, 1.0)).xy;
        if (any(dp < 0.0) || any(dp >= u.docSize)) return float4(0.0);
        const float docPerPixel = length(u.viewToDoc[0].xy);
        float2 p = dp - u.selectionRect.xy;
        if (all(p >= 0.0) && all(p < u.selectionRect.zw)) {
            float2 edgeSize(edges.get_width(), edges.get_height());
            float4 strengths;
            if (docPerPixel <= 1.0 && all(edgeSize == u.selectionRect.zw)) {
                float2 within = fract(p);
                float4 distances(within.x, 1.0 - within.x, within.y, 1.0 - within.y);
                strengths = edges.read(uint2(p)) * (1.0 - smoothstep(0.5, 1.5, distances / docPerPixel));
            } else {
                constexpr sampler contour(filter::linear, mip_filter::linear, address::clamp_to_zero);
                float texelsPerPixel = docPerPixel * max(edgeSize.x / u.selectionRect.z, edgeSize.y / u.selectionRect.w);
                strengths = edges.sample(contour, p / u.selectionRect.zw, level(log2(max(1.0, texelsPerPixel)))) * docPerPixel;
            }
            float vertical = max(strengths.x, strengths.y), horizontal = max(strengths.z, strengths.w);
            float dash = (vertical > horizontal ? dp.y : dp.x) * u.zoom + u.phase;
            float ink = fract(dash / 8.0) < 0.5 ? 0.05 : 0.97;
            float alpha = saturate(max(vertical, horizontal));
            return float4(float3(ink * alpha), alpha);
        }
        return float4(0.0);
    }
    """
}
