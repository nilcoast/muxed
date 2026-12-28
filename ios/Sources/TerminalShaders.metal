#include <metal_stdlib>
using namespace metal;

struct Uniforms {
    float2 viewportPx;
    float2 cellPx;
    float2 scrollOffsetPx;
    float scale;
    float invAtlasSize;
};

struct BgInstance {
    float2 cellPos; // (col, row)
    float2 span;    // (width_cells, height_cells)
    uint colorRgba; // 0xRRGGBBAA
    uint _pad;
};

struct GlyphInstance {
    float2 cellPos; // (col, row)
    float2 span;    // (width_cells, 1)
    ushort4 uvPx;   // (x0, y0, x1, y1) in atlas texels
    uint fgRgba;    // 0xRRGGBBAA
    uint _pad;
};

struct BgOut {
    float4 position [[position]];
    float4 color;
};

struct GlyphOut {
    float4 position [[position]];
    float2 uv;
    float4 color;
};

constant float2 kQuad[6] = {
    float2(0.0, 0.0), float2(1.0, 0.0), float2(0.0, 1.0),
    float2(1.0, 0.0), float2(1.0, 1.0), float2(0.0, 1.0)
};

inline float4 unpackRgba(uint c) {
    return float4(
        float((c >> 24) & 0xFFu),
        float((c >> 16) & 0xFFu),
        float((c >> 8) & 0xFFu),
        float(c & 0xFFu)
    ) * (1.0 / 255.0);
}

vertex BgOut bgVertex(
    uint vid [[vertex_id]],
    uint iid [[instance_id]],
    constant Uniforms &u [[buffer(0)]],
    const device BgInstance *instances [[buffer(1)]]
) {
    BgInstance inst = instances[iid];
    float2 corner = kQuad[vid];
    float2 px = ((inst.cellPos + corner * inst.span) * u.cellPx) * u.scale + u.scrollOffsetPx;
    float2 ndc = float2(
        (px.x / u.viewportPx.x) * 2.0 - 1.0,
        1.0 - (px.y / u.viewportPx.y) * 2.0
    );
    BgOut out;
    out.position = float4(ndc, 0.0, 1.0);
    out.color = unpackRgba(inst.colorRgba);
    return out;
}

fragment float4 bgFragment(BgOut in [[stage_in]]) {
    return in.color;
}

vertex GlyphOut glyphVertex(
    uint vid [[vertex_id]],
    uint iid [[instance_id]],
    constant Uniforms &u [[buffer(0)]],
    const device GlyphInstance *instances [[buffer(1)]]
) {
    GlyphInstance inst = instances[iid];
    float2 corner = kQuad[vid];
    float2 px = ((inst.cellPos + corner * inst.span) * u.cellPx) * u.scale + u.scrollOffsetPx;
    float2 ndc = float2(
        (px.x / u.viewportPx.x) * 2.0 - 1.0,
        1.0 - (px.y / u.viewportPx.y) * 2.0
    );
    float4 uvRect = float4(inst.uvPx) * u.invAtlasSize;
    GlyphOut out;
    out.position = float4(ndc, 0.0, 1.0);
    out.uv = mix(uvRect.xy, uvRect.zw, corner);
    out.color = unpackRgba(inst.fgRgba);
    return out;
}

fragment float4 glyphFragment(
    GlyphOut in [[stage_in]],
    texture2d<float> atlas [[texture(0)]],
    sampler samp [[sampler(0)]]
) {
    float alpha = atlas.sample(samp, in.uv).r;
    return float4(in.color.rgb, in.color.a * alpha);
}
