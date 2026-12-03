extension ShaderSources {
    static let canvas = """
    inline bool chroma_selected(texture2d<half, access::read> mask, int2 p) {
        return all(p >= 0) && p.x < int(mask.get_width()) && p.y < int(mask.get_height())
            && mask.read(uint2(p)).r >= 0.5h;
    }

    kernel void chroma_selection_edges(texture2d<half, access::read> mask [[texture(0)]],
                                      texture2d<half, access::write> edges [[texture(1)]],
                                      uint2 tid [[thread_position_in_grid]]) {
        const int2 p = int2(tid);
        // Channels mark the left, right, top and bottom pixel edges at 50% coverage.
        half4 edge(0.0);
        if (chroma_selected(mask, p)) {
            edge = half4(!chroma_selected(mask, p + int2(-1, 0)), !chroma_selected(mask, p + int2(1, 0)),
                         !chroma_selected(mask, p + int2(0, -1)), !chroma_selected(mask, p + int2(0, 1)));
        }
        edges.write(edge, tid);
    }

    """
}
