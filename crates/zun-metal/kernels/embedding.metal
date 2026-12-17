#include <metal_stdlib>
using namespace metal;

// Each SIMD group decodes one H128 block from a single mapped row.
// Four 32-point transforms followed by a register-only four-way butterfly.
kernel void inkling_embedding(
    device const uchar *codes [[buffer(0)]],
    device const ushort *scales [[buffer(1)]],
    device const uchar *zeros [[buffer(2)]],
    device const int *signs [[buffer(3)]],
    device float *output [[buffer(4)]],
    constant uint &mode [[buffer(5)]],
    uint block [[threadgroup_position_in_grid]],
    uint lane [[thread_index_in_simdgroup]])
{
    const uint base = 128 * block + lane;
    float4 v;
    for (uint j = 0; j < 4; ++j) {
        const uint col = base + 32 * j;
        const uint group = col / 64;
        const float scale = as_type<float>(uint(scales[group]) << 16);
        const uint code = mode ? (codes[col/2] >> (4 * (col & 1))) & 15 : codes[col];
        const uint z = mode ? (zeros[mode - 1 + group/2] >> (4 * (group & 1))) & 15 : 128;
        v[j] = walsh32((float(code) - float(z)) * scale, lane);
    }
    const float2 a = v.xy + v.zw;
    const float2 b = v.xy - v.zw;
    const float4 y = float4(a.x + a.y, a.x - a.y, b.x + b.y, b.x - b.y) * 0.5f;
    for (uint j = 0; j < 4; ++j) {
        const uint col = base + 32 * j;
        output[col] = y[j] * float(signs[col]);
    }
}
