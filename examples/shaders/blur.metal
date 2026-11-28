#include <metal_stdlib>
using namespace metal;

struct VSIn {
    float3 pos [[attribute(0)]];
    float2 uv [[attribute(1)]];
};

struct VSOut {
    float4 pos [[position]];
    float2 uv;
};

vertex VSOut blur_vs(VSIn in [[stage_in]], constant float4x4 &mvp [[buffer(1)]]) {
    VSOut o;
    o.pos = mvp * float4(in.pos, 1.0);
    o.uv = in.uv;
    return o;
}

fragment float4 blur_fs(VSOut in [[stage_in]],
                        texture2d<float> tex [[texture(0)]],
                        sampler s [[sampler(0)]]) {
    const float2 t = float2(1.0 / 64.0, 1.0 / 64.0);
    float2 uv = in.uv;
    float4 c = tex.sample(s, uv) * 0.227027;
    c += (tex.sample(s, uv + float2(t.x, 0.0)) + tex.sample(s, uv - float2(t.x, 0.0))) * 0.1945946;
    c += (tex.sample(s, uv + float2(0.0, t.y)) + tex.sample(s, uv - float2(0.0, t.y))) * 0.1216216;
    c += (tex.sample(s, uv + t) + tex.sample(s, uv - t)) * 0.054054;
    c += (tex.sample(s, uv + float2(t.x, -t.y)) + tex.sample(s, uv + float2(-t.x, t.y))) * 0.016216;
    return c;
}