#include <metal_stdlib>
using namespace metal;

// One SIMD group per head: 24 queries, eight convolved keys, eight convolved values.
kernel void inkling_heads(
    device const float4 *query [[buffer(0)]],
    device const float4 *key [[buffer(1)]],
    device const float4 *value [[buffer(2)]],
    device float4 *prepared [[buffer(3)]],
    uint head [[threadgroup_position_in_grid]],
    uint lane [[thread_index_in_simdgroup]])
{
    const uint i = head * 32 + lane;
    const float4 x = head < 24 ? query[i] : (head < 32 ? key[i - 768] : value[i - 1024]);
    const float energy = simd_sum(dot(x, x));
    const float limit = head < 24 ? 2.0f : sqrt(512.0f);
    const float factor = head < 32 ? min(1.0f, limit / (sqrt(energy) + 1e-6f))
                                   : rsqrt(energy / 128.0f + 1e-6f);
    prepared[i] = x * factor;
}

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
    device const float *relative [[buffer(8)]],
    device const float *profiles [[buffer(9)]],
    constant uint &biased [[buffer(10)]],
    device const float4 *gate [[buffer(11)]],
    constant uint &gated [[buffer(12)]],
    constant uint &fullInkling [[buffer(13)]],
    uint block [[threadgroup_position_in_grid]],
    uint group [[simdgroup_index_in_threadgroup]],
    uint groups [[simdgroups_per_threadgroup]],
    uint lane [[thread_index_in_simdgroup]])
{
    const uint h = block * groups + group;
    if (h >= heads) return;
    const uint kv = h / (heads / layout.x);
    const size_t channel = size_t(h) * 32 + lane;
    // Full history includes the current token. Scale once before the loop.
    const float scale = fullInkling && layout.z > 8192
        ? 1.0f + 0.1f * precise::log(float(layout.z) / 8192.0f) : 1.0f;
    const float4 q = query[channel] * scale;
    float peak = sinks[h];
    float normalizer = 1.0f;
    float4 sum = float4(0);
    // One coefficient per active lane. Clip once for all distances.
    float coefficient = 0;
    if (biased) {
        if (lane < 16) coefficient = relative[size_t(h) * 16 + lane];
        const float length = sqrt(simd_sum(coefficient * coefficient));
        coefficient *= min(1.0f, 8.0f / (length + 1e-6f)) * scale;
    }
    // layout: KV groups, oldest physical slot, live count, capacity.
    uint slot = layout.y;
    for (uint t = 0; t < layout.z; ++t) {
        const size_t index = (size_t(slot) * layout.x + kv) * 32 + lane;
        if (++slot == layout.w) slot = 0;
        float partial = dot(q, keys[index]);
        const uint age = layout.z - 1 - t;
        if (biased && age < 1024 && lane < 16)
            partial = fma(coefficient, profiles[lane * 1024 + age], partial);
        const float score = simd_sum(partial);
        const float next = max(peak, score);
        const float keep = exp(peak - next);
        const float weight = exp(score - next);
        normalizer = normalizer * keep + weight;
        sum = sum * keep + values[index] * weight;
        peak = next;
    }
    float4 result = sum / normalizer;
    if (gated) result /= 1.0f + exp(-gate[channel]);
    output[channel] = result;
}
