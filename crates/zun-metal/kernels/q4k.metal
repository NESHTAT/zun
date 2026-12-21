#include <metal_stdlib>
using namespace metal;

// GGUF type 12, little endian. Each eight-lane team consumes 32 packed bytes.
struct ZunQ4KBlock {
    half2 factors;
    uchar params[12];
    uchar4 codes[32];
};
static_assert(sizeof(ZunQ4KBlock) == 144, "Q4_K stride");

inline float2 q4k_params(device const ZunQ4KBlock &b, uint g) {
    const uint i = g & 3;
    const uint s = b.params[i], m = b.params[i + 4];
    if (g < 4) return float2(s & 63, m & 63);
    const uint p = b.params[i + 8];
    return float2((p & 15) | ((s >> 6) << 4), (p >> 4) | ((m >> 6) << 4));
}

kernel void zun_q4k(device const ZunQ4KBlock *weights [[buffer(0)]],
                    device const float4 *input [[buffer(1)]],
                    device float *output [[buffer(2)]],
                    constant uint4 &shape [[buffer(3)]],
                    uint2 tid [[thread_position_in_grid]],
                    uint lane [[thread_index_in_simdgroup]]) {
    const uint blocks = shape.x, rows = shape.y, positions = shape.z;
    const uint row = tid.x / 32, first = tid.y * 4;
    if (row >= rows || first >= positions) return;
    const uint count = min(4u, positions - first);
    const uint group = (lane / 8) * 2;
    const uint col = group * 8 + (lane & 7);
    float sums[4] = {0, 0, 0, 0};
    for (uint j = 0; j < blocks; ++j) {
        device const ZunQ4KBlock &b = weights[row * blocks + j];
        const float2 factors = float2(b.factors);
        const float2 lo = factors * q4k_params(b, group);
        const float2 hi = factors * q4k_params(b, group + 1);
        const uint4 q = uint4(b.codes[lane]);
        const float4 a = float4(q & 15u) * lo.x - lo.y;
        const float4 c = float4(q >> 4u) * hi.x - hi.y;
        for (uint t = 0; t < count; ++t) {
            const uint at = ((first + t) * blocks + j) * 64 + col;
            sums[t] += dot(a, input[at]) + dot(c, input[at + 8]);
        }
    }
    for (uint t = 0; t < count; ++t) {
        const float value = simd_sum(sums[t]);
        if (lane == 0) output[(first + t) * rows + row] = value;
    }
}
