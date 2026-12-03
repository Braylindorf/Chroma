// Shared Metal helpers available to every shader source.
extension ShaderSources {
    static let common = """
    #include <metal_stdlib>
    using namespace metal;

    struct QuadVertexOut {
        float4 position [[position]];
        float2 uv;
    };

    // Full-screen triangle strip: vid 0..3 → corners. uv origin top-left.
    vertex QuadVertexOut chroma_quad_vertex(uint vid [[vertex_id]]) {
        float2 p = float2((vid & 1) ? 1.0 : 0.0, (vid & 2) ? 1.0 : 0.0);
        QuadVertexOut o;
        o.position = float4(p.x * 2.0 - 1.0, 1.0 - p.y * 2.0, 0.0, 1.0);
        o.uv = p;
        return o;
    }

    inline float4 chroma_unpremultiply(float4 c) { return c.a > 0.0 ? float4(c.rgb / c.a, c.a) : float4(0.0); }

    inline ushort4 chroma_encode_words(float4 color) {
        return ushort4(floor(saturate(color) * 65535.0f + 0.5f));
    }
    inline float4 chroma_premultiply(float4 c) { return float4(c.rgb * c.a, c.a); }
    inline float chroma_luma(float3 c) { return dot(c, float3(0.299, 0.587, 0.114)); }
    """
}
