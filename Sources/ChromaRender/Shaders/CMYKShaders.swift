extension ShaderSources {
    static let cmyk = """
    kernel void clearCMYK(texture2d<float, access::write> ink [[texture(0)]],
                          texture2d<float, access::write> alpha [[texture(1)]], uint2 p [[thread_position_in_grid]]) {
        ink.write(float4(0), p); alpha.write(float4(0), p);
    }
    // A partial edge footprint must exclude padding before quantizing the average to half.
    kernel void normalizeCMYKEdge(texture2d<float, access::write> mip [[texture(0)]],
                                  texture2d<float, access::read> full [[texture(1)]],
                                  constant uint4& valid [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {
        uint factor = valid.z;
        uint2 start = p * factor;
        int2 extent = clamp(int2(valid.xy) - int2(start), int2(0), int2(factor));
        uint count = uint(extent.x * extent.y);
        if (count == 0 || count == factor * factor) return;
        float4 sum = 0;
        for (int y = 0; y < extent.y; ++y)
            for (int x = 0; x < extent.x; ++x) sum += full.read(start + uint2(x,y));
        mip.write(sum / float(count), p);
    }
    struct InkLayerParams {
        int2 src, dst, maskOrigin;
        float opacity, outside;
        uint first, associated, masked, clipped;
    };
    kernel void compositeCMYKNormal(texture2d<float, access::read> ink [[texture(0)]],
                                    texture2d<float, access::read> alpha [[texture(1)]],
                                    texture2d<float, access::read_write> accumulated [[texture(2)]],
                                    texture2d<float, access::read_write> coverage [[texture(3)]],
                                    texture2d<float, access::read> mask [[texture(4)]],
                                    constant InkLayerParams& layer [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {
        uint2 src = uint2(int2(p) + layer.src), dst = uint2(int2(p) + layer.dst);
        float strength = layer.opacity;
        if (layer.masked) {
            int2 m = int2(p) + layer.maskOrigin;
            float weight = all(m >= 0) && all(m < int2(mask.get_width(),mask.get_height())) ? mask.read(uint2(m)).r : layer.outside;
            strength *= weight;
        }
        float sourceAlpha = alpha.read(src).r;
        float a = sourceAlpha * strength;
        float4 backdrop = layer.first ? float4(0) : accumulated.read(dst);
        float t = layer.first ? 0 : coverage.read(dst).r;
        float scale = layer.associated ? strength : a;
        // Clipping mixes plate colors within the base's existing coverage.
        accumulated.write(ink.read(src) * (layer.clipped ? scale*t : scale) + backdrop*(1-a), dst);
        if (!layer.clipped) coverage.write(float4(a + t*(1-a)), dst);
    }
    """
}
