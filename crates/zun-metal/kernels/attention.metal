#include <metal_stdlib>
using namespace metal;

// Each SIMD group owns one query head. A lane retains four output channels.
// Update the softmax normalization online; never store the attention matrix.
kernel void attention(
    device const float4 *query [[buffer(0)]],
    device const float4 *keys [[buffer(1)]],
    device float4 *output [[buffer(2)]],
    constant uint &heads [[buffer(4)]],
    device const float4 *values [[buffer(5)]],
    device const float *sinks [[buffer(6)]],
    constant uint4 &layout [[buffer(7)]],
    uint block [[threadgroup_position_in_grid]],
    uint group [[simdgroup_index_in_threadgroup]],
    uint groups [[simdgroups_per_threadgroup]],
    uint lane [[thread_index_in_simdgroup]])
{
    const uint h = block * groups + group;
    if (h >= heads) return;
    const uint kv = h / (heads / layout.x);
    const size_t channel = size_t(h) * 32 + lane;
    const float4 q = query[channel];
    float peak = sinks[h];
    float normalizer = 1.0f;
    float4 sum = float4(0);
    // layout: KV groups, oldest physical slot, live count, capacity.
    uint slot = layout.y;
    for (uint t = 0; t < layout.z; ++t) {
        const size_t index = (size_t(slot) * layout.x + kv) * 32 + lane;
        if (++slot == layout.w) slot = 0;
        const float score = simd_sum(dot(q, keys[index]));
        const float next = max(peak, score);
        const float keep = exp(peak - next);
        const float weight = exp(score - next);
        normalizer = normalizer * keep + weight;
        sum = sum * keep + values[index] * weight;
        peak = next;
    }
    output[channel] = sum / normalizer;
}
