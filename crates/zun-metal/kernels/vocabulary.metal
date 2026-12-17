#include <metal_stdlib>
using namespace metal;

// Logical token IDs index the permutation, not the packed weight matrices.
kernel void inkling_logits(
    device const float *high [[buffer(0)]],
    device const float *low [[buffer(1)]],
    device const uint *positions [[buffer(2)]],
    device float *scores [[buffer(3)]],
    uint id [[thread_position_in_grid]])
{
    if (id >= 200058) return;
    const uint r = positions[id];
    const float x = r < 9984 ? high[r] : (r < 200058 ? low[r - 9984] : -INFINITY);
    scores[id] = 30.0f * tanh(x / 30.0f);
}

// One group of eight SIMD groups. Equal scores prefer the smaller token ID.
kernel void inkling_greedy(
    device const float *scores [[buffer(0)]],
    device uint *token [[buffer(1)]],
    uint tid [[thread_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]],
    uint group [[simdgroup_index_in_threadgroup]])
{
    threadgroup uint winners[8];
    uint best = tid;
    for (uint i = tid + 256; i < 200058; i += 256)
        if (scores[i] > scores[best]) best = i;
    const float peak = simd_max(scores[best]);
    const uint winner = simd_min(scores[best] == peak ? best : 200058u);
    if (lane == 0) winners[group] = winner;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (group == 0) {
        const uint id = winners[lane % 8];
        const float value = id < 200058 ? scores[id] : -INFINITY;
        const float top = simd_max(value);
        const uint selected = simd_min(value == top ? id : 200058u);
        if (lane == 0) token[0] = selected;
    }
}
