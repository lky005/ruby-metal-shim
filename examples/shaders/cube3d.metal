#include <metal_stdlib>
using namespace metal;

struct VSIn {
    float3 pos [[attribute(0)]];
    float2 uv [[attribute(1)]];
    float4 color [[attribute(2)]];
};

struct VSOutUV {
    float4 pos [[position]];
    float2 uv;
};

vertex VSOutUV tex_vs(VSIn in [[stage_in]], constant float4x4 &mvp [[buffer(1)]]) {
    VSOutUV o;
    o.pos = mvp * float4(in.pos, 1.0);
    o.uv = in.uv;
    return o;
}

fragment float4 tex_fs(VSOutUV in [[stage_in]],
                       texture2d<float> tex [[texture(0)]],
                       sampler s [[sampler(0)]]) {
    return tex.sample(s, in.uv);
}

struct VSOutC {
    float4 pos [[position]];
    float4 color;
};

vertex VSOutC solid_vs(VSIn in [[stage_in]], constant float4x4 &mvp [[buffer(1)]]) {
    VSOutC o;
    o.pos = mvp * float4(in.pos, 1.0);
    o.color = in.color;
    return o;
}

fragment float4 solid_fs(VSOutC in [[stage_in]]) {
    return in.color;
}