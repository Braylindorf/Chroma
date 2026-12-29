extension ShaderSources {
    static let adjustments = """
    inline uint chroma_effect_hash(uint bits) {
        bits = (bits ^ (bits >> 16)) * 0x7feb352d;
        bits = (bits ^ (bits >> 15)) * 0x846ca68b;
        return bits ^ (bits >> 16);
    }

    inline float chroma_effect_random(uint2 xy, uint seed) {
        return float(chroma_effect_hash(xy.x * 0x9e3779b9 ^ xy.y * 0x85ebca6b ^ seed) >> 8) / 16777216.0f;
    }

    inline float adj_min(float3 c) { return min(c.x, min(c.y, c.z)); }
    inline float adj_max(float3 c) { return max(c.x, max(c.y, c.z)); }

    template <bool preciseHue = false>
    float3 adj_hsl(float3 c) {
        float high = adj_max(c), low = adj_min(c);
        float chroma = high - low, light = (high + low) * 0.5f;
        if (chroma <= 1e-7f) return float3(0, 0, light);
        if constexpr (preciseHue) {
            #pragma clang fp contract(off) reassociate(off)
            // A narrow fade amplifies rounding in the hue computation.
            float hue = high == c.x ? precise::divide(c.y - c.z, chroma) :
                        high == c.y ? 2 + precise::divide(c.z - c.x, chroma) : 4 + precise::divide(c.x - c.y, chroma);
            float turns = precise::divide(hue, 6.0f);
            return float3(turns - floor(turns), precise::divide(chroma, max(1 - abs(2 * light - 1), 1e-7f)), light);
        }
        float hue = high == c.x ? (c.y - c.z) / chroma :
                    high == c.y ? 2 + (c.z - c.x) / chroma : 4 + (c.x - c.y) / chroma;
        return float3(fract(hue / 6), chroma / max(1 - abs(2 * light - 1), 1e-7f), light);
    }

    float3 adj_rgb(float3 hsl) {
        float h = fract(hsl.x) * 6;
        float3 raw = float3(abs(h - 3) - 1, 2 - abs(h - 2), 2 - abs(h - 4));
        return saturate(hsl.z + (saturate(raw) - 0.5f) * ((1 - abs(2 * hsl.z - 1)) * hsl.y));
    }

    float adj_hue_weight(float hue, float4 bounds) {
        #pragma clang fp contract(off) reassociate(off)
        float distance = hue - bounds.x;
        if (distance < 0) distance += 360;
        if (distance < bounds.y) return precise::divide(distance, bounds.y);
        if (distance <= bounds.z) return 1;
        if (distance < bounds.w) return precise::divide(bounds.w - distance, bounds.w - bounds.z);
        return 0;
    }

    float3 adj_hue_ranges(float3 c, device const float4 *p) {
        #pragma clang fp contract(off) reassociate(off)
        float3 hsl = adj_hsl<true>(c);
        float3 shift = p[0].rgb;
        if (hsl.y > 0) {
            float hue = hsl.x * 360;
            for (uint i = 0; i < uint(p[0].w); ++i) {
                shift += p[2 + 2 * i].rgb * adj_hue_weight(hue, p[1 + 2 * i]);
            }
        }
        if (all(shift == 0)) return c;
        hsl.x += shift.x;
        hsl.y = saturate(hsl.y + hsl.y * shift.y);
        float light = clamp(shift.z, -1.0f, 1.0f);
        hsl.z += (light < 0 ? hsl.z : 1 - hsl.z) * light;
        return adj_rgb(hsl);
    }

    // Row 0 holds the Master shifts and the number of ranges, two rows each.
    template <bool ranged>
    float3 adj_hue_saturation(float3 c, device const float4 *p) {
        #pragma clang fp contract(off) reassociate(off)
        float hue = 0;
        float3 shift = float3(p[0].xy, 0), out = c;
        if constexpr (ranged) {
            float3 hsl = adj_hsl<true>(c);
            hue = hsl.x;
            if (hsl.y > 0) {
                for (uint i = 0; i < uint(p[0].w); ++i) {
                    shift += p[2 + 2 * i].rgb * adj_hue_weight(hue * 360, p[1 + 2 * i]);
                }
            }
            float light = clamp(shift.z, -1.0f, 1.0f);
            out += ((light < 0 ? adj_min(c) : adj_max(c)) - c) * abs(light);
        }
        out += ((p[0].z < 0 ? 0.0f : 1.0f) - out) * abs(p[0].z);
        if (shift.x == 0 && shift.y == 0) return out;
        float3 hsl = adj_hsl(out);
        float saturation = shift.y <= 0 || hsl.y <= 0 ? saturate(hsl.y + hsl.y * shift.y) :
                           shift.y < 1 ? min(precise::divide(hsl.y, 1 - shift.y), 1.0f) : 1.0f;
        return adj_rgb(float3((ranged ? hue : hsl.x) + shift.x, saturation, hsl.z));
    }

    float3 adj_set_luma(float3 c, float target) {
        if (target <= 0) return float3(0);
        if (target >= 1) return float3(1);
        float3 shifted = c + (target - chroma_luma(c));
        float low = adj_min(shifted), high = adj_max(shifted);
        float scale = 1;
        if (low < 0) scale = min(scale, target / (target - low));
        if (high > 1) scale = min(scale, (1 - target) / (high - target));
        return saturate(target + (shifted - target) * scale);
    }

    float adj_levels(float x, device const float4 *p) {
        float4 a = p[0];
        float normalized = saturate((x - a.x) / max(a.y - a.x, 1e-6f));
        return saturate(mix(a.w, p[1].x, powr(normalized, a.z)));
    }

    float adj_curve(float x, device const float4 *rows, uint channel) {
        float4 head = rows[channel];
        uint start = uint(head.x), count = uint(head.y);
        if (!count || x <= rows[start].x) return head.z;
        if (x >= rows[start + 2 * (count - 1)].y) return head.w;
        uint low = 0, high = count - 1;
        while (low < high) {
            uint mid = (low + high) / 2;
            if (x <= rows[start + 2 * mid].y) high = mid;
            else low = mid + 1;
        }
        float4 p = rows[start + 2 * low], m = rows[start + 2 * low + 1];
        if (x == p.y) return p.w;
        float t = (x - p.x) / (p.y - p.x);
        float d = p.w - p.z;
        return saturate(p.z + t * (m.x + t * (3 * d - 2 * m.x - m.y + t * (m.x + m.y - 2 * d))));
    }

    float adj_expose(float x, float4 p) {
        return powr(saturate(powr(max(x, 0.0f), p.w) * p.x + p.y), p.z);
    }

    float3 adj_selective(float3 c, device const float4 *p) {
        float low = adj_min(c), high = adj_max(c);
        float mid = max(min(c.x, c.y), min(max(c.x, c.y), c.z));
        float weights[] = {
            c.x == high ? high - mid : 0, c.z == low ? mid - low : 0,
            c.y == high ? high - mid : 0, c.x == low ? mid - low : 0,
            c.z == high ? high - mid : 0, c.y == low ? mid - low : 0,
            max(2 * low - 1, 0.0f), max(1 - abs(high - 0.5f) - abs(low - 0.5f), 0.0f),
            max(1 - 2 * high, 0.0f)
        };
        float3 change = 0;
        for (uint i = 0; i < 9; ++i) {
            float4 a = p[i + 1];
            float3 delta = p[0].y ? (1 - a.rgb) * (1 - a.w) - 1 : (-1 - a.rgb) * a.w - a.rgb;
            if (!p[0].x) delta *= 1 - c;
            change += clamp(delta * weights[i], -c * weights[i], (1 - c) * weights[i]);
        }
        return saturate(c + change);
    }

    float3 adj_gradient(float t, device const float4 *p) {
        uint count = uint(p[0].x);
        if (!count) return 0;
        if (t <= p[1].x) return p[2].rgb;
        uint lo = 1, hi = count;
        while (lo < hi) {
            uint mid = (lo + hi) / 2;
            if (t <= p[1 + 2 * mid].x) hi = mid;
            else lo = mid + 1;
        }
        if (lo == count) return p[2 * count].rgb;
        uint i = 1 + 2 * lo;
        float2 a = p[i - 2].xy;
        float u = (t - a.x) / max(p[i].x - a.x, 1e-6f);
        u = u < a.y ? 0.5f * u / a.y : 0.5f + 0.5f * (u - a.y) / (1 - a.y);
        return mix(p[i - 1].rgb, p[i + 1].rgb, u);
    }

    float3 adj_apply(float3 c, device const float4 *p, uint operation, uint2 xy) {
        switch (operation) {
        case 0:
            return saturate((c - 0.5f) * max(0.0f, 1 + p[0].y) + (0.5f + p[0].x));
        case 1:
            return float3(adj_levels(adj_levels(c.x, p + 2), p), adj_levels(adj_levels(c.y, p + 4), p),
                          adj_levels(adj_levels(c.z, p + 6), p));
        case 2:
            return float3(adj_curve(adj_curve(c.x, p, 1), p, 0), adj_curve(adj_curve(c.y, p, 2), p, 0),
                          adj_curve(adj_curve(c.z, p, 3), p, 0));
        case 3:
            return float3(adj_expose(c.x, p[0]), adj_expose(c.y, p[0]), adj_expose(c.z, p[0]));
        case 4: {
            if (!p[0].z) {
                float v = clamp(p[0].x, -1.0f, 1.0f), s = clamp(p[0].y, -1.0f, 1.0f);
                if (v < 0.0f) {
                    float3 hsl = adj_hsl(c);
                    float skin = max(0.0f, 1 - abs(hsl.x - 0.08f) / 0.12f);
                    hsl.y += v * (1 - 0.75f * skin) * hsl.y * hsl.y;
                    c = adj_rgb(hsl);
                }
                if (v <= 0.0f && s == 0.0f) return c;
                float3 light = powr(saturate(c), float3(2.2f));
                float peak = adj_max(light), span = peak - adj_min(light);
                if (span <= 0.0f) return c;
                float ratio = adj_min(light) / peak, red = max(0.0f, (light.r - light.g) / span);
                float amount = max(0.0f, v) * (1 - abs(s)) * ratio / (1 + ratio) * (1 - 0.42f * red);
                float gray = chroma_luma(light), pivot = mix(peak, gray, ratio);
                float gain = s * (1 + 0.8f * max(0.0f, s));
                float3 adjusted = light + (light - gray) * gain + (light - pivot) * amount;
                return powr(saturate(adjusted), float3(1.0f / 2.2f));
            }
            float3 hsl = adj_hsl(c);
            float skin = max(0.0f, 1 - abs(hsl.x - 0.08f) / 0.12f);
            float vibrance = p[0].x * (1 - 0.75f * skin);
            float weight = vibrance >= 0 ? 1 - hsl.y : hsl.y;
            hsl.y += vibrance * weight * hsl.y;
            hsl.y = saturate(hsl.y + hsl.y * p[0].y);
            return adj_rgb(hsl);
        }
        case 5: {
            float3 hsl;
            if (p[0].w) {
                float level = p[0].w < 0 ? chroma_luma(c) : (adj_max(c) + adj_min(c)) * 0.5f;
                hsl = float3(p[0].x, saturate(p[0].y), level);
            } else {
                hsl = adj_hsl(c);
                hsl.x += p[0].x;
                hsl.y = saturate(hsl.y + hsl.y * p[0].y);
            }
            float light = p[0].z;
            hsl.z += (light < 0 ? hsl.z : 1 - hsl.z) * light;
            return adj_rgb(hsl);
        }
        case 6: {
            float tone = chroma_luma(c);
            float shadows = 1 - smoothstep(0.0f, 0.5f, tone), highlights = smoothstep(0.5f, 1.0f, tone);
            float3 out = c + p[0].rgb * shadows + p[1].rgb * (1 - shadows - highlights) + p[2].rgb * highlights;
            return p[0].w ? adj_set_luma(out, tone) : saturate(out);
        }
        case 7: {
            float weights[] = {p[0].x, p[0].y, p[0].z, p[0].w, p[1].x, p[1].y};
            float sector = adj_hsl(c).x * 6;
            uint i = min(uint(sector), 5u);
            float weight = mix(weights[i], weights[(i + 1) % 6], sector - float(i));
            float low = adj_min(c);
            float gray = saturate(low + (adj_max(c) - low) * weight);
            return mix(float3(gray), adj_set_luma(p[2].rgb, gray), p[2].w);
        }
        case 8: {
            float3 out = c * (1 - (1 - p[0].rgb) * p[0].w);
            return p[1].x ? adj_set_luma(out, chroma_luma(c)) : saturate(out);
        }
        case 9: {
            float4 input = float4(c, 1);
            float red = dot(input, p[0]);
            return saturate(p[3].x ? float3(red) : float3(red, dot(input, p[1]), dot(input, p[2])));
        }
        case 10: return adj_selective(c, p);
        case 11: return 1 - c;
        case 12: return min(floor(c * p[0].x), p[0].x - 1) / (p[0].x - 1);
        case 13: return float3(chroma_luma(c) >= p[0].x ? 1 : 0);
        case 14: {
            float t = chroma_luma(c);
            if (p[0].y) t = 1 - t;
            if (p[0].z) t += (chroma_effect_random(xy, 0) - 0.5f) / 255;
            return adj_gradient(saturate(t), p);
        }
        case 15: {
            float last = p[0].y;
            float3 t = saturate(c) * last;
            uint3 i = min(uint3(t), uint(last) - 1);
            return mix(float3(p[i.x].x, p[i.y].x, p[i.z].x), float3(p[i.x + 1].x, p[i.y + 1].x, p[i.z + 1].x), t - float3(i));
        }
        case 16: return float3((adj_min(c) + adj_max(c)) * 0.5f);
        case 18: return adj_hue_ranges(c, p);
        case 19: return adj_hue_saturation<false>(c, p);
        case 21: return adj_hue_saturation<true>(c, p);
        default: return c;
        }
    }

    kernel void chroma_adjust(texture2d<float, access::read> input [[texture(0)]],
                              texture2d<float, access::write> output [[texture(1)]],
                              device const float4 *parameters [[buffer(0)]],
                              constant uint4 &args [[buffer(1)]],
                              uint2 xy [[thread_position_in_grid]]) {
        float4 p = float4(input.read(xy));
        float3 adjusted = p.a > 0 ? adj_apply(p.rgb / p.a, parameters, args.x, xy + args.yz) * p.a : float3(0);
        output.write(float4(adjusted, p.a), xy);
    }

    // The bounded kernels retain their native integer and half-float rounding behavior.
    float adj_extended_level(float x, device const float4 *p) {
        if (p[1].y) return x;
        float edge = saturate(x);
        return adj_levels(edge, p) + (x - edge) * (p[1].x - p[0].w);
    }

    float adj_extended_curve(float x, device const float4 *p, uint channel) {
        float4 head = p[channel];
        if (head.y < 0) return x;
        uint count = uint(head.y);
        if (!count) return head.z;
        uint start = uint(head.x);
        float4 first = p[start], last = p[start + 2 * (count - 1)];
        if (x >= first.x && x <= last.y) return adj_curve(x, p, channel);
        bool below = x < first.x;
        float4 segment = below ? first : last;
        float slope = clamp((segment.w - segment.z) / max(segment.y - segment.x, 0x1p-126f), -1.0f, 1.0f);
        return (below ? first.z : last.w) + (x - (below ? first.x : last.y)) * slope;
    }

    constant float adj_float_max = 0x1.fffffep127f;

    float3 adj_fit_float32(float3 c, float scale) {
        if (scale <= 1) return c * scale;
        float limit = precise::divide(adj_float_max, scale);
        return clamp(clamp(c, -limit, limit) * scale, -adj_float_max, adj_float_max);
    }

    float adj_exposure_exp2(float exponent) {
        return exponent >= 128 ? adj_float_max : precise::exp2(exponent);
    }

    float adj_extended_exposure(float x, float4 p, float4 extended) {
        float magnitude = abs(x);
        if (magnitude > extended.y || (!p.y && magnitude < 0x1p-25f)) {
            if (x == 0) return x;
            float logLight = precise::log2(magnitude) * p.w + extended.w;
            return copysign(adj_exposure_exp2(logLight * p.z), x);
        }
        float light = copysign(powr(magnitude, p.w) * p.x, x) + p.y;
        float level = abs(light);
        float result = level > extended.z ? adj_exposure_exp2(precise::log2(level) * p.z) : powr(level, p.z);
        return copysign(result, light);
    }

    // BrightnessContrastCurve. Row 0 holds the slope, Contrast and whether Brightness is negative (w), row 1 the shoulder.
    float adj_brightness_contrast(float x, device const float4 *p) {
        #pragma clang fp contract(off) reassociate(off)
        if (x <= 0) return 0;
        if (x >= 1) return 1;
        float slope = p[0].x, knee = p[1].x, steepness = p[1].y, bend = p[1].z, height = p[1].w, y;
        if (p[0].w == 0) {
            float u = (x - knee) / (1 - knee);
            y = x <= knee ? x * slope : 1 - (1 - height) * (1 - u) * precise::exp(-u * (steepness + bend * u));
        } else if (x <= height) {
            y = precise::divide(x, slope);
        } else {
            float target = -precise::log(precise::divide(1 - x, 1 - height)), z = target / (steepness + 1);
            for (uint i = 0; i < 5; ++i) {
                float rest = precise::exp(-z), u = 1 - rest;
                z -= (z + u * (steepness + bend * u) - target) / (1 + rest * (steepness + 2 * bend * u));
            }
            y = 1 - (1 - knee) * precise::exp(-z);
        }
        return saturate(y - p[0].y * precise::sinpi(2 * y));
    }

    float3 adj_apply_unbounded(float3 c, device const float4 *p, uint operation, uint2 xy) {
        float scale = max(abs(adj_min(c)), abs(adj_max(c))) > 0x1p100f ? 0x1p32f : 1.0f;
        switch (operation) {
        case 0:
            return adj_fit_float32((c / scale - 0.5f / scale) * max(0.0f, 1 + p[0].y) + (0.5f + p[0].x) / scale, scale);
        case 1:
            return float3(adj_extended_level(adj_extended_level(c.x, p + 2), p),
                          adj_extended_level(adj_extended_level(c.y, p + 4), p),
                          adj_extended_level(adj_extended_level(c.z, p + 6), p));
        case 2:
            return float3(adj_extended_curve(adj_extended_curve(c.x, p, 1), p, 0),
                          adj_extended_curve(adj_extended_curve(c.y, p, 2), p, 0),
                          adj_extended_curve(adj_extended_curve(c.z, p, 3), p, 0));
        case 3:
            if (p[1].x) return adj_fit_float32(c, p[1].x);
            return float3(adj_extended_exposure(c.x, p[0], p[1]), adj_extended_exposure(c.y, p[0], p[1]),
                          adj_extended_exposure(c.z, p[0], p[1]));
        case 6: {
            float tone = chroma_luma(c / scale) * scale;
            float shadows = 1 - smoothstep(0.0f, 0.5f, tone), highlights = smoothstep(0.5f, 1.0f, tone);
            float3 shift = p[0].rgb * shadows + p[1].rgb * (1 - shadows - highlights) + p[2].rgb * highlights;
            if (p[0].w) shift -= chroma_luma(shift);
            return c + shift;
        }
        case 8: {
            float3 input = c / scale;
            float3 out = input * (1 - (1 - p[0].rgb) * p[0].w);
            if (p[1].x) out += chroma_luma(input - out);
            return adj_fit_float32(out, scale);
        }
        case 9: {
            float4 input = float4(c / scale, 1 / scale);
            float red = dot(input, p[0]);
            return adj_fit_float32(p[3].x ? float3(red) : float3(red, dot(input, p[1]), dot(input, p[2])), scale);
        }
        case 4: case 5: case 7: case 10: case 15: case 18: case 19: case 21: {
            float peak = max(1.0f, adj_max(c));
            float3 base = precise::divide(max(c, 0.0f), float3(peak));
            float3 residual = operation == 7 ? float3(0) : min(c, 0.0f);
            if (operation != 15) return adj_apply(base, p, operation, xy) * peak + residual;
            if (!p[0].z) {
                return float3(adj_brightness_contrast(base.x, p), adj_brightness_contrast(base.y, p),
                              adj_brightness_contrast(base.z, p)) * peak + residual;
            }
            float3 x = base / (base + (1 - base) * p[0].x);
            float contrast = p[0].y;
            float3 adjusted = contrast < 0 ? x + (0.5f - x) * -contrast :
                              saturate(x + 2 * contrast * (2 * x - 1) * x * (1 - x));
            return adjusted * peak + residual;
        }
        case 12: return adj_apply(saturate(c), p, operation, xy);
        case 16: {
            #pragma clang fp reassociate(off)
            return float3(adj_min(c) * 0.5f + adj_max(c) * 0.5f);
        }
        default: return adj_apply(c, p, operation, xy);
        }
    }

    kernel void chroma_adjust_unbounded(texture2d<float, access::read> input [[texture(0)]],
                                        texture2d<float, access::write> output [[texture(1)]],
                                        device const float4 *parameters [[buffer(0)]],
                                        constant uint4 &args [[buffer(1)]],
                                        uint2 xy [[thread_position_in_grid]]) {
        float4 p = input.read(xy);
        if (p.a <= 0) {
            output.write(float4(0), xy);
        } else if (args.x == 20) {
            output.write(p, xy);
        } else {
            bool opaque = p.a == 1;
            float3 c = opaque ? p.rgb : clamp(precise::divide(p.rgb, float3(p.a)), -adj_float_max, adj_float_max);
            float3 adjusted = adj_apply_unbounded(c, parameters, args.x, xy + args.yz);
            float3 associated = opaque ? adjusted : clamp(adjusted * p.a, -adj_float_max, adj_float_max);
            output.write(float4(associated, p.a), xy);
        }
    }

    kernel void chroma_adjust_exact16(device const ushort4 *baseline [[buffer(0)]],
                                      device ushort4 *output [[buffer(1)]],
                                      device const float4 *parameters [[buffer(2)]],
                                      device const uchar *mask [[buffer(3)]],
                                      constant uint4 &args [[buffer(4)]],
                                      constant uint &flags [[buffer(5)]],
                                      uint2 xy [[thread_position_in_grid]]) {
        uint index = xy.y * args.w + xy.x;
        ushort4 original = baseline[index];
        uint coverage = flags & 1 ? uint(mask[index]) : 255;
        if (coverage && original.a != 0) {
            float3 straight = float3(original.rgb) / 65535.0f;
            float3 adjusted;
            switch (args.x) {
            case 12: {
                uint levels = uint(parameters[0].x);
                uint3 bins = min(uint3(original.rgb) * levels / 65535, levels - 1);
                adjusted = float3(bins) / float(levels - 1);
                break;
            }
            case 13: {
                uint3 c = uint3(original.rgb);
                uint luma = 299 * c.r + 587 * c.g + 114 * c.b;
                uint cutoff = (uint(parameters[0].y) << 16) | uint(parameters[0].z);
                adjusted = luma >= cutoff ? 1 : 0;
                break;
            }
            case 17:
                adjusted = float3(parameters[original.r].r, parameters[original.g].g, parameters[original.b].b);
                break;
            case 18:
                adjusted = adj_hue_ranges(precise::divide(float3(original.rgb), float3(65535.0f)), parameters);
                break;
            case 21:
                adjusted = adj_hue_saturation<true>(precise::divide(float3(original.rgb), float3(65535.0f)), parameters);
                break;
            default:
                adjusted = adj_apply(straight, parameters, args.x, xy + args.yz);
                break;
            }
            if (flags & 2 && (adjusted.r != adjusted.g || adjusted.r != adjusted.b)) {
                adjusted = chroma_luma(adjusted);
            }
            float3 candidate = coverage == 255 ? adjusted : mix(straight, adjusted, float(coverage) / 255.0f);
            original.rgb = chroma_encode_words(float4(candidate, 0)).rgb;
        }
        output[index] = original;
    }
    """
}
