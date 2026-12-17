#include <metal_stdlib>
using namespace metal;

// Contiguous FP32 rows, FP32 accumulation. Inputs must have a finite FP32 sum of squares.
kernel void rms_norm(
    device const float *input [[buffer(0)]],
    device const float *scale [[buffer(1)]],
    device float *output [[buffer(2)]],
    constant uint &width [[buffer(3)]],
    constant float &epsilon [[buffer(4)]],
    constant uint &scaled [[buffer(5)]],
    uint row [[threadgroup_position_in_grid]],
    uint tid [[thread_index_in_threadgroup]],
    uint threads [[threads_per_threadgroup]],
    uint lane [[thread_index_in_simdgroup]],
    uint group [[simdgroup_index_in_threadgroup]],
    uint groups [[simdgroups_per_threadgroup]])
{
    threadgroup float partial[32];
    const size_t base = size_t(row) * width;
    float sum = 0.0f;
    for (size_t i = tid; i < width; i += threads) {
        const float x = input[base + i];
        sum = fma(x, x, sum);
    }
    const float subtotal = simd_sum(sum);
    if (lane == 0) partial[group] = subtotal;
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (group == 0) {
        const float total = simd_sum(lane < groups ? partial[lane] : 0.0f);
        if (lane == 0) partial[0] = rsqrt(total / float(width) + epsilon);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    const float inv = partial[0];
    for (size_t i = tid; i < width; i += threads) {
        const float normalized = input[base + i] * inv;
        output[base + i] = scaled ? normalized * scale[i] : normalized;
    }
}
