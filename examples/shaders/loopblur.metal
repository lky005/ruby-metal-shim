#include <metal_stdlib>
using namespace metal;

// M1c loop-path gate: the blur radius depends on sampled data, so Clang cannot
// unroll the loop. Translated AIR must come out as structured SPIR-V
// (OpLoopMerge + OpPhi) or spirv-val rejects it.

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
    float4 center = tex.sample(s, in.uv);
    // data-dependent trip count: white areas blur wide, black areas stay sharp
    uint r = (uint)(center.r * 6.0);
    float4 acc = center;
    float wsum = 1.0;
    for (uint i = 1; i <= r; ++i) {
        acc += tex.sample(s, in.uv + float2(t.x * float(i), 0.0));
        acc += tex.sample(s, in.uv - float2(t.x * float(i), 0.0));
        wsum += 2.0;
    }
    return acc / wsum;
}