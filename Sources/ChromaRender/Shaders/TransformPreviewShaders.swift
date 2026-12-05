extension ShaderSources {
    static let transformPreview = """
    struct ChromaTransformVertex {
        float2 position;
        float4 color;
    };

    struct ChromaTransformVertexOut {
        float4 position [[position]];
        float4 color;
    };

    vertex ChromaTransformVertexOut chroma_transform_handles_vertex(
        constant ChromaTransformVertex *items [[buffer(1)]], uint vid [[vertex_id]]) {
        return {float4(items[vid].position, 0.0f, 1.0f), items[vid].color};
    }

    fragment float4 chroma_transform_handles_fragment(ChromaTransformVertexOut input [[stage_in]]) {
        return input.color;
    }

    struct ChromaTransformPreview {
        float3x3 inverse;
        float4 moving;
        float4 stationary;
        float4 bounds;
        float4 geometry;
        float4 options;
    };

    inline float2 chroma_transform_source(float3x3 inverse, float2 point) {
        float3 p = inverse * float3(point, 1.0f);
        return p.xy / p.z;
    }

    inline bool chroma_transform_inside(float2 point, float4 bounds) {
        return all(point >= bounds.xy) && all(point < bounds.zw);
    }

    template<typename Channel>
    void chroma_sample_transform(texture2d<Channel, access::sample> moving,
                                 texture2d<Channel, access::sample> stationary,
                                 texture2d<Channel, access::write> output,
                                 constant ChromaTransformPreview &u, uint2 tid) {
        if (any(tid >= uint2(output.get_width(), output.get_height()))) return;
        constexpr sampler smooth(coord::normalized, address::clamp_to_edge, filter::linear, mip_filter::linear);
        constexpr sampler nearest(coord::normalized, address::clamp_to_edge, filter::nearest);
        float2 doc = u.geometry.xy + (float2(tid) + 0.5f) * u.geometry.z;
        vec<Channel, 4> pixel(u.geometry.w);
        if (u.moving.z > 0.0f) {
            float2 center = chroma_transform_source(u.inverse, doc);
            float2 sample = center;
            float extent = u.geometry.z * 0.5f;
            bool interior = true;
            for (int y = -1; y <= 1; y += 2) {
                for (int x = -1; x <= 1; x += 2) {
                    float2 p = chroma_transform_source(u.inverse, doc + float2(x, y) * extent);
                    interior &= chroma_transform_inside(p, u.bounds);
                }
            }
            float coverage = 1.0f;
            if (!interior) {
                float2 sum(0.0f);
                uint hits = 0;
                // Match the final resampler's subpixel coverage at the transformed edge.
                for (int y = 0; y < 4; ++y) {
                    for (int x = 0; x < 4; ++x) {
                        float2 p = chroma_transform_source(u.inverse, doc + (float2(x, y) - 1.5f) * (extent * 0.5f));
                        if (chroma_transform_inside(p, u.bounds)) { sum += p; ++hits; }
                    }
                }
                coverage = float(hits) * (1.0f / 16.0f);
                if (hits > 0) sample = sum / float(hits);
            }
            if (coverage > 0.0f) {
                float2 uv = (sample - u.moving.xy) / u.moving.zw;
                vec<Channel, 4> color;
                if (u.options.x != 0.0f && u.geometry.z == 1.0f) {
                    color = moving.sample(nearest, uv);
                } else {
                    float2 stepX = chroma_transform_source(u.inverse, doc + float2(u.geometry.z, 0.0f));
                    float2 stepY = chroma_transform_source(u.inverse, doc + float2(0.0f, u.geometry.z));
                    float2 scale = float2(moving.get_width(), moving.get_height()) / u.moving.zw;
                    float footprint = max(length((stepX - center) * scale), length((stepY - center) * scale));
                    float lod = u.geometry.z == 1.0f ? 0.0f : max(0.0f, log2(max(footprint, 0.0001f)));
                    color = moving.sample(smooth, uv, level(lod));
                }
                pixel = mix(pixel, color, Channel(coverage));
            }
        }
        if (u.options.y == 0.0f && u.stationary.z > 0.0f) {
            float2 baseUV = (doc - u.stationary.xy) / u.stationary.zw;
            if (all(baseUV >= 0.0f) && all(baseUV < 1.0f)) {
                float ratio = u.geometry.z * float(stationary.get_width()) / u.stationary.z;
                vec<Channel, 4> ground = stationary.sample(smooth, baseUV, level(max(0.0f, log2(ratio))));
                pixel += ground * (Channel(1) - pixel.a);
            }
        }
        output.write(pixel, tid);
    }

    kernel void chroma_transform_preview(texture2d<half, access::sample> moving [[texture(0)]],
                                         texture2d<half, access::sample> stationary [[texture(1)]],
                                         texture2d<half, access::write> output [[texture(2)]],
                                         constant ChromaTransformPreview &u [[buffer(0)]],
                                         uint2 tid [[thread_position_in_grid]]) {
        chroma_sample_transform(moving, stationary, output, u, tid);
    }

    kernel void chroma_transform_word_mask(texture2d<float, access::sample> moving [[texture(0)]],
                                           texture2d<float, access::sample> stationary [[texture(1)]],
                                           texture2d<float, access::write> output [[texture(2)]],
                                           constant ChromaTransformPreview &u [[buffer(0)]],
                                           uint2 tid [[thread_position_in_grid]]) {
        chroma_sample_transform(moving, stationary, output, u, tid);
    }
    // Valid samples only. The input extends beyond the visible crop by every pass's radius.
    kernel void chroma_transform_mask_box(
        texture2d<float, access::sample> input [[texture(0)]],
        texture2d<float, access::write> output [[texture(1)]],
        constant int4 &args [[buffer(0)]], uint2 tid [[thread_position_in_grid]]) {
        if (any(tid >= uint2(output.get_width(), output.get_height()))) return;
        constexpr sampler linear(coord::pixel, address::clamp_to_edge, filter::linear);
        float2 axis = float2(args.xy);
        float2 first = float2(tid) + 0.5f;
        float sum = input.sample(linear, first).r;
        // A half-texel tap gives the average of two adjacent box taps.
        for (int tap = 1; tap < args.z; tap += 2) {
            sum += 2.0f * input.sample(linear, first + axis * (float(tap) + 0.5f)).r;
        }
        output.write(float4(sum / float(args.z)), tid);
    }

    kernel void chroma_transform_mask_resolve(
        texture2d<float, access::sample> input [[texture(0)]],
        texture2d<float, access::write> output [[texture(1)]],
        constant float4 &geometry [[buffer(0)]], constant uint &count [[buffer(1)]],
        uint2 tid [[thread_position_in_grid]]) {
        if (any(tid >= uint2(output.get_width(), output.get_height()))) return;
        constexpr sampler linear(coord::pixel, address::clamp_to_edge, filter::linear);
        float spacing = geometry.z / float(count);
        float2 first = geometry.xy + float2(tid) * geometry.z + spacing * 0.5f;
        float sum = 0.0f;
        for (uint y = 0; y < count; ++y) {
            for (uint x = 0; x < count; ++x) {
                sum += input.sample(linear, first + float2(x, y) * spacing).r;
            }
        }
        output.write(float4(1.0f - geometry.w * (1.0f - sum / float(count * count))), tid);
    }

    kernel void chroma_multiply_preview_masks(
        texture2d<float, access::read> vectorMask [[texture(0)]],
        texture2d<float, access::read> pixelMask [[texture(1)]],
        texture2d<float, access::write> output [[texture(2)]],
        constant float4 &params [[buffer(0)]], uint2 tid [[thread_position_in_grid]]) {
        if (any(tid >= uint2(output.get_width(), output.get_height()))) return;
        int2 p = int2(tid) + int2(params.xy);
        bool inside = params.w != 0 && all(p >= 0)
            && all(p < int2(pixelMask.get_width(), pixelMask.get_height()));
        float weight = inside ? pixelMask.read(uint2(p)).r : params.z;
        output.write(float4(vectorMask.read(tid).r * weight), tid);
    }
    """
}
