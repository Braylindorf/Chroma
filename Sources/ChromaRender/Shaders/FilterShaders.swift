extension ShaderSources {
    static let filters = """
    constexpr sampler effects_linear(coord::pixel, address::clamp_to_edge, filter::linear);
    constant float effects_pi = 3.14159265358979323846f;

    struct FilterArguments {
        float4 values;
        float4 foreground;
        float4 background;
        int4 geometry; // source origin, canvas size
        int4 options;  // operation, integer offsets, seed or wrap
    };

    int2 filter_size(texture2d<float, access::sample> source) {
        return int2(source.get_width(), source.get_height());
    }

    float4 filter_read(texture2d<float, access::sample> source, int2 p) {
        return float4(source.read(uint2(clamp(p, int2(0), filter_size(source) - 1))));
    }

    float4 filter_sample(texture2d<float, access::sample> source, float2 p) {
        return float4(source.sample(effects_linear, p));
    }

    float4 filter_sample_offset(texture2d<float, access::sample> source, int2 pixel, float2 delta) {
        // Keep the fractional part independent of the pixel's distance from the band origin.
        int2 lo = pixel + int2(floor(delta));
        float2 f = fract(delta);
        float4 a = mix(filter_read(source, lo), filter_read(source, lo + int2(1, 0)), f.x);
        float4 b = mix(filter_read(source, lo + int2(0, 1)), filter_read(source, lo + 1), f.x);
        return mix(a, b, f.y);
    }

    float4 filter_sample32(texture2d<float, access::sample> source, float2 p) {
        return filter_sample_offset(source, int2(0), p - 0.5f);
    }

    float3 filter_rgb(float4 pixel) {
        return pixel.a > 0 ? pixel.rgb / pixel.a : float3(0);
    }

    float4 filter_rgba(float3 rgb, float alpha) {
        return float4(saturate(rgb) * alpha, alpha);
    }

    float3 filter_neighbor(float4 sample, float3 center) {
        // A transparent neighbor carries no color information.
        return sample.rgb + center * (1 - sample.a);
    }

    float2 filter_rotate(float2 p, float angle) {
        float s = sin(angle), c = cos(angle);
        return float2(p.x * c - p.y * s, p.x * s + p.y * c);
    }

    float4 filter_associate_words(ushort4 words) {
        float4 color = float4(words) / 65535.0f;
        return float4(color.rgb * color.a, color.a);
    }

    kernel void chroma_decode_filter_mask8(texture2d<float, access::write> output [[texture(0)]],
                                            device const uchar *codes [[buffer(0)]],
                                            uint2 xy [[thread_position_in_grid]]) {
        float code = float(codes[xy.y * output.get_width() + xy.x]) / 255.0f;
        output.write(float4(code, code, code, 1), xy);
    }

    kernel void chroma_encode_filter_mask8(texture2d<float, access::read> filtered [[texture(0)]],
                                            device const uchar *baseline [[buffer(0)]],
                                            device uchar *output [[buffer(1)]],
                                            device const uchar *selection [[buffer(2)]],
                                            constant uint4 &layout [[buffer(3)]],
                                            constant float &outside [[buffer(4)]],
                                            uint2 xy [[thread_position_in_grid]]) {
        uint index = xy.y * layout.z + xy.x;
        uint2 at = xy + layout.xy;
        uchar code = baseline[at.y * filtered.get_width() + at.x];
        uint weight = layout.w ? uint(selection[index]) : 255u;
        if (weight == 0) {
            output[index] = code;
            return;
        }
        float4 candidate = filtered.read(at);
        if (weight != 255) {
            // Match the half-float selection blend used by the byte raster path.
            float gray = float(half(float(code) / 255.0f));
            float4 before = float4(gray, gray, gray, 1);
            candidate = float4(half4(before + (candidate - before) * (float(weight) / 255.0f)));
        }
        float gray = candidate.r == candidate.g && candidate.r == candidate.b ? candidate.r : chroma_luma(candidate.rgb);
        // Unwrapped Offset fills beyond the input. Convert that transparent fraction to the mask default.
        float value = outside >= 0 ? gray + (1 - candidate.a) * outside : (candidate.a > 0 ? gray / candidate.a : 0);
        output[index] = uchar(round(saturate(value) * 255.0f));
    }

    kernel void chroma_decode_exact16_filter(texture2d<float, access::write> output [[texture(0)]],
                                              device const ushort4 *words [[buffer(0)]],
                                              uint2 xy [[thread_position_in_grid]]) {
        output.write(filter_associate_words(words[xy.y * output.get_width() + xy.x]), xy);
    }

    kernel void chroma_encode_exact16_filter(texture2d<float, access::read> filtered [[texture(0)]],
                                              device const ushort4 *baseline [[buffer(0)]],
                                              device ushort4 *output [[buffer(1)]],
                                              device const uchar *mask [[buffer(2)]],
                                              constant uint4 &args [[buffer(3)]],
                                              uint2 xy [[thread_position_in_grid]]) {
        uint index = xy.y * args.z + xy.x;
        uint2 at = xy + args.xy;
        ushort4 original = baseline[at.y * filtered.get_width() + at.x];
        ushort4 encoded = original;
        uint coverage = args.w & 1 ? uint(mask[index]) : 255u;
        if (coverage != 0) {
            float4 before = filter_associate_words(original);
            float4 candidate = filtered.read(at);
            if (any(candidate != before)) {
                if (args.w & 2 && (candidate.r != candidate.g || candidate.r != candidate.b)) {
                    candidate.rgb = chroma_luma(candidate.rgb);
                }
                float4 result = coverage == 255 ? candidate : before + (candidate - before) * (float(coverage) / 255.0f);
                encoded = chroma_encode_words(float4(filter_rgb(result), result.a));
                if (encoded.a == 0) encoded.rgb = original.rgb;
            }
        }
        output[index] = encoded;
    }

    kernel void chroma_reduce_half(texture2d<float, access::sample> input [[texture(0)]],
                                   texture2d<float, access::write> output [[texture(1)]],
                                   uint2 xy [[thread_position_in_grid]]) {
        output.write(float4(filter_sample(input, float2(xy) * 2 + 1)), xy);
    }

    kernel void chroma_gaussian_axis(texture2d<float, access::sample> input [[texture(0)]],
                                     texture2d<float, access::write> output [[texture(1)]],
                                     constant float2 *taps [[buffer(0)]],
                                     constant uint4 &args [[buffer(1)]],
                                     uint2 xy [[thread_position_in_grid]]) {
        float2 p = float2(xy) + 0.5f;
        float4 sum = float4(input.read(xy)) * taps[0].y;
        for (uint i = 1; i < args.z; ++i) {
            float2 delta = float2(args.xy) * taps[i].x;
            sum += (filter_sample(input, p + delta) + filter_sample(input, p - delta)) * taps[i].y;
        }
        output.write(float4(sum), xy);
    }

    kernel void chroma_blur_result(texture2d<float, access::read> input [[texture(0)]],
                                    texture2d<float, access::write> output [[texture(1)]],
                                    texture2d<float, access::sample> blurred [[texture(2)]],
                                    constant float4 &args [[buffer(0)]],
                                    uint2 xy [[thread_position_in_grid]]) {
        float4 low = filter_sample(blurred, (float2(xy) + 0.5f) / args.x);
        if (args.y == 0) {
            output.write(float4(low), xy);
            return;
        }
        float4 original = float4(input.read(xy));
        float3 c = filter_rgb(original);
        float3 detail = low.a > 0 ? c - filter_rgb(low) : float3(0);
        if (args.y == 1) {
            detail = select(float3(0), detail, abs(detail) >= args.w);
            output.write(float4(filter_rgba(c + args.z * detail, original.a)), xy);
        } else {
            output.write(float4(filter_rgba(0.5f + detail, original.a)), xy);
        }
    }

    kernel void chroma_blur_result_float32(texture2d<float, access::read> input [[texture(0)]],
                                            texture2d<float, access::write> output [[texture(1)]],
                                            texture2d<float, access::sample> blurred [[texture(2)]],
                                            constant float4 &args [[buffer(0)]],
                                            uint2 xy [[thread_position_in_grid]]) {
        float4 low = filter_sample32(blurred, (float2(xy) + 0.5f) / args.x);
        if (args.y == 0) {
            output.write(low, xy);
            return;
        }
        float4 original = input.read(xy);
        // Express the detail at the original coverage. Thresholds are in straight color.
        float3 detail = low.a > 0 ? original.rgb - filter_rgb(low) * original.a : float3(0);
        if (args.y == 1) {
            detail = select(float3(0), detail, abs(detail) >= args.w * original.a);
            output.write(float4(original.rgb + args.z * detail, original.a), xy);
        } else {
            output.write(float4(0.5f * original.a + detail, original.a), xy);
        }
    }

    kernel void chroma_gaussian_long_axis(texture2d<float, access::read> input [[texture(0)]],
                                         texture2d<float, access::write> output [[texture(1)]],
                                         device const float2 *weights [[buffer(0)]],
                                         constant uint2 &args [[buffer(1)]],
                                         uint2 xy [[thread_position_in_grid]]) {
        bool vertical = args.y != 0;
        uint position = vertical ? xy.y : xy.x;
        uint last = (vertical ? input.get_height() : input.get_width()) - 1;
        uint2 axis = vertical ? uint2(0, 1) : uint2(1, 0);
        uint left = min(position, args.x), right = min(last - position, args.x);
        float4 sum = float4(input.read(xy)) * weights[0].x;
        for (uint d = 1; d <= left; ++d) sum += float4(input.read(xy - axis * d)) * weights[d].x;
        for (uint d = 1; d <= right; ++d) sum += float4(input.read(xy + axis * d)) * weights[d].x;
        sum += float4(input.read(xy - axis * left)) * (weights[args.x].y - weights[left].y);
        sum += float4(input.read(xy + axis * right)) * (weights[args.x].y - weights[right].y);
        output.write(float4(sum), xy);
    }

    // A sliding window gives large box radii proportional work per run of pixels.
    kernel void chroma_box_axis(texture2d<float, access::read> input [[texture(0)]],
                                texture2d<float, access::write> output [[texture(1)]],
                                constant int4 &args [[buffer(0)]],
                                uint2 xy [[thread_position_in_grid]]) {
        int start = int(xy.x) * 64, last = args.y - 1, r = args.x;
        bool vertical = args.z != 0;
        int2 base = vertical ? int2(xy.y, 0) : int2(0, xy.y);
        int2 axis = vertical ? int2(0, 1) : int2(1, 0);
        int lo = max(start - r, 0), hi = min(start + r, last);
        float4 sum = float4(input.read(uint2(base))) * max(0, r - start);
        sum += float4(input.read(uint2(base + axis * last))) * max(0, start + r - last);
        if (args.w & 1) {
            for (int block = lo; block <= hi; block += 32) {
                float4 partial = 0;
                for (int i = block; i <= min(block + 31, hi); ++i) {
                    partial += input.read(uint2(base + axis * i));
                }
                sum += partial;
            }
        } else {
            for (int i = lo; i <= hi; ++i) sum += float4(input.read(uint2(base + axis * i)));
        }
        float divisor = 1.0f / (2 * r + 1);
        int end = min(start + 64, args.y);
        for (int i = start; i < end; ++i) {
            float4 value = sum * divisor;
            value.a = saturate(value.a);
            if (!(args.w & 2)) value.rgb = clamp(value.rgb, 0.0f, value.a);
            output.write(float4(value), uint2(base + axis * i));
            uint2 add = uint2(base + axis * min(i + r + 1, last));
            uint2 remove = uint2(base + axis * max(i - r, 0));
            sum += float4(input.read(add)) - float4(input.read(remove));
        }
    }

    kernel void chroma_morphology_axis(texture2d<float, access::read> input [[texture(0)]],
                                       texture2d<float, access::write> output [[texture(1)]],
                                       constant int4 &args [[buffer(0)]],
                                       uint2 xy [[thread_position_in_grid]]) {
        bool vertical = args.y != 0, maximum = args.z != 0;
        int position = vertical ? int(xy.y) : int(xy.x);
        int last = vertical ? int(input.get_height()) - 1 : int(input.get_width()) - 1;
        int2 axis = vertical ? int2(0, 1) : int2(1, 0);
        float4 value = input.read(xy);
        for (int d = max(-args.x, -position); d <= min(args.x, last - position); ++d) {
            float4 sample = input.read(uint2(int2(xy) + axis * d));
            value = maximum ? max(value, sample) : min(value, sample);
        }
        output.write(value, xy);
    }

    kernel void chroma_mosaic_cells(texture2d<float, access::read> input [[texture(0)]],
                                     texture2d<float, access::write> cells [[texture(1)]],
                                     constant int4 &args [[buffer(0)]],
                                     uint2 xy [[thread_position_in_grid]]) {
        int2 start = int2(xy) * args.z - args.xy;
        int2 lo = max(start, 0);
        int2 hi = min(start + args.z, int2(input.get_width(), input.get_height()));
        float4 sum = 0;
        if (args.w) {
            for (int stripe = lo.y; stripe < hi.y; stripe += 32) {
                float4 rows = 0;
                for (int y = stripe; y < min(stripe + 32, hi.y); ++y) {
                    float4 row = 0;
                    for (int block = lo.x; block < hi.x; block += 32) {
                        float4 columns = 0;
                        for (int x = block; x < min(block + 32, hi.x); ++x) columns += input.read(uint2(x, y));
                        row += columns;
                    }
                    rows += row;
                }
                sum += rows;
            }
        } else {
            for (int y = lo.y; y < hi.y; ++y) {
                for (int x = lo.x; x < hi.x; ++x) sum += float4(input.read(uint2(x, y)));
            }
        }
        int2 size = hi - lo;
        cells.write(float4(sum / float(size.x * size.y)), xy);
    }

    kernel void chroma_mosaic_expand(texture2d<float, access::read> cells [[texture(0)]],
                                      texture2d<float, access::write> output [[texture(1)]],
                                      constant int4 &args [[buffer(0)]],
                                      uint2 xy [[thread_position_in_grid]]) {
        output.write(cells.read((xy + uint2(args.xy)) / uint(args.z)), xy);
    }

    float4 filter_motion(texture2d<float, access::sample> input, float2 p, float4 args) {
        uint count = clamp(uint(ceil(args.z)) + 1, 2u, 128u);
        float4 total = 0;
        for (uint i = 0; i < count; ++i) {
            float t = (float(i) + 0.5f) / float(count) - 0.5f;
            total += filter_sample(input, p + args.xy * t);
        }
        return total / count;
    }

    float2 filter_radial_location(float2 delta, float4 args, float t) {
        return args.y ? delta * (1 - args.x * t * 0.75f)
                      : filter_rotate(delta, args.x * (t - 0.5f) * effects_pi);
    }

    float2 filter_distortion_location(int operation, float amount, float2 n, float r) {
        if (operation == 12) return filter_rotate(n, -amount * (1 - r) * (1 - r));
        if (operation == 13) return n * powr(r, -0.65f * amount);
        float mapped = amount > 0 ? asin(r) * (2 / effects_pi) : sin(r * effects_pi / 2);
        return n * (mix(r, mapped, abs(amount)) / r);
    }

    float4 filter_radial(texture2d<float, access::sample> input, float2 center, float2 delta, float4 args, bool extended) {
        uint count = uint(ceil(abs(args.x) * 48)) + 8;
        float4 total = 0;
        for (uint i = 0; i < count; ++i) {
            float t = (float(i) + 0.5f) / float(count);
            float2 sample = filter_radial_location(delta, args, t);
            total += extended ? filter_sample32(input, center + sample) : filter_sample(input, center + sample);
        }
        return total / count;
    }

    float4 filter_bilateral(texture2d<float, access::sample> input, int2 p, float4 center, int radius,
                            float threshold, bool hardEdge, bool extended) {
        float3 color = filter_rgb(center);
        float4 total = center;
        float weight = 1;
        // Use all nearby taps for small radii and a bounded grid for large live previews.
        int step = max(1, (radius + 7) / 8);
        int extent = radius / step;
        float inverseSigma = 2.0f / (float(radius) * float(radius));
        for (int y = -extent; y <= extent; ++y) {
            for (int x = -extent; x <= extent; ++x) {
                int2 d = int2(x, y) * step;
                int squaredDistance = d.x * d.x + d.y * d.y;
                if (squaredDistance == 0 || squaredDistance > radius * radius) continue;
                float4 neighbor = filter_read(input, p + d);
                float commonAlpha = min(center.a, neighbor.a);
                float3 diff;
                if (extended) {
                    // Compare at the lower coverage before forming a straight-alpha color.
                    // Both ratios stay in 0...1 for near-transparent HDR samples.
                    diff = commonAlpha > 0 ? abs(neighbor.rgb * (commonAlpha / neighbor.a) -
                                                center.rgb * (commonAlpha / center.a)) : float3(0);
                } else {
                    diff = abs(filter_rgb(neighbor) - color) * commonAlpha;
                }
                float range = max(adj_max(diff), abs(neighbor.a - center.a)) / threshold;
                float tone = hardEdge ? 1 - saturate(range) : exp(-0.5f * range * range);
                float w = exp(-float(squaredDistance) * inverseSigma) * tone;
                total += neighbor * w;
                weight += w;
            }
        }
        return total / weight;
    }

    uint filter_rank_bin(float4 color) {
        return min(uint(saturate(chroma_luma(color.rgb)) * 32), 31u);
    }

    float4 filter_median(texture2d<float, access::sample> input, int2 p, int radius) {
        // Rank premultiplied luminance, so the median cannot import hidden RGB.
        uint counts[32] = {};
        int step = max(1, (radius + 5) / 6), extent = radius / step;
        for (int y = -extent; y <= extent; ++y) {
            for (int x = -extent; x <= extent; ++x) {
                ++counts[filter_rank_bin(filter_read(input, p + int2(x, y) * step))];
            }
        }
        uint side = uint(2 * extent + 1);
        uint remaining = side * side / 2;
        uint bin = 0;
        while (remaining >= counts[bin] && bin < 31) remaining -= counts[bin++];
        // Refine the selected bin to half-float precision by ranking its actual luma values.
        float low = float(bin) / 32, high = float(bin + 1) / 32;
        float4 closest = filter_read(input, p);
        for (int iteration = 0; iteration < 7; ++iteration) {
            float mid = 0.5f * (low + high);
            uint below = 0;
            float nearestBelow = -1, nearestAbove = 2;
            float4 bestBelow = closest, bestAbove = closest;
            for (int y = -extent; y <= extent; ++y) {
                for (int x = -extent; x <= extent; ++x) {
                    float4 sample = filter_read(input, p + int2(x, y) * step);
                    if (filter_rank_bin(sample) != bin) continue;
                    float value = chroma_luma(sample.rgb);
                    if (value <= mid) {
                        ++below;
                        if (value > nearestBelow) { nearestBelow = value; bestBelow = sample; }
                    } else if (value < nearestAbove) { nearestAbove = value; bestAbove = sample; }
                }
            }
            if (below > remaining) { high = mid; closest = bestBelow; }
            else { low = mid; closest = bestAbove; }
        }
        return closest;
    }

    float4 filter_median_float32(texture2d<float, access::sample> input, int2 p, int radius) {
        // Sort by associated luma across the complete Float32 range. The original tap
        // index breaks ties in row-major order and lets us return its original components.
        uint2 keys[169];
        int step = max(1, (radius + 5) / 6), extent = radius / step;
        int side = 2 * extent + 1;
        int count = side * side;
        for (int i = 0; i < count; ++i) {
            float4 sample = filter_read(input, p + int2(i % side - extent, i / side - extent) * step);
            float luma = chroma_luma(sample.rgb);
            uint bits = luma == 0 ? 0u : as_type<uint>(luma);
            keys[i] = uint2(bits ^ ((bits & 0x80000000u) ? 0xffffffffu : 0x80000000u), uint(i));
        }
        int middle = count / 2;
        int lo = 0, hi = count - 1;
        while (lo < hi) {
            uint2 pivot = keys[(lo + hi) / 2];
            int left = lo, right = hi;
            while (left <= right) {
                while (keys[left].x < pivot.x || (keys[left].x == pivot.x && keys[left].y < pivot.y)) ++left;
                while (keys[right].x > pivot.x || (keys[right].x == pivot.x && keys[right].y > pivot.y)) --right;
                if (left <= right) {
                    uint2 temp = keys[left];
                    keys[left++] = keys[right];
                    keys[right--] = temp;
                }
            }
            if (middle <= right) hi = right;
            else if (middle >= left) lo = left;
            else break;
        }
        int tap = int(keys[middle].y);
        return filter_read(input, p + int2(tap % side - extent, tap / side - extent) * step);
    }

    float filter_noise_value(uint2 p, uint seed, bool gaussian) {
        float u = chroma_effect_random(p, seed);
        if (!gaussian) return 2 * u - 1;
        float v = chroma_effect_random(p, seed ^ 0x68bc21eb);
        return sqrt(-2 * log(max(u, 1.0f / 16777216))) * cos(2 * effects_pi * v) / 3;
    }

    float filter_frequency_noise(float2 p, uint seed) {
        int2 i = int2(floor(p));
        float2 t = fract(p);
        t = t * t * (3 - 2 * t);
        float tl = chroma_effect_random(uint2(i), seed);
        float tr = chroma_effect_random(uint2(i + int2(1, 0)), seed);
        float bl = chroma_effect_random(uint2(i + int2(0, 1)), seed);
        float br = chroma_effect_random(uint2(i + 1), seed);
        return mix(mix(tl, tr, t.x), mix(bl, br, t.x), t.y);
    }

    float filter_clouds(float2 p, uint seed) {
        float weight = 0.5f, value = 0;
        for (uint i = 0; i < 6; ++i) {
            value += filter_frequency_noise(p, seed + 0x9e3779b9 * i) * weight;
            p *= 2.0f;
            weight *= 0.5f;
        }
        return value / (1 - weight * 2);
    }

    float filter_screen(texture2d<float, access::sample> input, float2 local, float2 origin,
                        float radius, float angle, uint channel, bool boundedTone) {
        float size = radius * 2;
        float2 point = filter_rotate(local + origin, angle);
        float2 cell = (floor(point / size) + 0.5f) * size;
        float4 center = filter_sample(input, filter_rotate(cell, -angle) - origin);
        float tone = filter_rgb(center)[channel];
        float ink = (1 - (boundedTone ? saturate(tone) : tone)) * center.a;
        float r = radius * sqrt(ink);
        float dotMask = 1 - smoothstep(max(0.0f, r - 0.5f), r + 0.5f, length(point - cell));
        // Fade in subpixel dots and cover the whole cell at full ink.
        return 1 - mix(dotMask * min(1.0f, r * 2), 1.0f, smoothstep(0.7f, 1.0f, ink));
    }

    float filter_edge(texture2d<float, access::sample> input, int2 p, float3 center, bool boundedTone) {
        float gx = 0, gy = 0;
        for (int y = -1; y <= 1; ++y) {
            for (int x = -1; x <= 1; ++x) {
                float4 neighbor = filter_read(input, p + int2(x, y));
                if (boundedTone) neighbor.rgb = clamp(neighbor.rgb, 0.0f, neighbor.a);
                float tone = chroma_luma(filter_neighbor(neighbor, center));
                gx += x * (y == 0 ? 2 : 1) * tone;
                gy += y * (x == 0 ? 2 : 1) * tone;
            }
        }
        return 1 - saturate(length(float2(gx, gy)) * 0.5f);
    }

    float4 filter_oil(texture2d<float, access::sample> input, int2 p, int radius, float cleanliness, bool boundedTone) {
        float minimum = 1e6f;
        float4 best = filter_read(input, p);
        float4 average = 0;
        for (int sy = -1; sy <= 1; sy += 2) {
            for (int sx = -1; sx <= 1; sx += 2) {
                float4 sum = 0;
                float mean = 0, squared = 0;
                for (int y = 0; y <= radius; ++y) {
                    for (int x = 0; x <= radius; ++x) {
                        float4 pixel = filter_read(input, p + int2(sx * x, sy * y));
                        if (boundedTone) pixel.rgb = clamp(pixel.rgb, 0.0f, pixel.a);
                        float tone = chroma_luma(pixel.rgb);
                        sum += pixel;
                        mean += tone;
                        squared += tone * tone;
                    }
                }
                float count = float((radius + 1) * (radius + 1));
                float variance = squared / count - (mean / count) * (mean / count);
                sum /= count;
                if (variance < minimum) { minimum = variance; best = sum; }
                average += sum * 0.25f;
            }
        }
        return mix(best, average, cleanliness * 0.65f);
    }

    int2 filter_wrap(int2 pixel, int2 size) {
        return (pixel % size + size) % size;
    }

    template <bool precise, bool extended>
    float4 filter_apply(texture2d<float, access::sample> input, uint2 xy, constant FilterArguments &params,
                        constant float4 *motionOffsets) {
        float4 args = params.values;
        int2 origin = params.geometry.xy;
        int2 doc = int2(xy) + origin;
        int2 canvas = params.geometry.zw;
        float2 p = float2(xy) + 0.5f;
        float4 original = float4(input.read(xy));
        float3 rgb = filter_rgb(original);

        switch (params.options.x) {
        case 0: {
            if (!precise && !extended) return filter_motion(input, p, args);
            uint count = uint(args.w);
            float4 sum = 0;
            for (uint i = 0; i < count; ++i) {
                float4 tap = motionOffsets[i];
                sum += filter_sample_offset(input, int2(xy) + int2(tap.xy), tap.zw);
            }
            return sum / count;
        }
        case 1: {
            float2 center = args.zw * float2(canvas) - float2(origin);
            return filter_radial(input, center, p - center, args, extended);
        }
        case 2: return filter_bilateral(input, int2(xy), original, int(args.x), args.y, true, extended);
        case 3: {
            int2 q = int2(xy);
            float4 average = (filter_read(input, q + int2(-1, 0)) + filter_read(input, q + int2(1, 0)) +
                              filter_read(input, q + int2(0, -1)) + filter_read(input, q + int2(0, 1))) * 0.25f;
            if (extended) {
                float3 detail = original.rgb * average.a - average.rgb * original.a;
                return float4(original.rgb + detail, original.a);
            }
            float3 detail = rgb - filter_neighbor(average, rgb);
            return filter_rgba(rgb + detail, original.a);
        }
        case 4: {
            uint seed = uint(params.options.w);
            bool gaussian = args.y != 0;
            float r = filter_noise_value(uint2(doc), seed, gaussian);
            float3 noise = float3(r);
            if (!args.z) {
                noise.y = filter_noise_value(uint2(doc), seed ^ 0x632be59b, gaussian);
                noise.z = filter_noise_value(uint2(doc), seed ^ 0x94d049bb, gaussian);
            }
            if (extended) return float4(original.rgb + noise * args.x * original.a, original.a);
            return filter_rgba(rgb + noise * args.x, original.a);
        }
        case 5: return extended ? filter_median_float32(input, int2(xy), int(args.x))
                                : filter_median(input, int2(xy), int(args.x));
        case 6: {
            float threshold = mix(0.25f, 0.025f, args.y) * (0.25f + 0.75f * args.x);
            float4 blurred = filter_bilateral(input, int2(xy), original, 4, threshold, false, extended);
            if (extended) return float4(mix(original.rgb, filter_rgb(blurred) * original.a, args.x), original.a);
            return filter_rgba(mix(rgb, filter_rgb(blurred), args.x), original.a);
        }
        case 7: {
            float2 offset = float2(origin);
            float3 screened = float3(filter_screen(input, p, offset, args.x, 108 * effects_pi / 180, 0, extended),
                                     filter_screen(input, p, offset, args.x, 162 * effects_pi / 180, 1, extended),
                                     filter_screen(input, p, offset, args.x, 90 * effects_pi / 180, 2, extended));
            return filter_rgba(screened, original.a);
        }
        case 8: {
            int2 displacement = params.options.yz;
            float4 front = precise ? filter_sample_offset(input, int2(xy) + displacement, args.xy)
                                   : filter_sample(input, p + args.xy);
            float4 back = precise ? filter_sample_offset(input, int2(xy) - displacement, -args.xy)
                                  : filter_sample(input, p - args.xy);
            float3 a = filter_neighbor(front, rgb);
            float3 b = filter_neighbor(back, rgb);
            return filter_rgba(float3(0.5f + chroma_luma(a - b) * args.z), original.a);
        }
        // Screen dots, Sobel edges, Solarize, and Oil Paint use bounded tone.
        case 9: return filter_rgba(float3(filter_edge(input, int2(xy), extended ? saturate(rgb) : rgb, extended)), original.a);
        case 10: return filter_rgba(min(rgb, 1 - rgb), original.a);
        case 11: return filter_oil(input, int2(xy), int(args.x), args.y, extended);
        case 12:
        case 13:
        case 14: {
            float2 halfSize = float2(canvas) * 0.5f;
            float2 center = halfSize - float2(origin);
            float2 n = (p - center) / halfSize;
            float r = length(n);
            if (r >= 1 || r <= 0) return original;
            n = filter_distortion_location(params.options.x, args.x, n, r);
            return extended ? filter_sample32(input, center + n * halfSize) : filter_sample(input, center + n * halfSize);
        }
        case 15: {
            float2 absolute = p + float2(origin);
            float wavelength = args.y * 8;
            float2 delta = sin(absolute.yx * (2 * effects_pi / wavelength)) * (args.x * 3);
            return filter_sample(input, p + delta);
        }
        case 16: {
            float wave = sin((p.x + origin.x) * (2 * effects_pi / args.x)) * args.y;
            return filter_sample(input, p + float2(0, wave));
        }
        case 17: {
            float grain = filter_clouds((p + float2(origin)) / 96.0f, uint(params.options.w));
            return mix(params.background, params.foreground, grain);
        }
        case 18: {
            float2 normalized = ((p + float2(origin)) / float2(canvas) - 0.5f) * 2;
            float distance = length(normalized);
            float end = args.y + max(0.001f, args.z * 0.9f);
            float weight = smoothstep(args.y, end, distance) * args.x;
            if (extended) {
                float3 delta = weight < 0 ? original.rgb : original.a - original.rgb;
                return float4(original.rgb + delta * weight, original.a);
            }
            return filter_rgba(rgb + (weight < 0 ? rgb : (1 - rgb)) * weight, original.a);
        }
        case 19: {
            int2 location = doc - params.options.yz;
            if (params.options.w) {
                if (any(doc < 0) || any(doc >= canvas)) return original;
                location = filter_wrap(location, canvas);
            }
            int2 sample = location - origin;
            if (any(sample < 0) || any(sample >= filter_size(input))) return float4(0);
            return float4(input.read(uint2(sample)));
        }
        default: return original;
        }
    }

    kernel void chroma_filter(texture2d<float, access::sample> input [[texture(0)]],
                               texture2d<float, access::write> output [[texture(1)]],
                               constant FilterArguments &params [[buffer(0)]],
                               uint2 xy [[thread_position_in_grid]]) {
        output.write(float4(filter_apply<false, false>(input, xy, params, nullptr)), xy);
    }

    kernel void chroma_filter_exact16(texture2d<float, access::sample> input [[texture(0)]],
                                     texture2d<float, access::write> output [[texture(1)]],
                                     constant FilterArguments &params [[buffer(0)]],
                                     constant float4 *motionOffsets [[buffer(1)]],
                                     uint2 xy [[thread_position_in_grid]]) {
        output.write(filter_apply<true, false>(input, xy, params, motionOffsets), xy);
    }

    kernel void chroma_filter_float32(texture2d<float, access::sample> input [[texture(0)]],
                                     texture2d<float, access::write> output [[texture(1)]],
                                     constant FilterArguments &params [[buffer(0)]],
                                     constant float4 *motionOffsets [[buffer(1)]],
                                     uint2 xy [[thread_position_in_grid]]) {
        output.write(filter_apply<false, true>(input, xy, params, motionOffsets), xy);
    }

    kernel void chroma_displace_exact16(texture2d<float, access::sample> input [[texture(0)]],
                                       texture2d<float, access::write> output [[texture(1)]],
                                       device const float2 *offsets [[buffer(0)]],
                                       constant uint &rowOffsets [[buffer(1)]],
                                       uint2 xy [[thread_position_in_grid]]) {
        float2 dy = offsets[xy.x];
        float2 dx = rowOffsets ? offsets[rowOffsets + xy.y] : float2(0);
        output.write(filter_sample_offset(input, int2(xy) + int2(dx.x, dy.x), float2(dx.y, dy.y)), xy);
    }

    struct FilterPage {
        uint2 pixel;
        uint slice;
        bool present;
    };

    FilterPage filter_page(int2 pixel, constant uint4 &layout, device const ushort *table) {
        int2 page = pixel >> layout.x;
        uint entry = table[uint(page.y) * layout.y + uint(page.x)];
        uint index = entry ? entry - 1 : 0;
        uint slot = index % layout.w;
        uint edge = 1u << layout.x;
        uint2 atlas = uint2(slot % layout.z, slot / layout.z) * (edge + 1);
        return { atlas + (uint2(pixel) & (edge - 1)), index / layout.w, entry != 0 };
    }

    float4 filter_split_read(texture2d_array<float, access::sample> input, int2 pixel, constant uint4 &layout,
                             device const ushort *table, float4 outside) {
        FilterPage page = filter_page(pixel, layout, table);
        return page.present ? input.read(page.pixel, page.slice) : outside;
    }

    template <bool manual>
    float4 filter_split_sample(texture2d_array<float, access::sample> input, int2 pixel, float2 fraction,
                               int2 size, constant uint4 &layout, device const ushort *table, float4 outside) {
        int2 lo = clamp(pixel, int2(0), size - 1);
        FilterPage page = filter_page(lo, layout, table);
        if (!page.present) return outside;
        float2 f = select(fraction, float2(0), (pixel < 0) | (pixel >= size - 1));
        if (!manual) {
            // Keep Metal's subpixel step independent of the page's position in the atlas.
            // Adding the atlas origin first can round a fraction across a sampler weight boundary.
            float2 weight = floor(f * 256.0f + 0.5f) * (1.0f / 256.0f);
            return input.sample(effects_linear, float2(page.pixel) + (0.5f + weight), page.slice);
        }
        uint2 step = uint2(lo + 1 < size);
        float4 a = mix(input.read(page.pixel, page.slice), input.read(page.pixel + uint2(step.x, 0), page.slice), f.x);
        float4 b = mix(input.read(page.pixel + uint2(0, step.y), page.slice), input.read(page.pixel + step, page.slice), f.x);
        return mix(a, b, f.y);
    }

    template <bool manual, bool exactWords>
    float4 filter_split_apply(texture2d_array<float, access::sample> input, int2 xy,
                              constant FilterArguments &params, constant int4 &region, constant uint4 &layout,
                              device const ushort *table, device const float2 *offsets, uint2 outPixel) {
        int2 size = region.zw;
        int2 origin = params.geometry.xy;
        int2 canvas = params.geometry.zw;
        float2 p = float2(xy) + 0.5f;
        float4 args = params.values;
        float4 outside = params.background;
        int operation = params.options.x;
        if (operation == 19) {
            int2 doc = xy + origin;
            int2 location = doc - params.options.yz;
            if (params.options.w) location = (any(doc < 0) || any(doc >= canvas)) ? doc : filter_wrap(location, canvas);
            int2 sample = location - origin;
            if (any(sample < 0) || any(sample >= size)) return float4(0);
            return filter_split_read(input, sample, layout, table, outside);
        }
        if ((operation == 15 || operation == 16) && params.options.w) {
            float2 dy = offsets[outPixel.x];
            float2 dx = operation == 15 ? offsets[params.options.w + outPixel.y] : float2(0);
            return filter_split_sample<true>(input, xy + int2(dx.x, dy.x), float2(dx.y, dy.y), size, layout, table, outside);
        }
        if (operation == 1) {
            float2 center = args.zw * float2(canvas) - float2(origin);
            float2 delta = p - center;
            uint count = uint(ceil(abs(args.x) * 48)) + 8;
            float4 total = 0;
            for (uint i = 0; i < count; ++i) {
                float t = (float(i) + 0.5f) / float(count);
                float2 tap = center + filter_radial_location(delta, args, t);
                float2 q = clamp(tap - 0.5f, float2(-1), float2(size));
                total += filter_split_sample<manual>(input, int2(floor(q)), fract(q), size, layout, table, outside);
            }
            return total / count;
        }
        float2 location;
        if (operation == 15) {
            float2 absolute = p + float2(origin);
            float wavelength = args.y * 8;
            float2 delta = sin(absolute.yx * (2 * effects_pi / wavelength)) * (args.x * 3);
            location = p + delta;
        } else if (operation == 16) {
            float wave = sin((p.x + origin.x) * (2 * effects_pi / args.x)) * args.y;
            location = p + float2(0, wave);
        } else {
            float2 halfSize = float2(canvas) * 0.5f;
            float2 center = halfSize - float2(origin);
            float2 delta = p - center;
            if (exactWords && operation == 14) {
                float2 n = precise::divide(delta, halfSize);
                float r = precise::sqrt(dot(n, n));
                if (r >= 1 || r <= 0) return filter_split_read(input, xy, layout, table, outside);
                float mapped = args.x > 0 ? precise::asin(r) * (2 / effects_pi) : precise::sin(r * effects_pi / 2);
                // Apply the change from the original pixel so adding a large origin does not round the tap fraction.
                float2 shift = delta * precise::divide((mapped - r) * abs(args.x), r);
                return filter_split_sample<true>(input, xy + int2(floor(shift)), fract(shift), size, layout, table, outside);
            }
            float2 n = delta / halfSize;
            float r = length(n);
            if (r >= 1 || r <= 0) return filter_split_read(input, xy, layout, table, outside);
            n = filter_distortion_location(operation, args.x, n, r);
            location = center + n * halfSize;
        }
        float2 q = clamp(location - 0.5f, float2(-1), float2(size));
        return filter_split_sample<manual>(input, int2(floor(q)), fract(q), size, layout, table, outside);
    }

    kernel void chroma_filter_split(texture2d_array<float, access::sample> input [[texture(0)]],
                                     texture2d<float, access::write> output [[texture(1)]],
                                     constant FilterArguments &params [[buffer(0)]],
                                     constant int4 &region [[buffer(1)]],
                                     constant uint4 &layout [[buffer(2)]],
                                     device const ushort *table [[buffer(3)]],
                                     device const float2 *offsets [[buffer(4)]],
                                     uint2 xy [[thread_position_in_grid]]) {
        output.write(filter_split_apply<false, false>(input, int2(xy) + region.xy, params, region, layout, table, offsets, xy), xy);
    }

    kernel void chroma_filter_split_float32(texture2d_array<float, access::sample> input [[texture(0)]],
                                     texture2d<float, access::write> output [[texture(1)]],
                                     constant FilterArguments &params [[buffer(0)]],
                                     constant int4 &region [[buffer(1)]],
                                     constant uint4 &layout [[buffer(2)]],
                                     device const ushort *table [[buffer(3)]],
                                     device const float2 *offsets [[buffer(4)]],
                                     uint2 xy [[thread_position_in_grid]]) {
        output.write(filter_split_apply<true, false>(input, int2(xy) + region.xy, params, region, layout, table, offsets, xy), xy);
    }

    kernel void chroma_filter_split_exact16(texture2d_array<float, access::sample> input [[texture(0)]],
                                     texture2d<float, access::write> output [[texture(1)]],
                                     constant FilterArguments &params [[buffer(0)]],
                                     constant int4 &region [[buffer(1)]],
                                     constant uint4 &layout [[buffer(2)]],
                                     device const ushort *table [[buffer(3)]],
                                     device const float2 *offsets [[buffer(4)]],
                                     uint2 xy [[thread_position_in_grid]]) {
        output.write(filter_split_apply<true, true>(input, int2(xy) + region.xy, params, region, layout, table, offsets, xy), xy);
    }

    kernel void chroma_histogram(texture2d<float, access::read> input [[texture(0)]],
                                  device atomic_uint *bins [[buffer(0)]],
                                  uint tid [[thread_index_in_threadgroup]],
                                  uint3 group [[threadgroup_position_in_grid]]) {
        threadgroup atomic_uint local[1024];
        for (uint i = tid; i < 1024; i += 256) atomic_store_explicit(&local[i], 0, memory_order_relaxed);
        threadgroup_barrier(mem_flags::mem_threadgroup);
        uint width = input.get_width();
        uint count = width * input.get_height();
        uint start = group.x * 4096 + tid;
        for (uint i = start; i < min(start + 4096, count); i += 256) {
            float4 pixel = float4(input.read(uint2(i % width, i / width)));
            if (pixel.a <= 0) continue;
            float3 rgb = filter_rgb(pixel);
            uint4 code = uint4(saturate(float4(rgb, chroma_luma(rgb))) * 255.0f + 0.5f);
            atomic_fetch_add_explicit(&local[code.x], 1, memory_order_relaxed);
            atomic_fetch_add_explicit(&local[256 + code.y], 1, memory_order_relaxed);
            atomic_fetch_add_explicit(&local[512 + code.z], 1, memory_order_relaxed);
            atomic_fetch_add_explicit(&local[768 + code.w], 1, memory_order_relaxed);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        for (uint i = tid; i < 1024; i += 256) {
            uint total = atomic_load_explicit(&local[i], memory_order_relaxed);
            if (total) atomic_fetch_add_explicit(&bins[i], total, memory_order_relaxed);
        }
    }
    """
}
