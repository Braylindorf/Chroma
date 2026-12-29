// Blend-mode formulas mirror ChromaCore's BlendMath.
extension ShaderSources {
    static let compositor = """
    kernel void chroma_encode_exact16_composite(texture2d<float, access::read> source [[texture(0)]],
                                                device ushort4 *output [[buffer(0)]],
                                                constant uint2 &args [[buffer(1)]],
                                                device const uchar *coverage [[buffer(2)]],
                                                uint2 p [[thread_position_in_grid]]) {
        float4 value = source.read(p);
        if (args.y & 1) value = float4(value.rgb + (1.0f - value.a), 1.0f);
        float4 straight = chroma_unpremultiply(value);
        uint index = p.y * args.x + p.x;
        if (args.y & 2) straight.a *= float(coverage[index]) / 255.0f;
        ushort4 encoded = chroma_encode_words(straight);
        output[index] = encoded.a == 0 ? ushort4(0) : encoded;
    }

    inline float chroma_burn(float b, float s) {
        if (b >= 1.0) return 1.0;
        if (s <= 0.0) return 0.0;
        return 1.0 - min((1.0 - b) / s, 1.0);
    }

    inline float chroma_dodge(float b, float s) {
        if (b <= 0.0) return 0.0;
        if (s >= 1.0) return 1.0;
        return min(b / (1.0 - s), 1.0);
    }

    inline float chroma_hard_light(float b, float s) {
        return s <= 0.5 ? 2.0 * b * s : 1.0 - 2.0 * (1.0 - b) * (1.0 - s);
    }

    inline float chroma_blend_channel(float b, float s, int mode) {
        switch (mode) {
            case 5: return chroma_burn(b, s);
            case 10: return chroma_dodge(b, s);
            case 13: return chroma_hard_light(s, b);
            case 14: return s <= 0.5 ? b - (1.0 - 2.0 * s) * b * (1.0 - b)
                                    : b + (2.0 * s - 1.0) * (sqrt(max(b, 0.0f)) - b);
            case 15: return chroma_hard_light(b, s);
            case 16: return s <= 0.5 ? chroma_burn(b, 2.0 * s) : chroma_dodge(b, 2.0 * s - 1.0);
            case 18: return s <= 0.5 ? min(b, 2.0 * s) : max(b, 2.0 * s - 1.0);
            case 19: return b + s >= 1.0 ? 1.0 : 0.0;
            case 23: return s <= 0.0 ? 1.0 : clamp(b / s, -FLT_MAX, 1.0f);
            default: return s;
        }
    }

    inline float chroma_blend_lum(float3 c) {
        // Match the CPU dot product's rounding when large signed terms cancel.
        #pragma clang fp contract(off) reassociate(off)
        float3 weighted = c * float3(0.3, 0.59, 0.11);
        return (weighted.x + weighted.y) + weighted.z;
    }
    inline float chroma_sat(float3 c) {
        return min(max(c.x, max(c.y, c.z)) - min(c.x, min(c.y, c.z)), 1.0f);
    }

    inline float3 chroma_set_sat(float3 c, float value) {
        float lo = min(c.x, min(c.y, c.z)), hi = max(c.x, max(c.y, c.z));
        if (hi == lo) return float3(0.0);
        if (max(abs(lo), abs(hi)) > 0x1p64f) {
            float scale = 0x1p-64f;
            return (c * scale - lo * scale) * value / (hi * scale - lo * scale);
        }
        return (c - lo) * value / (hi - lo);
    }

    inline float3 chroma_set_lum(float3 c, float l) {
        if (l < 0.0f) return float3(0.0);
        if (l > 1.0f) return float3(1.0);
        float3 magnitude = abs(c);
        if (max(magnitude.x, max(magnitude.y, magnitude.z)) > 16.0f) {
            c = chroma_set_sat(c, chroma_sat(c));
        }
        float3 result = c + (l - chroma_blend_lum(c));
        float lo = min(result.x, min(result.y, result.z));
        if (lo < 0.0) result = l + (result - l) * l / (l - lo);
        float hi = max(result.x, max(result.y, result.z));
        if (hi > 1.0) result = l + (result - l) * (1.0 - l) / (hi - l);
        return saturate(result);
    }

    inline float3 chroma_blend_color(float3 b, float3 s, int mode) {
        switch (mode) {
            case 3: return min(b, s);
            case 4: return b * s;
            case 6: return max(b + s - 1.0, 0.0);
            case 7: return chroma_luma(s) < chroma_luma(b) ? s : b;
            case 8: return max(b, s);
            case 9: return b + s - b * s;
            case 11: return min(b + s, 1.0);
            case 12: return chroma_luma(s) > chroma_luma(b) ? s : b;
            case 17: return saturate(b + 2.0 * s - 1.0);
            case 20: return abs(b - s);
            case 21: return b + s - 2.0 * b * s;
            case 22: return max(b - s, 0.0);
            case 24: return chroma_set_lum(chroma_set_sat(s, chroma_sat(b)), chroma_blend_lum(b));
            case 25: return chroma_set_lum(chroma_set_sat(b, chroma_sat(s)), chroma_blend_lum(b));
            case 26: return chroma_set_lum(s, chroma_blend_lum(b));
            case 27: return chroma_set_lum(b, chroma_blend_lum(s));
            default: return float3(chroma_blend_channel(b.r, s.r, mode), chroma_blend_channel(b.g, s.g, mode),
                                   chroma_blend_channel(b.b, s.b, mode));
        }
    }

    inline float chroma_dissolve_noise(uint2 p, uint seed) {
        uint h = p.x * 0x9e3779b9u ^ p.y * 0x85ebca6bu ^ seed;
        h ^= h >> 16; h *= 0x7feb352du;
        h ^= h >> 15; h *= 0x846ca68bu;
        h ^= h >> 16;
        return float(h >> 8) * (1.0 / 16777216.0);
    }

    inline float chroma_dissolve_coverage(uint2 p, uint factor, uint seed, float weight) {
        if (weight >= 1.0 || factor > 8) return weight;
        uint hits = 0;
        uint2 base = p * factor;
        for (uint y = 0; y < factor; ++y) {
            for (uint x = 0; x < factor; ++x) {
                hits += chroma_dissolve_noise(base + uint2(x, y), seed) < weight;
            }
        }
        return float(hits) / float(factor * factor);
    }

    // Below 1, `fill` moves the source color toward `neutral`, which leaves the backdrop alone.
    inline float4 chroma_composite_pixel(float4 s, float4 d, int mode, float opacity, float noise,
                                         float fill = 1.0, float neutral = 0.0) {
        s *= opacity;
        if (s.a <= 0.0) return d;
        if (mode <= 1) return s + d * (1.0 - s.a);
        if (mode == 2) return s.a >= 1.0 || noise < s.a ? float4(s.rgb / s.a, 1.0) : d;
        if (d.a <= 0.0) return s * fill;
        if (fill < 1.0) {
            float3 scaled = neutral + (s.rgb / s.a - neutral) * fill;
            // Fill stays coverage for the part of the source with no backdrop to blend with.
            float bare = fill * (1.0 - d.a);
            return float4(s.rgb * bare + d.rgb * (1.0 - s.a) + (s.a * d.a) * chroma_blend_color(d.rgb / d.a, scaled, mode),
                          s.a * bare + d.a);
        }
        float3 blended = chroma_blend_color(d.rgb / d.a, s.rgb / s.a, mode);
        return float4(s.rgb * (1.0 - d.a) + d.rgb * (1.0 - s.a) + (s.a * d.a) * blended,
                      s.a + d.a * (1.0 - s.a));
    }

    // Neutral color for the eight modes whose effect opacity scales the blend.
    // Returns -2 for modes that fade linearly after blending, and -1 for Hard Mix.
    inline float chroma_effect_fill_neutral(int mode) {
        switch (mode) {
            case 5: case 6: return 1.0;
            case 10: case 11: case 20: return 0.0;
            case 16: case 17: return 0.5;
            case 19: return -1.0;
            default: return -2.0;
        }
    }

    inline float3 chroma_blend_effect_color(float3 b, float3 s, int mode, float fill, float neutral) {
        if (fill >= 1.0) return chroma_blend_color(b, s, mode);
        if (mode == 19) return saturate((b - (1.0 - s) * fill) / max(1.0 - fill, 1e-6f));
        return chroma_blend_color(b, neutral + (s - neutral) * fill, mode);
    }

    inline float4 chroma_effect_composite(float4 s, float4 d, int mode, float noise, bool scalesOpacity) {
        if (s.a <= 0.0) return d;
        float neutral = scalesOpacity ? chroma_effect_fill_neutral(mode) : -2.0;
        if (neutral < -1.5) return chroma_composite_pixel(s, d, mode, 1.0, noise);
        if (d.a <= 0.0) return s;
        float fill = saturate(s.a);
        float3 straight = s.rgb / s.a;
        float3 blended = chroma_blend_effect_color(d.rgb / d.a, straight, mode, fill, neutral);
        float bare = fill * (1.0 - d.a);
        return float4(straight * bare + d.a * blended, bare + d.a);
    }

    // An opaque color over `d` with its Fill, which is coverage where `neutral` is negative.
    inline float4 chroma_opaque_pixel(float3 color, float4 d, int mode, float fill, float neutral) {
        bool scales = neutral >= 0.0;
        return chroma_composite_pixel(float4(color, 1.0), d, mode == 2 ? 1 : mode, scales ? 1.0 : fill, 0.0, scales ? fill : 1.0, neutral);
    }

    // What a source of coverage `a` turns the pixels `g` of a Pass Through group with Fill below 1 into where it covers them.
    // The group's pixels never include the backdrop `under`. A blend mode still sees part of the backdrop through them, in
    // proportion to the group's Fill.
    inline float4 chroma_group_color(float3 straight, float a, float4 g, float4 under, float groupFill, int mode,
                                     float fill, float neutral) {
        float3 blended = straight;
        float shown = under.a * (groupFill + a) / (1.0 + a) * (1.0 - g.a);
        float below = g.a + shown;
        if (below > 0.0) {
            float3 through = under.a > 0.0 ? under.rgb * (shown / under.a) : float3(0.0);
            float3 backdrop = (g.rgb + through) / below;
            if (fill < 1.0 && mode == 19) {
                blended = saturate((backdrop - (1.0 - straight) * fill) / max(1.0 - fill, 1e-6f));
            } else {
                float3 source = fill < 1.0 ? neutral + (straight - neutral) * fill : straight;
                blended = chroma_blend_color(backdrop, source, mode);
            }
        }
        float bare = fill * (1.0 - below);
        return float4(straight * bare + blended * below, bare + below);
    }

    // Opaque content on the pixels `d`, for what is drawn on it before the layer's coverage `a` mixes both into the composite.
    inline float4 chroma_content_pixel(float3 color, float a, float4 d, bool inGroup, float4 under, float groupFill, int mode,
                                       float fill, float neutral) {
        if (!inGroup) return chroma_opaque_pixel(color, d, mode, fill, neutral);
        bool scales = neutral >= 0.0;
        float amount = scales ? 1.0 : fill;
        return mix(d, chroma_group_color(color, a * amount, d, under, groupFill, mode, scales ? fill : 1.0, neutral), amount);
    }

    inline float4 chroma_composite_in_group(float4 s, float4 g, float4 under, float groupFill, int mode, float opacity,
                                            float fill, float neutral) {
        s *= opacity;
        if (s.a <= 0.0) return g;
        return g * (1.0 - s.a) + chroma_group_color(s.rgb / s.a, s.a, g, under, groupFill, mode, fill, neutral) * s.a;
    }

    // All origins are in document coordinates. The dispatch is restricted to their overlap
    // by the encoder, except for the mask which can have a constant outside value.
    struct CompositeUniforms {
        float4 color;
        int2 origin;
        int2 targetOrigin;
        int2 sourceOrigin;
        int2 maskOrigin;
        int2 coverageOrigin;
        float opacity;
        float maskDefault;
        int blendMode;
        uint operation;
        uint flags;
        uint dissolveSeed;
        uint gridFactor;
        float fill;
        float fillNeutral;
        int2 backdropOrigin;
        float groupFill;
    };

    // What a blend reads besides its target: nothing, the backdrop of its Pass Through group, or the backdrop it knocks out to.
    enum class ChromaReach { none, group, knockout };

    template<typename MaskSample>
    inline void chroma_composite_at(
        texture2d<float, access::read_write> target,
        texture2d<float, access::read> source,
        texture2d<MaskSample, access::read> mask,
        texture2d<float, access::read> coverage,
        constant CompositeUniforms &u, uint2 tid, bool scalesFill = false,
        ChromaReach reach = ChromaReach::none, float4 under = float4(0.0)) {
        float fill = scalesFill ? u.fill : 1.0, neutral = u.fillNeutral;
        const int2 p = u.origin + int2(tid);
        const uint2 targetPixel = uint2(p - u.targetOrigin);
        if (u.operation == 4 || u.operation == 5) {
            float4 value = target.read(targetPixel);
            if (u.operation == 4 && value.r == value.g && value.g == value.b) return;
            float luma = dot(value.rgb, float3(0.299, 0.587, 0.114));
            if (u.operation == 5 && u.gridFactor == 1) luma = luma >= 0.5 * value.a ? value.a : 0.0;
            target.write(float4(float3(luma), value.a), targetPixel);
            return;
        }
        uint2 sourcePixel = (u.flags & 32) ? uint2(0) : uint2(p - u.sourceOrigin);
        float4 s = (u.flags & 1) ? source.read(sourcePixel) : u.color;
        if (u.flags & 16) s = float4(half4(chroma_premultiply(s)));
        if (u.flags & 64) s = chroma_premultiply(s);

        if (u.operation == 1) { // Direct replacement, including transparent clear.
            target.write(s, targetPixel);
            return;
        }
        if (u.operation == 2) { // Opaque colors used inside a clipping chain.
            target.write(float4(chroma_unpremultiply(s).rgb, 1.0), targetPixel);
            return;
        }

        float weight = u.opacity;
        if (u.flags & 2) {
            int2 m = p - u.maskOrigin;
            bool inside = all(m >= 0) && m.x < int(mask.get_width()) && m.y < int(mask.get_height());
            weight *= (inside && (u.flags & 4)) ? float(mask.read(uint2(m)).r) : u.maskDefault;
        }
        if (u.operation == 7) { // Coverage of the source used to build effect geometry.
            if (weight != 1.0) target.write(target.read(targetPixel) * weight, targetPixel);
            return;
        }
        if (u.operation == 12) { // Remove shape coverage already baked into cached paint so effects don't clip the edge twice.
            float4 c = target.read(targetPixel);
            if (c.a > 0.0 && weight > 0.0 && weight < 1.0) {
                float scale = min(1.0 / weight, 1.0 / c.a);
                target.write(c * scale, targetPixel);
            }
            return;
        }
        if (weight <= 0.0) return;

        const float4 d = float4(target.read(targetPixel));
        if (u.operation == 3 || u.operation == 6) { // Interpolate pass-through groups and adjustment results.
            // An adjustment changes the backdrop color while preserving its alpha.
            if (u.blendMode > 1 && d.a > 0.0) {
                if (u.blendMode == 2) {
                    weight = chroma_dissolve_coverage(uint2(p), u.gridFactor, u.dissolveSeed, weight);
                } else {
                    float3 color = s.rgb / d.a;
                    if (fill < 1.0) color = neutral + (color - neutral) * fill;
                    s = float4(chroma_blend_color(d.rgb / d.a, color, u.blendMode) * d.a, d.a);
                }
            }
            if (u.operation == 6) {
                #pragma clang fp reassociate(off)
                // A convex sum keeps opposite-signed Float32 extremes from overflowing their difference.
                float3 adjusted = weight == 1 || all(d.rgb == s.rgb) ? s.rgb : d.rgb * (1 - weight) + s.rgb * weight;
                constexpr float limit = 0x1.fffffep127f;
                target.write(float4(clamp(adjusted, -limit, limit), d.a), targetPixel);
            } else {
                target.write(mix(d, s, weight), targetPixel);
            }
            return;
        }
        if (u.flags & 8) { // Impose the original clipping base coverage.
            s = float4(chroma_unpremultiply(s).rgb, 1.0) * float(coverage.read(uint2(p - u.coverageOrigin)).a);
        }
        if (s.a <= 0.0) return;
        if (scalesFill && (u.flags & 256)) { // Transparency is part of Fill before a nonlinear blend.
            fill *= s.a;
            s = float4(s.rgb / s.a, 1.0);
        }
        if (reach == ChromaReach::knockout) {
            float covered = saturate(weight * s.a);
            if (u.blendMode == 2) covered = chroma_dissolve_coverage(uint2(p), u.gridFactor, u.dissolveSeed, covered);
            float4 cut = chroma_opaque_pixel(s.rgb / s.a, under, u.blendMode, fill, neutral);
            target.write(d * (1.0 - covered) + cut * covered, targetPixel);
            return;
        }
        if (u.blendMode == 2 && u.gridFactor > 1) {
            // Integrate the dissolve pattern in document coordinates. Very large boxes
            // converge to expected coverage, avoiding a loop of thousands of hashes.
            float alpha = chroma_dissolve_coverage(uint2(p), u.gridFactor, u.dissolveSeed, saturate(weight * s.a));
            target.write(float4(s.rgb / s.a, 1.0) * alpha + d * (1.0 - alpha), targetPixel);
            return;
        }
        if (reach == ChromaReach::group) {
            target.write(chroma_composite_in_group(s, d, under, u.groupFill, u.blendMode, weight, fill, neutral),
                         targetPixel);
            return;
        }
        float noise = u.blendMode == 2 ? chroma_dissolve_noise(uint2(p), u.dissolveSeed) : 0.0;
        target.write(chroma_composite_pixel(s, d, u.blendMode, weight, noise, fill, neutral), targetPixel);
    }

    kernel void chroma_composite(
        texture2d<float, access::read_write> target [[texture(0)]],
        texture2d<float, access::read> source [[texture(1)]],
        texture2d<half, access::read> mask [[texture(2)]],
        texture2d<float, access::read> coverage [[texture(3)]],
        constant CompositeUniforms &u [[buffer(0)]],
        uint2 tid [[thread_position_in_grid]]) {
        chroma_composite_at(target, source, mask, coverage, u, tid);
    }

    kernel void chroma_composite_float_mask(
        texture2d<float, access::read_write> target [[texture(0)]],
        texture2d<float, access::read> source [[texture(1)]],
        texture2d<float, access::read> mask [[texture(2)]],
        texture2d<float, access::read> coverage [[texture(3)]],
        constant CompositeUniforms &u [[buffer(0)]],
        uint2 tid [[thread_position_in_grid]]) {
        chroma_composite_at(target, source, mask, coverage, u, tid);
    }

    // Layers whose Fill scales the source color. Kept apart so other layers don't check for it at every pixel.
    kernel void chroma_composite_fill(
        texture2d<float, access::read_write> target [[texture(0)]],
        texture2d<float, access::read> source [[texture(1)]],
        texture2d<float, access::read> mask [[texture(2)]],
        texture2d<float, access::read> coverage [[texture(3)]],
        constant CompositeUniforms &u [[buffer(0)]],
        uint2 tid [[thread_position_in_grid]]) {
        chroma_composite_at(target, source, mask, coverage, u, tid, true);
    }

    // Blends that see the backdrop of their Pass Through group. Kept apart so other layers don't bind or read it.
    kernel void chroma_composite_group_backdrop(
        texture2d<float, access::read_write> target [[texture(0)]],
        texture2d<float, access::read> source [[texture(1)]],
        texture2d<float, access::read> mask [[texture(2)]],
        texture2d<float, access::read> coverage [[texture(3)]],
        texture2d<float, access::read> backdrop [[texture(4)]],
        constant CompositeUniforms &u [[buffer(0)]],
        uint2 tid [[thread_position_in_grid]]) {
        float4 under = backdrop.read(uint2(u.origin + int2(tid) - u.backdropOrigin));
        chroma_composite_at(target, source, mask, coverage, u, tid, true, ChromaReach::group, under);
    }

    // Layers that cut through the ones below. Flag 128 marks a backdrop to expose, which is otherwise transparent.
    kernel void chroma_composite_knockout(
        texture2d<float, access::read_write> target [[texture(0)]],
        texture2d<float, access::read> source [[texture(1)]],
        texture2d<float, access::read> mask [[texture(2)]],
        texture2d<float, access::read> coverage [[texture(3)]],
        texture2d<float, access::read> backdrop [[texture(4)]],
        constant CompositeUniforms &u [[buffer(0)]],
        uint2 tid [[thread_position_in_grid]]) {
        float4 under = (u.flags & 128) ? backdrop.read(uint2(u.origin + int2(tid) - u.backdropOrigin)) : float4(0.0);
        chroma_composite_at(target, source, mask, coverage, u, tid, true, ChromaReach::knockout, under);
    }

    // The two ends of a clipping chain whose layers blend one by one: its base's content on the backdrop in the target, and
    // the finished colors mixed into the composite by the coverage of the base. A negative `fillNeutral` makes Fill coverage.
    kernel void chroma_composite_stack(
        texture2d<float, access::read_write> target [[texture(0)]],
        texture2d<float, access::read> source [[texture(1)]],
        texture2d<float, access::read> mask [[texture(2)]],
        texture2d<float, access::read> coverage [[texture(3)]],
        texture2d<float, access::read> backdrop [[texture(4)]],
        constant CompositeUniforms &u [[buffer(0)]],
        uint2 tid [[thread_position_in_grid]]) {
        const int2 p = u.origin + int2(tid);
        const uint2 pixel = uint2(p - u.targetOrigin);
        float weight = u.opacity;
        if (u.flags & 2) {
            int2 m = p - u.maskOrigin;
            bool inside = all(m >= 0) && m.x < int(mask.get_width()) && m.y < int(mask.get_height());
            weight *= (inside && (u.flags & 4)) ? mask.read(uint2(m)).r : u.maskDefault;
        }
        float4 s = source.read(uint2(p - u.sourceOrigin)), d = target.read(pixel);
        if (u.operation == 8) {
            if (s.a <= 0.0) return;
            bool inGroup = u.flags & 128;
            float4 under = inGroup ? backdrop.read(uint2(p - u.backdropOrigin)) : float4(0.0);
            // With Transparency Shapes Layer off, alpha applies to Fill before the clips, never again after them.
            float shape = u.flags & 256 ? 1.0 : s.a, fill = u.flags & 256 ? u.fill * s.a : u.fill;
            target.write(chroma_content_pixel(s.rgb / s.a, shape * weight, d, inGroup, under, u.groupFill, u.blendMode, fill,
                                              u.fillNeutral), pixel);
            return;
        }
        const float content = u.flags & 256 ? 1.0 : coverage.read(uint2(p - u.coverageOrigin)).a;
        if (u.operation >= 10) { // The colors alone, for measuring. Without a backdrop there may be none.
            target.write(content <= 0.0 || s.a <= 0.0 ? float4(0.0) : u.operation == 10 ? s * (content / s.a) : s, pixel);
            return;
        }
        float covered = saturate(weight * content);
        if (u.blendMode == 2) covered = chroma_dissolve_coverage(uint2(p), u.gridFactor, u.dissolveSeed, covered);
        target.write(mix(d, s, covered), pixel);
    }

    // Area-weighted box downsample, including odd texture dimensions. A destination
    // pixel spans between one and three input pixels along each axis.
    kernel void chroma_downsample(texture2d<half, access::read> source [[texture(0)]],
                                 texture2d<half, access::write> target [[texture(1)]],
                                 constant uint2 &origin [[buffer(0)]],
                                 uint2 tid [[thread_position_in_grid]]) {
        uint2 p = origin + tid;
        uint2 srcSize = uint2(source.get_width(), source.get_height());
        uint2 dstSize = uint2(target.get_width(), target.get_height());
        // Express footprint coordinates as integer numerators to avoid rounding seams.
        uint2 lo = p * srcSize, hi = (p + 1) * srcSize;
        uint2 start = lo / dstSize, end = (hi + dstSize - 1) / dstSize;
        float4 value(0.0);
        for (uint y = start.y; y < end.y; ++y) {
            uint wy = min(hi.y, (y + 1) * dstSize.y) - max(lo.y, y * dstSize.y);
            for (uint x = start.x; x < end.x; ++x) {
                uint wx = min(hi.x, (x + 1) * dstSize.x) - max(lo.x, x * dstSize.x);
                value += float4(source.read(uint2(x, y))) * float(wx * wy);
            }
        }
        target.write(half4(value / float(srcSize.x * srcSize.y)), p);
    }
    """
}
