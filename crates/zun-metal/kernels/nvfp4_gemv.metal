#include <metal_stdlib>
using namespace metal;

constant float fp4[16] = {0, 0.5, 1, 1.5, 2, 3, 4, 6, -0.0, -0.5, -1, -1.5, -2, -3, -4, -6};

inline float nvfp4_row(device const uchar *packed, device const float *vector,
                       device const uchar *scales, size_t row, uint width, uint lane, uint lanes)
{
    const size_t stride = width / 16;
    float sum = 0;
    for (size_t g = lane; g < stride; g += lanes) {
        const size_t index = row * stride + g;
        const uint s = scales[index];
        // Rebias normal E4M3FN to FP32, keeping the finite top exponent.
        const float scale = s < 8 ? float(s) / 512.0f : as_type<float>((s + 960u) << 20);
        float dot = 0;
        for (uint j = 0; j < 8; ++j) {
            const uint byte = packed[index * 8 + j];
            const size_t col = g * 16 + 2 * j;
            dot = fma(fp4[byte & 15], vector[col], dot);
            dot = fma(fp4[byte >> 4], vector[col + 1], dot);
        }
        sum = fma(dot, scale, sum);
    }
    return simd_sum(sum);
}

kernel void nvfp4_gemv(
    device const uchar *packed [[buffer(0)]],
    device const float *vector [[buffer(1)]],
    device float *output [[buffer(2)]],
    constant uint &width [[buffer(3)]],
    constant uint &rows [[buffer(4)]],
    device const uchar *scales [[buffer(5)]],
    constant float &global_scale [[buffer(6)]],
    uint block [[threadgroup_position_in_grid]],
    uint group [[simdgroup_index_in_threadgroup]],
    uint groups [[simdgroups_per_threadgroup]],
    uint lane [[thread_index_in_simdgroup]],
    uint lanes [[threads_per_simdgroup]])
{
    const size_t row = size_t(block) * groups + group;
    if (row >= rows) return;
    const float result = nvfp4_row(packed, vector, scales, row, width, lane, lanes);
    if (lane == 0) output[row] = result * global_scale;
}
