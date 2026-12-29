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

    inline int style_class(float a, bool coverage) {
        return a <= 0 ? -1 : (coverage && a < 1 ? 0 : 1);
    }

    // In mixed styles the second channel tracks nonzero runs for bevel and precise glow.
    // Split long rows into independent strips. The halo covers every possible hit.
    kernel void chroma_style_runs(texture2d<float, access::read> source [[texture(0)]],
                                  texture2d<short, access::write> rows [[texture(1)]],
                                  constant int4 &options [[buffer(0)]],
                                  uint2 tid [[thread_position_in_grid]]) {
        int y = int(tid.x), width = int(source.get_width());
        int first = int(tid.y) * options.z, last = min(first + options.z, width);
        int start = max(0, first - options.x), stop = min(width, last + options.x);
        bool mixed = options.y == 2;
        int leftEdge = start, rightEdge = start;
        while (start < last) {
            int kind = style_class(source.read(uint2(start, y)).a, options.y != 0);
            int end = start + 1;
            while (end < stop && style_class(source.read(uint2(end, y)).a, options.y != 0) == kind) ++end;
            if (mixed && kind >= 0 && start >= rightEdge) {
                // Cache the entire nonzero run across all its fractional/solid transitions.
                leftEdge = start;
                rightEdge = end;
                while (rightEdge < stop && source.read(uint2(rightEdge, y)).a > 0) ++rightEdge;
            }
            for (int x = max(first, start); x < min(last, end); ++x) {
                int left = start > 0 ? x - start + 1 : 32767;
                int right = end < width ? end - x : 32767;
                int value = kind * min(left, right);
                int binary = kind < 0 ? value : min(leftEdge > 0 ? x - leftEdge + 1 : 32767,
                                                      rightEdge < width ? rightEdge - x : 32767);
                rows.write(short4(short(value), short(binary), 0, 0), uint2(x, y));
            }
            start = end;
        }
    }

    inline float style_boundary(texture2d<float, access::read> source, int x, int y, int dx, bool inside) {
        float left = x >= dx ? source.read(uint2(x - dx, y)).a : float(inside);
        float right = x + dx < int(source.get_width()) ? source.read(uint2(x + dx, y)).a : float(inside);
        return inside ? min(left, right) : 1.0 - max(left, right);
    }

    kernel void chroma_style_distance(texture2d<short, access::read> rows [[texture(0)]],
                                      texture2d<float, access::read> source [[texture(1)]],
                                      texture2d<float, access::write> field [[texture(2)]],
                                      constant int4 &options [[buffer(0)]],
                                      uint2 p [[thread_position_in_grid]]) {
        int2 center = int2(rows.read(p).rg);
        int limit = options.x, x = int(p.x), y = int(p.y), height = int(rows.get_height());
        bool inside = center.x > 0, mixed = options.y == 2;
        // At a fractional center coverage is already known. Only the
        // silhouette needs a search, which can have a much smaller radius.
        if (!options.y || center.x == 0) {
            int channel = mixed ? 1 : 0;
            int radius = options.w;
            int nearest = min(abs(center[channel]), radius + 1);
            nearest *= nearest;
            for (int dy = 1; dy <= radius && dy * dy < nearest; ++dy) {
                for (int dir = -1; dir <= 1; dir += 2) {
                    int sy = y + dir * dy;
                    if (sy < 0 || sy >= height) continue;
                    int run = int(rows.read(uint2(x, sy))[channel]);
                    int dx = (run > 0) == (center[channel] > 0) ? abs(run) : 0;
                    nearest = min(nearest, dx * dx + dy * dy);
                }
            }
            float edge = source.read(p).a - 0.5;
            float d = sqrt(float(nearest)) - 0.5;
            if (center[channel] < 0) d = -d;
            else if (nearest == 1) d = edge;
            field.write(float4(center.x == 0 ? edge : d, d, 0, 0), p);
            return;
        }

        // A stronger boundary up to one pixel farther away can overtake
        // the nearest. Test every candidate that can still improve the result.
        float reach = float(limit + 1);
        int binary = mixed ? options.w + 1 : 0;
        binary *= binary;
        for (int dy = 0; dy <= limit && (float(dy) < reach || dy * dy < binary); ++dy) {
            for (int dir = dy == 0 ? 1 : -1; dir <= 1; dir += 2) {
                int sy = y + dir * dy;
                if (sy < 0 || sy >= height) continue;
                int2 run = int2(rows.read(uint2(x, sy)).rg);
                if (mixed) {
                    int bx = inside == (run.y > 0) ? abs(run.y) : 0;
                    binary = min(binary, bx * bx + dy * dy);
                }
                int rx = (inside ? run.x > 0 : run.x < 0) ? abs(run.x) : 0;
                int candidate = rx * rx + dy * dy;
                while (candidate <= limit * limit && float(candidate) < reach * reach) {
                    float cost = style_boundary(source, x, sy, rx, inside);
                    reach = min(reach, sqrt(float(candidate)) + cost);
                    ++rx;
                    candidate = rx * rx + dy * dy;
                }
            }
        }
        float distance = reach - 0.5, silhouette = sqrt(float(binary)) - 0.5;
        field.write(float4(inside ? distance : -distance, inside ? silhouette : -silhouette, 0, 0), p);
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
        height.write(float4(style_height(distance.read(p)[(e.flags & 512) ? 1 : 0], e)), p);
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
                    float d = distance.read(local)[(e.flags & 512) ? 1 : 0] * (inner ? 1.0 : -1.0);
                    float spread = e.geometry.x * e.geometry.y;
                    strength = saturate(1.0 - (d - spread) / max(0.5, e.geometry.x - spread));
                    if (center) strength = 1.0 - strength;
                } else {
                    float blurred = float(matte.sample(styleLinear, q).r);
                    float edge = inner ? 1.0 - blurred : blurred;
                    strength = e.flags & 256 ? saturate(edge / max(e.geometry.z, 0.01)) : saturate(2.0 * edge);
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
        if (flags & 2048) {
            // Linear PSD gradients have two snapped endpoints. Their midpoint can lie between pixels.
            float2 delta = p - (bounds.xy + gradient.zw + bounds.zw * offset);
            float t = 0.5 + 0.5 * dot(delta, gradient.xy) / dot(gradient.xy, gradient.xy);
            return flags & 16 ? 1.0 - t : t;
        }
        float2 halfSize = max(bounds.zw * 0.5, 0.5);
        float2 d = p - (bounds.xy + bounds.zw * (0.5 + offset));
        bool pixelAxis = (flags & 256) && style != 0;
        if (pixelAxis || gradient.w > 0) {
            d = p - (bounds.xy + floor(halfSize) + 0.5 + bounds.zw * offset);
            if (style == 2 && all(d == 0)) d = float2(1, 0);
        }
        float2 axis = gradient.xy, perpendicular = float2(-axis.y, axis.x);
        float scale = gradient.z;
        float2 projected = float2(dot(d, axis), dot(d, perpendicular));
        float2 radius = max(float2(dot(abs(axis), halfSize), dot(abs(perpendicular), halfSize)) * scale, 0.001);
        if (pixelAxis) radius = float2(dot(axis, axis));
        float t;
        switch (style) {
            case 1: t = length(d) / (pixelAxis ? length(axis) : max(halfSize.x, halfSize.y) * scale); break;
            case 2: {
                float y = (flags & 128) ? projected.y : -projected.y;
                // A snapped axis can give a negative zero along an entire row or column.
                // Metal atan2 can take the opposite turn there. Match the CPU's quarter turn.
                if (pixelAxis && projected.x == 0.0) t = y > 0.0 ? 0.25 : 0.75;
                else t = fract(atan2(y, projected.x) / (2.0 * M_PI_F) + 1.0) / scale;
                break;
            }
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
        long2 direction;
        long2 slope;
        int2 gridOrigin;
        int2 gridX;
        int2 gridY;
        long2 turnPhase;
        int2 turnSpacing;
        int2 turnSize;
        int2 turnStart;
        int quarters;
        uint bounds;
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

    // Matches PatternFillBounds.
    inline float4 pattern_bound(float4 value, uint bounds) {
        float alpha = clamp(value.a, 0.0f, 1.0f);
        if (bounds == 0) return float4(value.rgb, alpha);
        float4 color = clamp(value, 0.0f, alpha);
        return bounds == 2 ? floor(color * 255.0f + 0.5001f) / 255.0f : color;
    }

    // One texel of a repeat enlarged through the weight table in `second`.
    inline float4 pattern_enlarged(int2 p, constant PatternArguments &u,
                                   device const float4 *first, device const float4 *second) {
        int2 size = u.quarters % 2 == 0 ? u.turnSize : u.turnSize.yx;
        if (u.quarters == 1) p = int2(size.x - 1 - p.y, p.x);
        else if (u.quarters == 2) p = size - 1 - p;
        else if (u.quarters == 3) p = int2(p.y, size.y - 1 - p.x);
        float4 column = second[2 * p.x], columnEnd = second[2 * p.x + 1];
        float4 row = second[2 * (size.x + p.y)], rowEnd = second[2 * (size.x + p.y) + 1];
        float across[6] = { column.y, column.z, column.w, columnEnd.x, columnEnd.y, columnEnd.z };
        float down[6] = { row.y, row.z, row.w, rowEnd.x, rowEnd.y, rowEnd.z };
        int2 start = int2(int(column.x), int(row.x));
        float4 result = 0.0f;
        for (int m = 0; m < 6; m++) {
            int y = clamp(start.y + m, 0, u.first.y - 1) * u.first.x;
            float4 sum = 0.0f;
            for (int n = 0; n < 6; n++) sum += first[y + clamp(start.x + n, 0, u.first.x - 1)] * across[n];
            result += pattern_bound(sum, u.bounds) * down[m];
        }
        return pattern_bound(result, u.bounds);
    }

    inline float4 pattern_turn_weights(int phase) {
        float t = float(phase) / 128.0f;
        float t2 = t * t, t3 = t2 * t;
        return float4(-0.75f * t + 1.5f * t2 - 0.75f * t3, 1.0f - 2.25f * t2 + 1.25f * t3,
                      0.75f * t + 1.5f * t2 - 1.25f * t3, 0.75f * t3 - 0.75f * t2);
    }

    // The origin of the copy that owns a position. Only whole pixels decide it.
    inline int pattern_turn_copy(long position, int length, int start) {
        int whole = start < 0 ? int((position + 0xFFFFFFFFL) >> 32) + length - 1 : int(position >> 32);
        int rest = whole % length;
        return whole - (rest < 0 ? rest + length : rest);
    }

    // How a pattern is read. Each way has kernels of its own, because unused code slows down the others.
    constant int patternSmooth = 0;
    constant int patternTurned = 1;
    constant int patternEnlarged = 2;
    // Added to one of these when a reduced cell averages the pixels of the full view.
    constant int patternAveraged = 4;

    // The integer steps of PatternFillTurn.
    inline float4 pattern_turned(int2 local, constant PatternArguments &u,
                                 device const float4 *first, device const float4 *second, int reading) {
        int2 p = u.gridOrigin + u.gridX * local.x + u.gridY * local.y;
        long c = u.direction.x, s = u.direction.y, up = 0xFFFFFFFFL;
        long i = pattern_turn_copy(p.x * c - p.y * s, u.turnSpacing.x, u.turnStart.x);
        long j = pattern_turn_copy(p.x * s + p.y * c, u.turnSpacing.y, u.turnStart.y);
        long rowBias = u.turnPhase.x == 0 ? up : 0;
        p -= int2(int((i * c + j * s + up) >> 32), int((j * c - i * s + rowBias) >> 32));
        int2 last = u.turnSize - 1;
        if (s == 0) {
            p = clamp(p - u.turnStart, int2(0), last);
            if (reading == patternEnlarged) return pattern_enlarged(p, u, first, second);
            return first[p.y * u.turnSize.x + p.x];
        }
        // Positions count 1/128 of a texel.
        int v = int(((2 * p.x + 1) * s + 2 * p.y * c + u.turnPhase.y) >> 26);
        float4 across = pattern_turn_weights(v & 127);
        int row = (v >> 7) - 1;
        long x = 2 * p.x * u.slope.x + u.turnPhase.x;
        float4 result = 0.0f;
        for (int k = 0; k < 4; k++) {
            int y = clamp(row + k - u.turnStart.y, 0, last.y);
            int projected = u.turnPhase.x == 0 ? row + k : y + u.turnStart.y;
            int phase = int((x - (2 * projected + 1) * u.slope.y) >> 26);
            float4 along = pattern_turn_weights(phase & 127);
            int4 columns = clamp((phase >> 7) - u.turnStart.x + int4(-1, 0, 1, 2), 0, last.x);
            float4 sum = 0.0f;
            if (reading == patternEnlarged) {
                for (int n = 0; n < 4; n++) sum += pattern_enlarged(int2(columns[n], y), u, first, second) * along[n];
            } else {
                columns += y * u.turnSize.x;
                sum = first[columns.x] * along.x + first[columns.y] * along.y
                    + first[columns.z] * along.z + first[columns.w] * along.w;
            }
            result += pattern_bound(sum, u.bounds) * across[k];
        }
        return pattern_bound(result, u.bounds);
    }

    // One pixel of the full view, or one smooth sample. `local` is its center from the tile's origin.
    inline float4 pattern_drawn(float2 local, constant PatternArguments &u,
                                device const float4 *first, device const float4 *second, int reading) {
        if (reading != patternSmooth) return pattern_turned(int2(floor(local)), u, first, second, reading);
        float2 phase = u.phase + u.axisX * local.x + u.axisY * local.y;
        phase -= floor(phase / u.period) * u.period;
        float4 color = pattern_sample(first, phase, u.period, u.first);
        if (u.levelMix > 0.0f) color = pattern_mix(color, pattern_sample(second, phase, u.period, u.second), u.levelMix);
        return u.bounds == 2 ? pattern_bound(color, 2) : color;
    }

    inline float4 pattern_pixel(int2 p, constant PatternArguments &u,
                                device const float4 *first, device const float4 *second, int reading) {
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
        if (reading < patternAveraged) return pattern_drawn(local, u, first, second, reading);
        // Matches PatternFillSampler. A cell at the right or bottom edge has only the pixels that are on the canvas.
        int2 start = (p - u.origin) * int(u.factor), block = int2(round(2.0f * local)) - 2 * start;
        int2 side = min(block, 8), reach = max(block, 8);
        float2 corner = float2(start) + 0.5f;
        float4 sum = 0.0f;
        for (int j = 0; j < side.y; j++) {
            for (int i = 0; i < side.x; i++) {
                int2 from = (int2(i, j) * reach) >> 3, share = ((int2(i + 1, j + 1) * reach) >> 3) - from;
                int2 jitter = int2(49472 * i + 37345 * j, 37345 * i + 49472 * j) & 65535;
                int2 place = from + ((jitter * share) >> 16);
                sum += pattern_drawn(corner + float2(place), u, first, second, reading - patternAveraged);
            }
        }
        return sum / float(side.x * side.y);
    }

    template <int reading>
    [[kernel]] void pattern_fill(texture2d<float, access::write> output [[texture(0)]],
                                 constant PatternArguments &u [[buffer(0)]],
                                 device const float4 *first [[buffer(1)]],
                                 device const float4 *second [[buffer(2)]],
                                 uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= output.get_width() || gid.y >= output.get_height()) return;
        output.write(pattern_pixel(int2(gid) + u.origin, u, first, second, reading), gid);
    }
    template [[host_name("chroma_pattern_fill")]] [[kernel]]
    decltype(pattern_fill<patternSmooth>) pattern_fill<patternSmooth>;
    template [[host_name("chroma_turned_pattern_fill")]] [[kernel]]
    decltype(pattern_fill<patternTurned>) pattern_fill<patternTurned>;
    template [[host_name("chroma_enlarged_pattern_fill")]] [[kernel]]
    decltype(pattern_fill<patternEnlarged>) pattern_fill<patternEnlarged>;
    template [[host_name("chroma_averaged_pattern_fill")]] [[kernel]]
    decltype(pattern_fill<patternAveraged>) pattern_fill<patternAveraged>;
    template [[host_name("chroma_averaged_turned_pattern_fill")]] [[kernel]]
    decltype(pattern_fill<patternAveraged + patternTurned>) pattern_fill<patternAveraged + patternTurned>;
    template [[host_name("chroma_averaged_enlarged_pattern_fill")]] [[kernel]]
    decltype(pattern_fill<patternAveraged + patternEnlarged>) pattern_fill<patternAveraged + patternEnlarged>;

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

    // How a layer meets its backdrop, for the kernels that draw the effects on the result.
    struct StyleBlend {
        int2 maskOrigin;
        int2 groupOrigin;
        int2 startOrigin;
        float opacity;
        float maskDefault;
        float neutral;
        float groupFill;
        int mode;
        uint content; // the effects before this one are below the content or blend together with it
        uint flags;
    };
    // Flags of StyleBlend: 1 has a mask texture, 2 is in a Pass Through group with Fill below 1, 4 continues on the colors in
    // `start`, 8 stops at those colors for layers to be drawn on them, 16 reads the unmasked paint from `start`.

    // The final mix applies shape coverage, mask and opacity. They influence how much of the
    // group's backdrop shows through here, but must not attenuate the paint a second time.
    inline float4 style_outer_pixel(float4 paint, float4 current, int mode, float noise, float weight,
                                    constant StyleBlend &blend, float4 group, bool scalesOpacity) {
        if (paint.a <= 0.0) return current;
        if (!(blend.flags & 2) || mode <= 2)
            return chroma_effect_composite(paint, current, mode, noise, scalesOpacity);
        float neutral = scalesOpacity ? chroma_effect_fill_neutral(mode) : -2.0;
        if (neutral >= -1.5) {
            float fill = saturate(paint.a);
            return chroma_group_color(paint.rgb / paint.a, fill * weight, current, group, blend.groupFill, mode, fill, neutral);
        }
        float4 color = chroma_group_color(paint.rgb / paint.a, paint.a * weight, current, group, blend.groupFill, mode, 1.0, -1.0);
        return mix(current, color, paint.a);
    }

    // `finishes` draws the content and the effects one after the other on the backdrop, and mixes the result into it by `weight`.
    // The shadows and the outer glow come first in `effects`. Otherwise the output is the layer's appearance on its own.
    template<bool finishes>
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
                                       int reading, uint2 tid, constant StyleBlend *blend = nullptr, float weight = 1.0,
                                       float4 group = float4(0.0), float4 start = float4(0.0)) {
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
        // The content's backdrop, which includes a shadow that isn't knocked out.
        float4 under = background;
        float outer = 0.0; // coverage painted outside the shape
        if (finishes) {
            inside = float4(rgb, 1.0);
            if (blend->flags & 16) inside = u.clippedColors ? float4(rgb * start.a, start.a) : start;
            outside = background;
        }

        for (uint i = 0; ; ++i) {
            if (finishes && i == blend->content) {
                bool inGroup = (blend->flags & 2) && blend->mode > 2;
                if (blend->flags & 4) inside = start;
                else if (blend->flags & 16) {
                    // Fill and the blend mode apply to the actual paint. The mask shapes the result including the effects.
                    // Only when Transparency Shapes Layer is off (flag 32) does paint alpha also scale Fill inside the blend.
                    if (inside.a > 0.0) {
                        float3 paintColor = inside.rgb / inside.a;
                        if (blend->flags & 32) {
                            inside = chroma_content_pixel(paintColor, a * weight, under, inGroup, group, blend->groupFill,
                                                          blend->mode, u.fill * inside.a, blend->neutral);
                        } else {
                            float4 blended = chroma_content_pixel(paintColor, a * weight * inside.a, under, inGroup, group,
                                                                  blend->groupFill, blend->mode, u.fill, blend->neutral);
                            inside = mix(under, blended, inside.a);
                        }
                    } else {
                        inside = under;
                    }
                } else {
                    inside = chroma_content_pixel(inside.rgb, a * weight, under, inGroup, group, blend->groupFill,
                                                  blend->mode, u.fill, blend->neutral);
                }
            }
            if (i >= u.count) break;
            constant StyleEffect &e = effects[i];
            bool scales = (e.flags & 1024) != 0;
            float2 coverage = e.slice >= 0 ? float2(masks.read(local, uint(e.slice)).rg) : float2(1.0, 0.0);
            float noise = chroma_dissolve_noise(uint2(p), u.seed ^ (uint(e.kind) * 0x9e3779b9u));
            float4 color = e.color;

            if (pattern != nullptr && e.kind == patternOverlay) {
                if (a > 0.0f) {
                    float4 paint = pattern_pixel(p, *pattern, first, second, reading) * e.opacity;
                    inside = chroma_effect_composite(paint, inside, e.mode, noise, scales);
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
                    if (side == 0) inside = chroma_effect_composite(paint, inside, mode, noise, scales);
                    else if (finishes) {
                        outside = style_outer_pixel(paint, outside, mode, noise, weight * (1 - a), *blend, group, scales);
                        outer = paint.a + outer * (1.0 - paint.a);
                    }
                    else if (a < 1.0) outside = style_exterior(paint, outside, style_over(below, background), mode, noise);
                }
                continue;
            }

            float strength = coverage.x;
            if (e.kind == innerGlow || e.kind == outerGlow) {
                float gain = 0.5 / max(e.geometry.z, 0.01);
                if (!(e.flags & 256)) strength = pow(saturate(strength), gain);
                else if (e.technique == 1) strength = saturate(strength * gain);
                if (e.gradientIndex >= 0) {
                    float jitter = chroma_dissolve_noise(uint2(p), u.seed ^ (uint(e.kind) * 0x85ebca6bu));
                    float t = 1.0 - style_contour(strength, e, curves) + (jitter - 0.5) * e.geometry.w;
                    color = style_gradient(t, gradient + e.gradientIndex);
                }
            } else if (e.gradientIndex >= 0) {
                float4 bounds = e.flags & 32 ? u.layerBounds : u.bounds;
                if (e.kind == stroke) bounds += float4(-1, -1, 2, 2) * e.gradient.w;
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
                    float4 result = chroma_effect_composite(shade, float4(color.rgb, 1), light ? b.mode : b.shadeMode,
                                                            noise, (b.flags & 1024) != 0);
                    color.rgb = result.rgb;
                }
                if (a > 0 && coverage.x > 0) {
                    float4 paint = style_paint(color, e.opacity * coverage.x / a);
                    inside = chroma_effect_composite(paint, inside, e.mode, noise, scales);
                }
                if (a < 1.0 && coverage.y > 0.0) {
                    float4 outline = style_paint(color, e.opacity * coverage.y / (1.0 - a));
                    outside = finishes ? style_outer_pixel(outline, outside, e.mode, noise, weight * (1 - a), *blend, group, scales)
                                       : style_exterior(outline, outside, style_over(below, background), e.mode, noise);
                    outer = outline.a + outer * (1.0 - outline.a);
                }
                continue;
            }

            strength = style_contour(strength, e, curves);
            if (e.kind == satin && (e.flags & 8)) strength = 1.0 - strength;
            strength *= mix(1.0, noise, e.noise);
            if (!finishes && (e.kind == outerGlow || (e.kind == dropShadow && (e.flags & 2)))) {
                if (e.flags & 256) {
                    // Only the part outside the shape shows it, under the outer parts of a bevel or stroke.
                    if (a < 1.0) outside = style_exterior(style_paint(color, e.opacity * strength), outside,
                                                          style_over(below, background), e.mode, noise);
                    continue;
                }
                strength *= 1.0 - a;
            }
            float4 paint = style_paint(color, e.opacity * strength);
            if (finishes && e.kind <= outerGlow) {
                bool behind = e.kind == dropShadow && !(e.flags & 2);
                outside = style_outer_pixel(paint, outside, e.mode, noise, behind ? weight : weight * (1 - a), *blend, group, scales);
                outer = paint.a + outer * (1.0 - paint.a);
                if (behind) under = style_outer_pixel(paint, under, e.mode, noise, weight, *blend, group, scales);
            } else if (e.kind <= outerGlow) below = style_exterior(paint, below, background, e.mode, noise);
            else inside = chroma_effect_composite(paint, inside, e.mode, noise, scales);
        }

        // Interior and exterior cover complementary areas of an antialiased texel.
        if (finishes && (blend->flags & 8)) {
            output.write(a > 0.0 ? inside : background, uint2(p - u.outputOrigin));
            return;
        }
        float4 top = inside * a + outside * (1.0 - a);
        if (finishes) {
            if (blend->mode == 2) { // Scatter the coverage of the content and its effects together.
                float covered = a + outer * (1.0 - a);
                if (covered > 0.0) top = (top - background * (1.0 - covered)) / covered;
                weight = chroma_dissolve_coverage(uint2(p), u.factor, u.seed, weight * covered);
            }
            output.write(mix(background, top, weight), uint2(p - u.outputOrigin));
            return;
        }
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
        style_composite<false>(source, backdrop, output, masks, clipped, u, effects, curves, gradient,
                        nullptr, nullptr, nullptr, patternSmooth, tid);
    }

    template <int reading>
    [[kernel]] void style_pattern_composite(texture2d<float, access::read> source [[texture(0)]],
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
        style_composite<false>(source, backdrop, output, masks, clipped, u, effects, curves, gradient,
                        &pattern, first, second, reading, tid);
    }
    template [[host_name("chroma_style_pattern_composite")]] [[kernel]]
    decltype(style_pattern_composite<patternSmooth>) style_pattern_composite<patternSmooth>;
    template [[host_name("chroma_style_turned_pattern_composite")]] [[kernel]]
    decltype(style_pattern_composite<patternTurned>) style_pattern_composite<patternTurned>;
    template [[host_name("chroma_style_enlarged_pattern_composite")]] [[kernel]]
    decltype(style_pattern_composite<patternEnlarged>) style_pattern_composite<patternEnlarged>;
    template [[host_name("chroma_style_averaged_pattern_composite")]] [[kernel]]
    decltype(style_pattern_composite<patternAveraged>) style_pattern_composite<patternAveraged>;
    template [[host_name("chroma_style_averaged_turned_pattern_composite")]] [[kernel]]
    decltype(style_pattern_composite<patternAveraged + patternTurned>) style_pattern_composite<patternAveraged + patternTurned>;
    template [[host_name("chroma_style_averaged_enlarged_pattern_composite")]] [[kernel]]
    decltype(style_pattern_composite<patternAveraged + patternEnlarged>) style_pattern_composite<patternAveraged + patternEnlarged>;

    inline float style_weight(texture2d<float, access::read> mask, constant StyleBlend &blend, int2 p) {
        if (!(blend.flags & 1)) return blend.opacity * blend.maskDefault;
        int2 m = p - blend.maskOrigin;
        bool inside = all(m >= 0) && m.x < int(mask.get_width()) && m.y < int(mask.get_height());
        return blend.opacity * (inside ? mask.read(uint2(m)).r : blend.maskDefault);
    }

    inline float4 style_group(texture2d<float, access::read> group, constant StyleBlend &blend, int2 p) {
        return blend.flags & 2 ? group.read(uint2(p - blend.groupOrigin)) : float4(0.0);
    }

    inline float4 style_start(texture2d<float, access::read> start, constant StyleBlend &blend, int2 p) {
        return blend.flags & (4 | 16) ? start.read(uint2(p - blend.startOrigin)) : float4(0.0);
    }

    kernel void chroma_style_finish(texture2d<float, access::read> source [[texture(0)]],
                                       texture2d<float, access::read> backdrop [[texture(1)]],
                                       texture2d<float, access::write> output [[texture(2)]],
                                       texture2d_array<float, access::read> masks [[texture(3)]],
                                       texture2d<float, access::read> clipped [[texture(4)]],
                                       texture2d<float, access::read> mask [[texture(5)]],
                                       texture2d<float, access::read> group [[texture(6)]],
                                       texture2d<float, access::read> start [[texture(7)]],
                                       constant StyleComposite &u [[buffer(0)]],
                                       constant StyleEffect *effects [[buffer(1)]],
                                       constant float *curves [[buffer(2)]],
                                       device const float4 *gradient [[buffer(3)]],
                                       constant StyleBlend &blend [[buffer(7)]],
                                       uint2 tid [[thread_position_in_grid]]) {
        int2 p = u.origin + int2(tid);
        style_composite<true>(source, backdrop, output, masks, clipped, u, effects, curves, gradient,
                              nullptr, nullptr, nullptr, patternSmooth, tid, &blend, style_weight(mask, blend, p), style_group(group, blend, p),
                              style_start(start, blend, p));
    }

    template <int reading>
    [[kernel]] void style_pattern_finish(texture2d<float, access::read> source [[texture(0)]],
                                       texture2d<float, access::read> backdrop [[texture(1)]],
                                       texture2d<float, access::write> output [[texture(2)]],
                                       texture2d_array<float, access::read> masks [[texture(3)]],
                                       texture2d<float, access::read> clipped [[texture(4)]],
                                       texture2d<float, access::read> mask [[texture(5)]],
                                       texture2d<float, access::read> group [[texture(6)]],
                                       texture2d<float, access::read> start [[texture(7)]],
                                       constant StyleComposite &u [[buffer(0)]],
                                       constant StyleEffect *effects [[buffer(1)]],
                                       constant float *curves [[buffer(2)]],
                                       device const float4 *gradient [[buffer(3)]],
                                       constant PatternArguments &pattern [[buffer(4)]],
                                       device const float4 *first [[buffer(5)]],
                                       device const float4 *second [[buffer(6)]],
                                       constant StyleBlend &blend [[buffer(7)]],
                                       uint2 tid [[thread_position_in_grid]]) {
        int2 p = u.origin + int2(tid);
        style_composite<true>(source, backdrop, output, masks, clipped, u, effects, curves, gradient,
                              &pattern, first, second, reading, tid, &blend, style_weight(mask, blend, p), style_group(group, blend, p),
                              style_start(start, blend, p));
    }
    template [[host_name("chroma_style_pattern_finish")]] [[kernel]]
    decltype(style_pattern_finish<patternSmooth>) style_pattern_finish<patternSmooth>;
    template [[host_name("chroma_style_turned_pattern_finish")]] [[kernel]]
    decltype(style_pattern_finish<patternTurned>) style_pattern_finish<patternTurned>;
    template [[host_name("chroma_style_enlarged_pattern_finish")]] [[kernel]]
    decltype(style_pattern_finish<patternEnlarged>) style_pattern_finish<patternEnlarged>;
    template [[host_name("chroma_style_averaged_pattern_finish")]] [[kernel]]
    decltype(style_pattern_finish<patternAveraged>) style_pattern_finish<patternAveraged>;
    template [[host_name("chroma_style_averaged_turned_pattern_finish")]] [[kernel]]
    decltype(style_pattern_finish<patternAveraged + patternTurned>) style_pattern_finish<patternAveraged + patternTurned>;
    template [[host_name("chroma_style_averaged_enlarged_pattern_finish")]] [[kernel]]
    decltype(style_pattern_finish<patternAveraged + patternEnlarged>) style_pattern_finish<patternAveraged + patternEnlarged>;

    """
}
