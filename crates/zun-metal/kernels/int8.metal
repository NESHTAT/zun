#include <metal_stdlib>
using namespace metal;

inline float walsh32(float v, uint lane) {
    for (ushort bit = 1; bit < 32; bit <<= 1) {
        const float other = simd_shuffle_xor(v, bit);
        v = (lane & bit) ? other - v : v + other;
    }
    return v * rsqrt(32.0f);
}

// Dispatch exactly one 32-lane SIMD group per input block.
kernel void hadamard32(
    device const float *input [[buffer(0)]],
    device const int *signs [[buffer(1)]],
    device float *output [[buffer(2)]],
    constant uint &inverse [[buffer(3)]],
    uint index [[thread_position_in_grid]],
    uint lane [[thread_index_in_simdgroup]])
{
    const float sign = float(signs[index]);
    const float v = input[index] * (inverse ? 1.0f : sign);
    output[index] = walsh32(v, lane) * (inverse ? sign : 1.0f);
}

kernel void int8_gemv(
    device const uchar *codes [[buffer(0)]],
    device const float *input [[buffer(1)]],
    device float *output [[buffer(2)]],
    constant uint &width [[buffer(3)]],
    constant uint &rows [[buffer(4)]],
    device const ushort *scales [[buffer(5)]],
    uint block [[threadgroup_position_in_grid]],
    uint group [[simdgroup_index_in_threadgroup]],
    uint groups [[simdgroups_per_threadgroup]],
    uint lane [[thread_index_in_simdgroup]])
{
    const size_t row = size_t(block) * groups + group;
    if (row >= rows) return;
    const size_t base = row * width;
    float sum = 0;
    for (size_t g = 0; g < width / 64; ++g) {
        const size_t col = g * 64 + lane;
        const float scale = as_type<float>(uint(scales[g * rows + row]) << 16);
        const float a = float(codes[base + col]) - 128.0f;
        const float b = float(codes[base + col + 32]) - 128.0f;
        sum = fma(scale, fma(a, input[col], b * input[col + 32]), sum);
    }
    const float dot = simd_sum(sum);
    if (lane == 0) output[row] = dot;
}
