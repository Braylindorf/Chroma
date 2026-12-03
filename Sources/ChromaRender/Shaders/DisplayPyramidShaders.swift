extension ShaderSources {
    static let displayPyramid = """
    inline float4 chroma_tile_read(texture2d<float, access::read> tile, uint2 p, uint index, uint2 flags) {
        if (!(flags.x & (1u << index))) return float4(0.0);
        float4 pixel = tile.read(p);
        return (flags.y & (1u << index)) ? chroma_premultiply(pixel) : pixel;
    }

    inline int2 chroma_display_box_end(int2 start, int factor, int2 edge) {
        return select(start + factor, min(start + factor, edge), start < edge);
    }

    inline float4 chroma_tile_box_pixel(texture2d<float, access::read> base,
                                        texture2d<float, access::read> right,
                                        texture2d<float, access::read> bottom,
                                        texture2d<float, access::read> corner, uint2 p, uint2 flags) {
        uint2 local = p & 255u;
        if (p.y < 256) {
            return p.x < 256 ? chroma_tile_read(base, local, 0, flags) : chroma_tile_read(right, local, 1, flags);
        }
        return p.x < 256 ? chroma_tile_read(bottom, local, 2, flags) : chroma_tile_read(corner, local, 3, flags);
    }

    kernel void chroma_tile_box(texture2d<float, access::read> base [[texture(0)]],
                                texture2d<float, access::read> right [[texture(1)]],
                                texture2d<float, access::read> bottom [[texture(2)]],
                                texture2d<float, access::read> corner [[texture(3)]],
                                texture2d<half, access::write> output [[texture(4)]],
                                constant int3& geometry [[buffer(0)]],
                                constant uint2& flags [[buffer(1)]],
                                constant int2& edge [[buffer(2)]],
                                uint2 tid [[thread_position_in_grid]]) {
        uint factor = geometry.z;
        uint2 origin = tid * factor + uint2(geometry.xy);
        uint2 end = uint2(chroma_display_box_end(int2(origin), factor, edge));
        float4 sum(0.0);
        for (uint y = origin.y; y < end.y; ++y) {
            for (uint x = origin.x; x < end.x; ++x) {
                sum += chroma_tile_box_pixel(base, right, bottom, corner, uint2(x, y), flags);
            }
        }
        uint2 span = end - origin;
        output.write(half4(sum / float(span.x * span.y)), tid);
    }

    // Wide footprints benefit from neighboring SIMD lanes reading neighboring source pixels.
    kernel void chroma_tile_box_coarse(texture2d<float, access::read> base [[texture(0)]],
                                       texture2d<float, access::read> right [[texture(1)]],
                                       texture2d<float, access::read> bottom [[texture(2)]],
                                       texture2d<float, access::read> corner [[texture(3)]],
                                       texture2d<half, access::write> output [[texture(4)]],
                                       constant int3& geometry [[buffer(0)]],
                                       constant uint2& flags [[buffer(1)]],
                                       constant int2& edge [[buffer(2)]],
                                       uint group [[threadgroup_position_in_grid]],
                                       uint simdGroup [[simdgroup_index_in_threadgroup]],
                                       uint lane [[thread_index_in_simdgroup]],
                                       uint width [[threads_per_simdgroup]]) {
        uint index = group * 4 + simdGroup;
        uint side = output.get_width();
        uint2 tid(index % side, index / side);
        if (tid.y >= output.get_height()) return;
        uint2 origin = tid * uint(geometry.z) + uint2(geometry.xy);
        uint2 span = uint2(chroma_display_box_end(int2(origin), geometry.z, edge)) - origin;
        uint area = span.x * span.y;
        float4 sum(0.0);
        for (uint i = lane; i < area; i += width) {
            uint2 p = origin + uint2(i % span.x, i / span.x);
            sum += chroma_tile_box_pixel(base, right, bottom, corner, p, flags);
        }
        sum = simd_sum(sum);
        if (lane == 0) output.write(half4(sum / float(area)), tid);
    }

    inline float chroma_mask_box_sample(texture2d<float, access::read> input,
                                        constant int4& geometry, constant int2& edge, uint2 tid) {
        int factor = geometry.z;
        int2 origin = int2(tid) * factor + geometry.xy;
        int2 hi = int2(input.get_width(), input.get_height());
        int2 start = max(origin, 0);
        int2 boxEnd = chroma_display_box_end(origin, factor, edge);
        int2 span = boxEnd - origin;
        int2 end = min(boxEnd, hi);
        int2 count = max(end - start, 0);
        int area = span.x * span.y;
        float sum = float(area - count.x * count.y) * float(geometry.w) / 255.0;
        for (int y = start.y; y < end.y; ++y) {
            for (int x = start.x; x < end.x; ++x) sum += input.read(uint2(x, y)).r;
        }
        return sum / float(area);
    }

    kernel void chroma_mask_box(texture2d<float, access::read> input [[texture(0)]],
                                texture2d<half, access::write> output [[texture(1)]],
                                constant int4& geometry [[buffer(0)]],
                                constant int2& edge [[buffer(1)]],
                                uint2 tid [[thread_position_in_grid]]) {
        output.write(half4(half(chroma_mask_box_sample(input, geometry, edge, tid))), tid);
    }

    kernel void chroma_word_mask_box(texture2d<float, access::read> input [[texture(0)]],
                                     texture2d<float, access::write> output [[texture(1)]],
                                     constant int4& geometry [[buffer(0)]],
                                     constant int2& edge [[buffer(1)]],
                                     uint2 tid [[thread_position_in_grid]]) {
        output.write(float4(chroma_mask_box_sample(input, geometry, edge, tid)), tid);
    }

    // Seed exposed texels from the last frame until their exact composite reaches the screen.
    kernel void chroma_viewport_fallback(texture2d<float> previous [[texture(0)]],
                                           texture2d<float> overview [[texture(1)]],
                                           texture2d<half, access::write> output [[texture(2)]],
                                           constant float4* sources [[buffer(0)]],
                                           constant int4& geometry [[buffer(1)]],
                                           constant uint& factor [[buffer(2)]],
                                           uint2 tid [[thread_position_in_grid]]) {
        constexpr sampler linear(filter::linear, address::clamp_to_edge);
        float2 doc = (float2(tid + uint2(geometry.xy)) + 0.5) * float(factor);
        float2 local = doc - sources[0].xy;
        float4 color(0.0);
        if (all(local >= 0.0) && all(local < sources[0].zw)) {
            color = previous.sample(linear, local / sources[0].zw, level(0));
        } else if (all(sources[1].zw > 0.0)) {
            color = overview.sample(linear, (doc - sources[1].xy) / sources[1].zw, level(0));
        }
        output.write(half4(color), tid + uint2(geometry.zw));
    }

    kernel void chroma_display_preview(texture2d<float> input [[texture(0)]],
                                       texture2d<half, access::write> output [[texture(1)]],
                                       constant float2& ratio [[buffer(0)]],
                                       uint2 tid [[thread_position_in_grid]]) {
        constexpr sampler linear(filter::linear, address::clamp_to_edge);
        float2 uv = (float2(tid) + 0.5) / float2(output.get_width(), output.get_height());
        output.write(half4(input.sample(linear, uv * ratio, level(0))), tid);
    }

    kernel void chroma_display_snapshot(texture2d<float, access::read> input [[texture(0)]],
                                         texture2d<half, access::write> output [[texture(1)]],
                                         constant uint4& geometry [[buffer(0)]],
                                         uint2 tid [[thread_position_in_grid]]) {
        uint2 pixel = tid + geometry.yz;
        uint step = geometry.x;
        uint2 origin = pixel * step;
        uint2 end = min(origin + step, uint2(input.get_width(), input.get_height()));
        float4 sum(0.0);
        for (uint y = origin.y; y < end.y; ++y) {
            for (uint x = origin.x; x < end.x; ++x) sum += input.read(uint2(x, y));
        }
        uint2 span = end - origin;
        output.write(half4(sum / float(span.x * span.y)), pixel);
    }
    """
}
