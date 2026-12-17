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

// Keep completed blocks in their own buffers, including the original embedding.
// One SIMD group handles up to five sources without copying them into a stack.
kernel void inkling_block_read(
    device const float *a [[buffer(0)]],
    device const float *b [[buffer(1)]],
    device const float *c [[buffer(2)]],
    device const float *d [[buffer(3)]],
    device const float *e [[buffer(4)]],
    device const float *query [[buffer(5)]],
    device float *out [[buffer(6)]],
    constant uint &count [[buffer(7)]],
    uint lane [[thread_index_in_simdgroup]])
{
    const device float *sources[5] = {a, b, c, d, e};
    float inv[5], score[5];
    float peak = -INFINITY;
    for (uint s = 0; s < count; ++s) {
        float2 partial = 0;
        for (uint i = lane; i < 2304; i += 32) {
            const float x = sources[s][i];
            partial = fma(float2(x), float2(x, query[i]), partial);
        }
        const float2 pair = simd_sum(partial);
        inv[s] = rsqrt(pair.x / 2304.0f + 1e-6f);
        score[s] = pair.y * inv[s];
        peak = max(peak, score[s]);
    }
    float total = 0;
    for (uint s = 0; s < count; ++s) {
        const float w = exp(score[s] - peak);
        total += w;
        score[s] = w * inv[s];
    }
    for (uint i = lane; i < 2304; i += 32) {
        float sum = 0;
        for (uint s = 0; s < count; ++s)
            sum = fma(score[s], sources[s][i], sum);
        out[i] = sum / total;
    }
}

kernel void inkling_first_write(
    device const float *running [[buffer(0)]],
    device const float *update [[buffer(1)]],
    device float *updated [[buffer(2)]],
    uint i [[thread_position_in_grid]])
{
    if (i < 2304) updated[i] = running[i] + update[i];
}
