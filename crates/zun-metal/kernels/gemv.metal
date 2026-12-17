#include <metal_stdlib>
using namespace metal;

kernel void gemv(
    device const float *matrix [[buffer(0)]],
    device const float *vector [[buffer(1)]],
    device float *output [[buffer(2)]],
    constant uint &width [[buffer(3)]],
    constant uint &rows [[buffer(4)]],
    uint block [[threadgroup_position_in_grid]],
    uint group [[simdgroup_index_in_threadgroup]],
    uint groups [[simdgroups_per_threadgroup]],
    uint lane [[thread_index_in_simdgroup]],
    uint lanes [[threads_per_simdgroup]])
{
    const size_t row = size_t(block) * groups + group;
    if (row >= rows) return;
    const size_t base = row * width;
    float sum = 0.0f;
    for (size_t col = lane; col < width; col += lanes) {
        sum = fma(matrix[base + col], vector[col], sum);
    }
    const float dot = simd_sum(sum);
    if (lane == 0) output[row] = dot;
}
