#include <metal_stdlib>
using namespace metal;

// First layer, first token: both output convolutions have zero history.
// One SIMD group reads the two sources. Their softmax reduces to a sigmoid.
kernel void inkling_first_read(
    device const float *original [[buffer(0)]],
    device const float *attention [[buffer(1)]],
    device const float *filter [[buffer(2)]],
    device const float *query [[buffer(3)]],
    device float *running [[buffer(4)]],
    device float *mixed [[buffer(5)]],
    uint lane [[thread_index_in_simdgroup]])
{
    float2 energy = 0, dots = 0;
    for (uint i = lane; i < 2304; i += 32) {
        const float2 pair(original[i], attention[i] * filter[4 * i + 3]);
        running[i] = pair.y;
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
    device const float *mixture [[buffer(1)]],
    device const float *filter [[buffer(2)]],
    device float *updated [[buffer(3)]],
    uint i [[thread_position_in_grid]])
{
    if (i < 2304) updated[i] = fma(mixture[i], filter[4 * i + 3], running[i]);
}
