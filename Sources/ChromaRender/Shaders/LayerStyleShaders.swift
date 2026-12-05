extension ShaderSources {
    static let layerStyles = """
    enum StyleKind { dropShadow, outerGlow, innerShadow, innerGlow, satin, colorOverlay,
                     gradientOverlay, bevel, stroke, patternOverlay };

    struct StyleEffect {
        float4 color;
        float4 shade;
        float2 offset;
        float2 light;
        float4 geometry;
        float4 gradient;
        float opacity;
        float shadeOpacity;
        float noise;
        int kind;
        int mode;
        int shadeMode;
        uint flags;
        int technique;
        int position;
        int slice;
        int contour;
        int gradientIndex;
        int gradientStyle;
    };

    // Each row is a series of inside/outside runs. Store the signed horizontal
    // distance to the opposite class. A vertical search of these rows gives the
    // exact Euclidean distance to the opposite pixel center within the halo.
    kernel void chroma_style_runs(texture2d<float, access::read> source [[texture(0)]],
                                  texture2d<short, access::write> rows [[texture(1)]],
                                  uint2 tid [[thread_position_in_grid]]) {
        int y = int(tid.x), width = int(source.get_width());
        int start = 0;
        while (start < width) {
            bool inside = source.read(uint2(start, y)).a > 0.0h;
            int end = start + 1;
            while (end < width && (source.read(uint2(end, y)).a > 0.0h) == inside) ++end;
            for (int x = start; x < end; ++x) {
                int left = start > 0 ? x - start + 1 : 32767;
                int right = end < width ? end - x : 32767;
                short value = short(min(left, right));
                rows.write(short4(inside ? value : -value), uint2(x, y));
            }
            start = end;
        }
    }

    kernel void chroma_style_distance(texture2d<short, access::read> rows [[texture(0)]],
                                      texture2d<float, access::read> source [[texture(1)]],
                                      texture2d<float, access::write> field [[texture(2)]],
                                      constant int &limit [[buffer(0)]],
                                      uint2 p [[thread_position_in_grid]]) {
        int center = int(rows.read(p).r), y = int(p.y), height = int(rows.get_height());
        bool inside = center > 0;
        int dx = min(abs(center), limit + 1);
        int nearest = dx * dx;
        for (int dy = 1; dy <= limit && dy * dy < nearest; ++dy) {
            for (int dir = -1; dir <= 1; dir += 2) {
                int sy = y + dir * dy;
                if (sy < 0 || sy >= height) continue;
                int run = int(rows.read(uint2(p.x, sy)).r);
                int x = (run > 0) == inside ? min(abs(run), limit + 1) : 0;
                nearest = min(nearest, x * x + dy * dy);
            }
        }
        float distance = sqrt(float(nearest)) - 0.5;
        if (inside && nearest == 1) distance = float(source.read(p).a) - 0.5;
        field.write(float4(inside ? distance : -distance), p);
    }

    kernel void chroma_style_matte(texture2d<float, access::read> source [[texture(0)]],
                                   texture2d<float, access::read> field [[texture(1)]],
                                   texture2d<float, access::write> target [[texture(2)]],
                                   constant float &spread [[buffer(0)]],
                                   uint2 p [[thread_position_in_grid]]) {
        float alpha = float(source.read(p).a);
        if (spread != 0.0) {
            float dilated = saturate(field.read(p).r + spread + 0.5);
            alpha = spread > 0.0 ? max(alpha, dilated) : min(alpha, dilated);
        }
        target.write(float4(alpha), p);
    }

    constexpr sampler styleLinear(coord::pixel, address::clamp_to_edge, filter::linear);
    constexpr sampler styleZero(coord::pixel, address::clamp_to_zero, filter::linear);

    kernel void chroma_style_blur(texture2d<float, access::sample> source [[texture(0)]],
                                  texture2d<float, access::write> target [[texture(1)]],
                                  constant float2 &axis [[buffer(0)]],
                                  constant float2 *taps [[buffer(1)]],
                                  constant int &count [[buffer(2)]],
                                  constant int2 &origin [[buffer(3)]],
                                  uint2 tid [[thread_position_in_grid]]) {
        uint2 p = uint2(int2(tid) + origin);
        float2 center = float2(p) + 0.5;
        float result = float(source.sample(styleLinear, center).r) * taps[0].y;
        for (int i = 1; i < count; ++i) {
            float2 offset = axis * taps[i].x;
            result += taps[i].y * (float(source.sample(styleLinear, center + offset).r)
                                 + float(source.sample(styleLinear, center - offset).r));
        }
        target.write(float4(result), p);
    }

    inline float style_height(float d, constant StyleEffect &e) {
        float size = max(e.geometry.x, 0.001);
        float t;
        switch (e.position) {
            case 0: t = (d + size) / size; break; // Outer bevel
            case 1: t = d / size; break;          // Inner bevel
            case 2: t = (d + size) / (2.0 * size); break;
            case 3: t = 1.0 - abs(d) / size; break;
            default: t = 2.0 * min(d + e.offset.y, e.offset.x - d)
                              / max(e.offset.x + e.offset.y, 0.001); break;
        }
        t = saturate(t);
        if (e.technique == 0) return t * t * (3.0 - 2.0 * t);
        if (e.technique == 2) return 0.5 * (t + t * t * (3.0 - 2.0 * t));
        return t;
    }

    kernel void chroma_style_height(texture2d<float, access::read> distance [[texture(0)]],
                                    texture2d<float, access::write> height [[texture(1)]],
                                    constant StyleEffect &e [[buffer(0)]],
                                    uint2 p [[thread_position_in_grid]]) {
        height.write(float4(style_height(distance.read(p).r, e)), p);
    }

    inline float style_bevel(float2 q, texture2d<float, access::sample> height, constant StyleEffect &e) {
        float dx = float(height.sample(styleLinear, q + float2(1, 0)).r)
                 - float(height.sample(styleLinear, q - float2(1, 0)).r);
        float dy = float(height.sample(styleLinear, q + float2(0, 1)).r)
                 - float(height.sample(styleLinear, q - float2(0, 1)).r);
        float3 n = normalize(float3(-float2(dx, dy) * (0.5 * e.geometry.x * e.geometry.w), 1));
        float z = sin(e.geometry.z);
        float facing = dot(n, float3(e.light * cos(e.geometry.z), z));
        float delta = facing - z;
        return clamp(delta / (delta >= 0 ? max(0.01, 1.0 - z) : max(0.25, 1.0 + z)), -1.0, 1.0);
    }

    inline float2 style_mask_values(texture2d<float, access::sample> source,
                                    texture2d<float, access::sample> matte,
                                    texture2d<float, access::read> distance,
                                    constant StyleEffect &e, int2 offset, uint2 p) {
        uint2 local = uint2(int2(p) + offset);
        float2 q = float2(local) + 0.5;
        float strength = 0.0, secondary = 0.0;
        switch (e.kind) {
            case dropShadow:
            case innerShadow: {
                float2 pos = q - e.offset;
                float a = e.geometry.x > 0 ? float(matte.sample(styleZero, pos).r)
                                           : float(source.sample(styleZero, pos).a);
                strength = e.kind == innerShadow ? 1.0 - a : a;
                break;
            }
            case satin: {
                bool softened = e.geometry.x > 0;
                float a = softened ? float(matte.sample(styleZero, q - e.offset).r)
                                   : float(source.sample(styleZero, q - e.offset).a);
                float b = softened ? float(matte.sample(styleZero, q + e.offset).r)
                                   : float(source.sample(styleZero, q + e.offset).a);
                strength = abs(a - b);
                break;
            }
            case outerGlow:
            case innerGlow: {
                bool inner = e.kind == innerGlow;
                bool center = inner && (e.flags & 4);
                float a = float(source.sample(styleLinear, q).a);
                if (e.geometry.x <= 0) {
                    strength = center ? a : 0.0;
                } else if (e.technique == 1) {
                    float d = distance.read(local).r * (inner ? 1.0 : -1.0);
                    float spread = e.geometry.x * e.geometry.y;
                    strength = saturate(1.0 - (d - spread) / max(0.5, e.geometry.x - spread));
                    if (center) strength = 1.0 - strength;
                } else {
                    float blurred = float(matte.sample(styleLinear, q).r);
                    strength = inner ? saturate(2.0 * (1.0 - blurred))
                                     : saturate(2.0 * blurred);
                    if (center) strength = 1.0 - strength;
                }
                break;
            }
            case bevel: {
                if (e.geometry.x <= 0) break;
                float value = style_bevel(q, matte, e);
                if (e.position != 0) strength = value;
                if (e.position != 1 && e.position != 4) secondary = value;
                break;
            }
            case stroke: {
                float d = distance.read(local).r;
                float a = float(source.sample(styleLinear, q).a);
                // The signed distance is to the subpixel edge, not to a pixel center.
                strength = e.offset.x > 0 ? min(a, saturate(e.offset.x - d + 0.5)) : 0.0;
                secondary = e.offset.y > 0 ? min(1.0 - a, saturate(e.offset.y + d + 0.5)) : 0.0;
                break;
            }
        }
        return float2(strength, secondary);
    }

    kernel void chroma_style_mask(texture2d<float, access::sample> source [[texture(0)]],
                                  texture2d<float, access::sample> matte [[texture(1)]],
                                  texture2d<float, access::read> distance [[texture(2)]],
                                  texture2d_array<half, access::write> masks [[texture(3)]],
                                  constant StyleEffect &e [[buffer(0)]],
                                  constant int2 &offset [[buffer(1)]],
                                  uint2 p [[thread_position_in_grid]]) {
        masks.write(half4(half2(style_mask_values(source, matte, distance, e, offset, p)), 0, 0), p, uint(e.slice));
    }

    kernel void chroma_style_mask_float(texture2d<float, access::sample> source [[texture(0)]],
                                        texture2d<float, access::sample> matte [[texture(1)]],
                                        texture2d<float, access::read> distance [[texture(2)]],
                                        texture2d_array<float, access::write> masks [[texture(3)]],
                                        constant StyleEffect &e [[buffer(0)]],
                                        constant int2 &offset [[buffer(1)]],
                                        uint2 p [[thread_position_in_grid]]) {
        masks.write(float4(style_mask_values(source, matte, distance, e, offset, p), 0, 0), p, uint(e.slice));
    }

    struct StyleComposite {
        int2 origin;
        int2 targetOrigin;
        int2 inputOrigin;
        int2 outputOrigin;
        int2 clippedOrigin;
        float4 bounds;      // document min x/y, width/height
        float4 layerBounds; // layer min x/y, width/height
        float fill;
        uint count;
        uint seed;
        uint clippedColors;
        uint factor;
    };

    inline float style_contour(float coverage, constant StyleEffect &e, constant float *curves) {
        if (coverage <= 0.0) return 0.0;
        if (e.contour == 0) return saturate(coverage);
        float x = saturate(coverage) * 255.0;
        int lo = int(x);
        constant float *curve = curves + 256 * e.contour;
        if (e.flags & 1) return mix(curve[lo], curve[min(lo + 1, 255)], fract(x));
        return curve[int(round(x))];
    }

    inline float4 style_gradient(float t, device const float4 *ramp) {
        float index = saturate(t) * 255.0;
        int lo = int(index);
        return mix(ramp[lo], ramp[min(lo + 1, 255)], fract(index));
    }

    inline float style_gradient_coordinate(float2 p, float4 bounds, float4 gradient, int style, uint flags, float2 offset) {
        float2 halfSize = max(bounds.zw * 0.5, 0.5);
        float2 d = p - (bounds.xy + bounds.zw * (0.5 + offset));
        float2 axis = gradient.xy, perpendicular = float2(-axis.y, axis.x);
        float scale = gradient.z;
        float2 projected = float2(dot(d, axis), dot(d, perpendicular));
        float2 radius = max(float2(dot(abs(axis), halfSize), dot(abs(perpendicular), halfSize)) * scale, 0.001);
        float t;
        switch (style) {
            case 1: t = length(d) / (max(halfSize.x, halfSize.y) * scale); break;
            case 2: t = fract(atan2((flags & 128) ? projected.y : -projected.y, projected.x) / (2.0 * M_PI_F) + 1.0) / scale; break;
            case 3: t = abs(projected.x) / radius.x; break;
            case 4: t = (abs(projected.x) + abs(projected.y)) / max(radius.x, radius.y); break;
            default: t = 0.5 + 0.5 * projected.x / radius.x; break;
        }
        return flags & 16 ? 1.0 - t : t;
    }

    inline float2 style_gradient_position(int2 p, uint factor, float4 canvas) {
        float2 start = float2(p) * float(factor);
        float2 end = start + float(factor);
        float2 limit = canvas.xy + canvas.zw;
        // Sample the center of a reduced cell, including a partial right or bottom edge.
        end = select(end, min(end, limit), start < limit);
        return 0.5 * (start + end);
    }

    inline float style_gradient_dither(float t, float2 position, uint flags, uint seed) {
        if (flags & 64) t += (chroma_dissolve_noise(uint2(int2(floor(position))), seed) - 0.5) / 255.0;
        return t;
    }

    struct GradientFillArguments {
        float4 bounds;
        float4 canvas;
        float4 gradient;
        float2 offset;
        int2 origin;
        int style;
        uint flags;
        uint seed;
        uint factor;
    };

    kernel void chroma_gradient_fill(texture2d<float, access::write> output [[texture(0)]],
                                     constant GradientFillArguments &u [[buffer(0)]],
                                     device const float4 *ramp [[buffer(1)]],
                                     uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= output.get_width() || gid.y >= output.get_height()) return;
        int2 p = int2(gid) + u.origin;
        float2 position = style_gradient_position(p, u.factor, u.canvas);
        float t = style_gradient_coordinate(position, u.bounds, u.gradient, u.style, u.flags, u.offset);
        t = style_gradient_dither(t, position, u.flags, u.seed);
        float4 color = style_gradient(t, ramp);
        output.write(float4(color.rgb * color.a, color.a), gid);
    }

    struct PatternArguments {
        float4x4 clip;
        float4 canvas;
        float2 phase;
        float2 axisX;
        float2 axisY;
        float2 period;
        int2 origin;
        int2 first;
        int2 second;
        uint factor;
        float levelMix;
    };

    inline float4 pattern_mix(float4 a, float4 b, float amount) {
        return a * (1.0f - amount) + b * amount;
    }

    inline float4 pattern_sample(device const float4 *pixels, float2 coordinate, float2 period, int2 size) {
        float2 p = coordinate * (float2(size) / period) - 0.5f;
        float2 low = floor(p);
        float2 f = p - low;
        int2 a = (int2(low) % size + size) % size;
        int2 b = (a + 1) % size;
        float4 top = pattern_mix(pixels[a.y * size.x + a.x], pixels[a.y * size.x + b.x], f.x);
        float4 bottom = pattern_mix(pixels[b.y * size.x + a.x], pixels[b.y * size.x + b.x], f.x);
        return pattern_mix(top, bottom, f.y);
    }

    inline float4 pattern_pixel(int2 p, constant PatternArguments &u,
                                device const float4 *first, device const float4 *second) {
        float2 position = style_gradient_position(p, u.factor, u.canvas);
        float2 local = position - float2(u.origin) * float(u.factor);
        if (any(u.clip[0].zw != 0.0f)) {
            uint signs = 0;
            for (uint i = 0; i < 4; i++) {
                float4 edge = u.clip[i];
                float2 delta = local - edge.xy;
                float cross = edge.z * delta.y - edge.w * delta.x;
                signs |= (cross < 0.0f ? 1u : cross > 0.0f ? 2u : 0u);
            }
            if (signs == 3) return float4(0.0f);
        }
        float2 phase = u.phase + u.axisX * local.x + u.axisY * local.y;
        phase -= floor(phase / u.period) * u.period;
        float4 color = pattern_sample(first, phase, u.period, u.first);
        if (u.levelMix > 0.0f) color = pattern_mix(color, pattern_sample(second, phase, u.period, u.second), u.levelMix);
        return color;
    }

    kernel void chroma_pattern_fill(texture2d<float, access::write> output [[texture(0)]],
                                    constant PatternArguments &u [[buffer(0)]],
                                    device const float4 *first [[buffer(1)]],
                                    device const float4 *second [[buffer(2)]],
                                    uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= output.get_width() || gid.y >= output.get_height()) return;
        output.write(pattern_pixel(int2(gid) + u.origin, u, first, second), gid);
    }

    inline float4 style_over(float4 s, float4 d) { return s + d * (1.0 - s.a); }

    // Exterior colors use the current visible backdrop for their effect blend mode.
    // Keep the result premultiplied and separate from the backdrop so the compositor
    // can still apply the same layer blend, opacity and mask to the entire stack.
    inline float4 style_exterior(float4 stroke, float4 under, float4 backdrop, int mode, float noise) {
        if (stroke.a <= 0.0) return under;
        if (mode <= 2) return chroma_composite_pixel(stroke, under, mode, 1.0, noise);
        float4 visible = style_over(under, backdrop);
        if (visible.a > 0.0) {
            float3 rgb = stroke.rgb / stroke.a;
            stroke.rgb = stroke.a * mix(rgb, chroma_blend_color(visible.rgb / visible.a, rgb, mode), visible.a);
        }
        return style_over(stroke, under);
    }

    inline float4 style_paint(float4 color, float opacity) {
        float a = color.a * saturate(opacity);
        return float4(color.rgb * a, a);
    }

    inline void style_composite(texture2d<float, access::read> source,
                                       texture2d<float, access::read> backdrop,
                                       texture2d<float, access::write> output,
                                       texture2d_array<float, access::read> masks,
                                       texture2d<float, access::read> clipped,
                                       constant StyleComposite &u,
                                       constant StyleEffect *effects,
                                       constant float *curves,
                                       device const float4 *gradient,
                                       constant PatternArguments *pattern,
                                       device const float4 *first, device const float4 *second,
                                       uint2 tid) {
        int2 p = u.origin + int2(tid);
        uint2 local = uint2(p - u.inputOrigin);
        float4 raw = float4(source.read(local));
        float a = saturate(raw.a);
        float3 rgb = a > 0 ? raw.rgb / a : float3(0);
        if (u.clippedColors) rgb = float3(clipped.read(uint2(p - u.clippedOrigin)).rgb);
        float4 inside = float4(rgb * u.fill, u.fill);
        float4 below(0.0), outside(0.0);
        float4 background = float4(backdrop.read(uint2(p - u.targetOrigin)));
        float strokeEmboss = 0.0;
        int strokeBevel = -1;

        for (uint i = 0; i < u.count; ++i) {
            constant StyleEffect &e = effects[i];
            float2 coverage = e.slice >= 0 ? float2(masks.read(local, uint(e.slice)).rg) : float2(1.0, 0.0);
            float noise = chroma_dissolve_noise(uint2(p), u.seed ^ (uint(e.kind) * 0x9e3779b9u));
            float4 color = e.color;

            if (pattern != nullptr && e.kind == patternOverlay) {
                if (a > 0.0f) {
                    float4 paint = pattern_pixel(p, *pattern, first, second) * e.opacity;
                    inside = chroma_composite_pixel(paint, inside, e.mode, 1.0, noise);
                }
                continue;
            }

            if (e.kind == bevel) {
                if (e.position == 4) {
                    strokeEmboss = coverage.x;
                    strokeBevel = int(i);
                    continue;
                }
                for (uint side = 0; side < 2; ++side) {
                    float value = coverage[side];
                    if (value == 0.0) continue;
                    bool light = value > 0.0;
                    int mode = light ? e.mode : e.shadeMode;
                    float opacity = (light ? e.opacity : e.shadeOpacity) * style_contour(abs(value), e, curves);
                    float4 paint = style_paint(light ? e.color : e.shade, opacity);
                    if (side == 0) inside = chroma_composite_pixel(paint, inside, mode, 1.0, noise);
                    else if (a < 1.0) outside = style_exterior(paint, outside, style_over(below, background), mode, noise);
                }
                continue;
            }

            float strength = coverage.x;
            if (e.kind == innerGlow || e.kind == outerGlow) {
                strength = pow(saturate(strength), 0.5 / max(e.geometry.z, 0.01));
                if (e.gradientIndex >= 0) {
                    float jitter = chroma_dissolve_noise(uint2(p), u.seed ^ (uint(e.kind) * 0x85ebca6bu));
                    float t = 1.0 - style_contour(strength, e, curves) + (jitter - 0.5) * e.geometry.w;
                    color = style_gradient(t, gradient + e.gradientIndex);
                }
            } else if (e.gradientIndex >= 0) {
                float4 bounds = e.flags & 32 ? u.layerBounds : u.bounds;
                float2 position = style_gradient_position(p, u.factor, u.bounds);
                float t = style_gradient_coordinate(position, bounds, e.gradient, e.gradientStyle, e.flags, float2(0.0));
                t = style_gradient_dither(t, position, e.flags, u.seed ^ (uint(e.kind) * 0x9e3779b9u));
                color = style_gradient(t, gradient + e.gradientIndex);
            }

            if (e.kind == stroke) {
                if (strokeBevel >= 0 && strokeEmboss != 0.0) {
                    constant StyleEffect &b = effects[strokeBevel];
                    bool light = strokeEmboss > 0.0;
                    float opacity = (light ? b.opacity : b.shadeOpacity) * style_contour(abs(strokeEmboss), b, curves);
                    float4 shade = style_paint(light ? b.color : b.shade, opacity);
                    float4 result = chroma_composite_pixel(shade, float4(color.rgb, 1), light ? b.mode : b.shadeMode, 1, noise);
                    color.rgb = result.rgb;
                }
                if (a > 0 && coverage.x > 0) {
                    float4 paint = style_paint(color, e.opacity * coverage.x / a);
                    inside = chroma_composite_pixel(paint, inside, e.mode, 1.0, noise);
                }
                if (a < 1.0 && coverage.y > 0.0) {
                    float4 outline = style_paint(color, e.opacity * coverage.y / (1.0 - a));
                    outside = style_exterior(outline, outside, style_over(below, background), e.mode, noise);
                }
                continue;
            }

            strength = style_contour(strength, e, curves);
            if (e.kind == satin && (e.flags & 8)) strength = 1.0 - strength;
            strength *= mix(1.0, noise, e.noise);
            if (e.kind == outerGlow || (e.kind == dropShadow && (e.flags & 2))) strength *= 1.0 - a;
            float4 paint = style_paint(color, e.opacity * strength);
            if (e.kind <= outerGlow) below = style_exterior(paint, below, background, e.mode, noise);
            else inside = chroma_composite_pixel(paint, inside, e.mode, 1.0, noise);
        }

        // Interior and exterior cover complementary areas of an antialiased texel.
        float4 top = inside * a + outside * (1.0 - a);
        output.write(float4(style_over(top, below)), uint2(p - u.outputOrigin));
    }

    kernel void chroma_style_composite(texture2d<float, access::read> source [[texture(0)]],
                                       texture2d<float, access::read> backdrop [[texture(1)]],
                                       texture2d<float, access::write> output [[texture(2)]],
                                       texture2d_array<float, access::read> masks [[texture(3)]],
                                       texture2d<float, access::read> clipped [[texture(4)]],
                                       constant StyleComposite &u [[buffer(0)]],
                                       constant StyleEffect *effects [[buffer(1)]],
                                       constant float *curves [[buffer(2)]],
                                       device const float4 *gradient [[buffer(3)]],
                                       uint2 tid [[thread_position_in_grid]]) {
        style_composite(source, backdrop, output, masks, clipped, u, effects, curves, gradient,
                        nullptr, nullptr, nullptr, tid);
    }

    kernel void chroma_style_pattern_composite(texture2d<float, access::read> source [[texture(0)]],
                                       texture2d<float, access::read> backdrop [[texture(1)]],
                                       texture2d<float, access::write> output [[texture(2)]],
                                       texture2d_array<float, access::read> masks [[texture(3)]],
                                       texture2d<float, access::read> clipped [[texture(4)]],
                                       constant StyleComposite &u [[buffer(0)]],
                                       constant StyleEffect *effects [[buffer(1)]],
                                       constant float *curves [[buffer(2)]],
                                       device const float4 *gradient [[buffer(3)]],
                                       constant PatternArguments &pattern [[buffer(4)]],
                                       device const float4 *first [[buffer(5)]],
                                       device const float4 *second [[buffer(6)]],
                                       uint2 tid [[thread_position_in_grid]]) {
        style_composite(source, backdrop, output, masks, clipped, u, effects, curves, gradient,
                        &pattern, first, second, tid);
    }

    """
}
