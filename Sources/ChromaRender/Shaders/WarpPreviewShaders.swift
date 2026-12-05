extension ShaderSources {
    /// `WarpMesh` and `WarpResampler` in Float32. The same triangles cover the same samples, so a bent preview has the
    /// edges of its commit.
    static let warpPreview = """
    struct ChromaWarpPreview {
        float4x4 x, y, w;
        float4 moving;
        float4 stationary;
        float4 bounds;
        float4 geometry;
        float4 options;
        uint4 net;
    };

    struct ChromaWarpJet {
        float2 point, du, dv;
    };

    inline float4 chroma_warp_weights(float t) {
        float s = 1.0f - t;
        return float4(s * s * s, 3.0f * s * s * t, 3.0f * s * t * t, t * t * t);
    }

    inline float4 chroma_warp_slopes(float t) {
        float s = 1.0f - t;
        return float4(-3.0f * s * s, 3.0f * s * (s - 2.0f * t), 3.0f * t * (2.0f * s - t), 3.0f * t * t);
    }

    inline ChromaWarpJet chroma_warp_jet(float2 uv, constant ChromaWarpPreview &u) {
        float4 a = chroma_warp_weights(uv.x), b = chroma_warp_weights(uv.y);
        float4 sa = chroma_warp_slopes(uv.x), sb = chroma_warp_slopes(uv.y);
        float4 xa = u.x * a, ya = u.y * a, wa = u.w * a;
        float weight = dot(b, wa);
        float2 p = float2(dot(b, xa), dot(b, ya)) / weight;
        return {p, (float2(dot(b, u.x * sa), dot(b, u.y * sa)) - p * dot(b, u.w * sa)) / weight,
                (float2(dot(sb, xa), dot(sb, ya)) - p * dot(sb, wa)) / weight};
    }

    // Written out so that the compiler can't round it differently for the two triangles that share a side.
    inline float chroma_warp_cross(float2 a, float2 b) { return fma(a.x, b.y, -(a.y * b.x)); }

    inline bool chroma_warp_side(float2 from, float2 to, float2 p, float facing) {
        float side = chroma_warp_cross(to - from, p - from) * facing;
        return side > 0.0f || (side == 0.0f && facing > 0.0f);
    }

    // Where `p` is in one triangle of a cell, from 0 to 1 across and down.
    inline bool chroma_warp_place(device const float2 *points, uint corner, uint stride, bool second, float2 p, thread float2 &place) {
        float2 a = points[corner], far = points[corner + stride + 1];
        float2 b = second ? far : points[corner + 1], c = second ? points[corner + stride] : far;
        float area = chroma_warp_cross(b - a, c - a);
        if (area == 0.0f) return false;
        float facing = area > 0.0f ? 1.0f : -1.0f;
        if (!chroma_warp_side(a, b, p, facing) || !chroma_warp_side(a, c, p, -facing)) return false;
        if (second ? !chroma_warp_side(c, b, p, -facing) : !chroma_warp_side(b, c, p, facing)) return false;
        float toB = chroma_warp_cross(p - a, c - a) / area, toC = chroma_warp_cross(b - a, p - a) / area;
        place = second ? float2(toB, toB + toC) : float2(toB + toC, toC);
        return true;
    }

    // Whether a side passes through the square around `center`, as `WarpMesh.crosses`.
    inline bool chroma_warp_crosses(float2 a, float2 b, float2 center, float reach) {
        float2 low = min(a, b) - center, high = max(a, b) - center;
        if (any(low > 0.998f * reach) || any(high < -0.998f * reach)) return false;
        float2 along = b - a;
        return abs(chroma_warp_cross(along, center - a)) <= 0.998f * reach * (abs(along.x) + abs(along.y));
    }

    template<typename Channel>
    struct ChromaWarpLayers {
        vec<Channel, 4> color = vec<Channel, 4>(0);
        Channel covered = 0;
    };

    // The surface over itself at one point, from the top down.
    template<typename Channel>
    ChromaWarpLayers<Channel> chroma_warp_sample(texture2d<Channel, access::sample> moving, constant ChromaWarpPreview &u,
                                                 device const float2 *points, device const uint *cells,
                                                 uint first, uint last, float2 p) {
        constexpr sampler smooth(coord::normalized, address::clamp_to_edge, filter::linear, mip_filter::linear);
        constexpr sampler nearest(coord::normalized, address::clamp_to_edge, filter::nearest);
        uint columns = u.net.x, rows = u.net.y;
        float2 reach = 2.0f / float2(columns, rows);
        float2 size = u.bounds.zw - u.bounds.xy;
        ChromaWarpLayers<Channel> result;
        for (uint k = last; k > first && result.covered < Channel(0.9999f); --k) {
            uint cell = cells[k - 1] & 0xFFFFFFu;
            uint2 at = uint2(cell % columns, cell / columns);
            uint corner = at.y * (columns + 1) + at.x;
            for (int part = 1; part >= 0; --part) {
                float2 place;
                if (!chroma_warp_place(points, corner, columns + 1, part == 1, p, place)) continue;
                float2 start = (float2(at) + place) / float2(columns, rows), uv = start;
                ChromaWarpJet jet = chroma_warp_jet(uv, u);
                for (int i = 0; i < 4; ++i) {
                    float2 miss = p - jet.point;
                    float area = chroma_warp_cross(jet.du, jet.dv);
                    if (abs(area) <= 1e-7f * length(jet.du) * length(jet.dv)) { uv = start; break; }
                    float2 step = float2(chroma_warp_cross(miss, jet.dv), chroma_warp_cross(jet.du, miss)) / area;
                    uv += step;
                    if (any(abs(uv - start) > reach)) { uv = start; break; }
                    // Each step squares what is left, and the net starts this close nearly everywhere.
                    if (all(abs(step) * size < 0.03f * max(u.geometry.z, 1.0f))) break;
                    jet = chroma_warp_jet(uv, u);
                }
                float2 source = mix(u.bounds.xy, u.bounds.zw, saturate(uv));
                float2 texel = (source - u.moving.xy) / u.moving.zw;
                vec<Channel, 4> color;
                if (u.options.x != 0.0f && u.geometry.z == 1.0f) {
                    color = moving.sample(nearest, texel);
                } else {
                    float lod = 0.0f;
                    if (u.geometry.z != 1.0f) {
                        float area = max(abs(chroma_warp_cross(jet.du, jet.dv)), 1e-6f);
                        float2 scale = float2(moving.get_width(), moving.get_height()) / u.moving.zw * size * u.geometry.z / area;
                        float footprint = max(length(float2(jet.dv.y, jet.du.y) * scale), length(float2(jet.dv.x, jet.du.x) * scale));
                        lod = max(0.0f, log2(max(footprint, 0.0001f)));
                    }
                    color = moving.sample(smooth, texel, level(lod));
                }
                Channel behind = Channel(1) - result.covered;
                result.color += color * behind;
                result.covered += behind * (u.options.y == 0.0f ? color.a : u.options.y == 1.0f ? Channel(1) : color.r);
            }
        }
        return result;
    }

    template<typename Channel>
    void chroma_sample_warp(texture2d<Channel, access::sample> moving, texture2d<Channel, access::sample> stationary,
                            texture2d<Channel, access::write> output, constant ChromaWarpPreview &u,
                            device const float2 *points, device const uint *bins, device const uint *cells, uint2 tid) {
        if (any(tid >= uint2(output.get_width(), output.get_height()))) return;
        float pixel = u.geometry.z;
        float2 local = (float2(tid) + 0.5f) * pixel;
        float2 p = u.geometry.xy + local;
        ChromaWarpLayers<Channel> layers;
        if (u.net.x > 0) {
            uint2 at = tid / u.net.w;
            uint bin = at.y * u.net.z + at.x;
            // The top bit of a square's first cell says that one of its cells has an outline.
            uint first = bins[bin] & 0x7FFFFFFFu, last = bins[bin + 1] & 0x7FFFFFFFu, stride = u.net.x + 1;
            bool outline = false, smooth = u.options.x == 0.0f || pixel != 1.0f;
            for (uint k = bins[bin] >> 31 ? first : last; k < last && smooth && !outline; ++k) {
                uint sides = cells[k] >> 24;
                if (sides == 0) continue;
                uint cell = cells[k] & 0xFFFFFFu;
                uint corner = cell / u.net.x * stride + cell % u.net.x;
                float2 a = points[corner], b = points[corner + 1], c = points[corner + stride + 1], d = points[corner + stride];
                float reach = pixel * 0.5f;
                outline = ((sides & 1) && chroma_warp_crosses(a, b, p, reach)) || ((sides & 2) && chroma_warp_crosses(b, c, p, reach))
                    || ((sides & 4) && chroma_warp_crosses(d, c, p, reach)) || ((sides & 8) && chroma_warp_crosses(a, d, p, reach))
                    || ((sides & 16) && chroma_warp_crosses(a, c, p, reach));
            }
            if (outline) {
                for (uint i = 0; i < 16; ++i) {
                    // `WarpMesh.parts`.
                    float2 at = (float2(i, reverse_bits(i) >> 28) - 7.5f) / 16.0f + float2(0.011f, 0.007f);
                    ChromaWarpLayers<Channel> part = chroma_warp_sample(moving, u, points, cells, first, last, p + at * pixel);
                    layers.color += part.color * Channel(1.0f / 16.0f);
                    layers.covered += part.covered * Channel(1.0f / 16.0f);
                }
            } else {
                layers = chroma_warp_sample(moving, u, points, cells, first, last, p);
            }
        }
        vec<Channel, 4> result = layers.color + Channel(u.geometry.w) * (Channel(1) - layers.covered);
        if (u.options.y == 0.0f && u.stationary.z > 0.0f) {
            constexpr sampler smooth(coord::normalized, address::clamp_to_edge, filter::linear, mip_filter::linear);
            float2 baseUV = (local - u.stationary.xy) / u.stationary.zw;
            if (all(baseUV >= 0.0f) && all(baseUV < 1.0f)) {
                float ratio = pixel * float(stationary.get_width()) / u.stationary.z;
                result += stationary.sample(smooth, baseUV, level(max(0.0f, log2(ratio)))) * (Channel(1) - result.a);
            }
        }
        output.write(result, tid);
    }

    kernel void chroma_warp_preview(texture2d<half, access::sample> moving [[texture(0)]],
                                    texture2d<half, access::sample> stationary [[texture(1)]],
                                    texture2d<half, access::write> output [[texture(2)]],
                                    constant ChromaWarpPreview &u [[buffer(0)]], device const float2 *points [[buffer(1)]],
                                    device const uint *bins [[buffer(2)]], device const uint *cells [[buffer(3)]],
                                    uint2 tid [[thread_position_in_grid]]) {
        chroma_sample_warp(moving, stationary, output, u, points, bins, cells, tid);
    }

    kernel void chroma_warp_word_mask(texture2d<float, access::sample> moving [[texture(0)]],
                                      texture2d<float, access::sample> stationary [[texture(1)]],
                                      texture2d<float, access::write> output [[texture(2)]],
                                      constant ChromaWarpPreview &u [[buffer(0)]], device const float2 *points [[buffer(1)]],
                                      device const uint *bins [[buffer(2)]], device const uint *cells [[buffer(3)]],
                                      uint2 tid [[thread_position_in_grid]]) {
        chroma_sample_warp(moving, stationary, output, u, points, bins, cells, tid);
    }
    """
}
