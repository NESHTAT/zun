#include <metal_stdlib>
using namespace metal;

// Two normalized rows project into a shared 64-element gate state.
kernel void inkling_gate_rank(
    device const float *x [[buffer(0)]], device const float *m [[buffer(1)]],
    device const ushort *wx [[buffer(2)]], device const ushort *wm [[buffer(3)]],
    device float *rank [[buffer(4)]],
    uint row [[threadgroup_position_in_grid]], uint lane [[thread_index_in_simdgroup]])
{
    float2 sum = 0;
    for (uint i = lane; i < 2304; i += 32) {
        const uint j = row * 2304 + i;
        const float2 w = as_type<float2>(uint2(wx[j], wm[j]) << 16);
        sum = fma(w, float2(x[i], m[i]), sum);
    }
    const float2 dot = simd_sum(sum);
    if (lane == 0) rank[row] = dot.x + dot.y;
}

// Apply the coefficients to the original reads, not their RMS-normalized copies.
kernel void inkling_gate_blend(
    device const float *x [[buffer(0)]], device const float *m [[buffer(1)]],
    device const float *rank [[buffer(2)]], device const float *fg [[buffer(3)]],
    device float *out [[buffer(4)]],
    uint row [[threadgroup_position_in_grid]], uint lane [[thread_index_in_simdgroup]])
{
    float2 sum = 0;
    for (uint i = lane; i < 64; i += 32) {
        const uint j = row * 64 + i;
        sum = fma(float2(fg[j], fg[j + 2304 * 64]), float2(rank[i]), sum);
    }
    const float2 c = precise::tanh(simd_sum(sum));
    if (lane == 0) out[row] = fma(1.0f - c.x, x[row], c.y * m[row]);
}

// One SIMD group reads the two sources. Their softmax reduces to a sigmoid.
kernel void inkling_first_read(
    device const float *original [[buffer(0)]],
    device const float *running [[buffer(1)]],
    device const float *query [[buffer(2)]],
    device float *mixed [[buffer(3)]],
    uint lane [[thread_index_in_simdgroup]])
{
    float2 energy = 0, dots = 0;
    for (uint i = lane; i < 2304; i += 32) {
        const float2 pair(original[i], running[i]);
        energy = fma(pair, pair, energy);
        dots = fma(pair, float2(query[i]), dots);
    }
    const float2 inv = rsqrt(simd_sum(energy) / 2304.0f + 1e-6f);
    const float2 scores = simd_sum(dots) * inv;
    const float w = 1.0f / (1.0f + exp(scores.y - scores.x));
    const float2 coeff = float2(w, 1.0f - w) * inv;
    for (uint i = lane; i < 2304; i += 32)
        mixed[i] = dot(coeff, float2(original[i], running[i]));
}

kernel void inkling_first_write(
    device const float *running [[buffer(0)]],
    device const float *update [[buffer(1)]],
    device float *updated [[buffer(2)]],
    uint i [[thread_position_in_grid]])
{
    if (i < 2304) updated[i] = running[i] + update[i];
}
