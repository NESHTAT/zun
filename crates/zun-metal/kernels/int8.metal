#include <metal_stdlib>
using namespace metal;

inline float int4_row(device const uchar *codes, device const float *input,
                      device const ushort *scales, device const uchar *zeros,
                      uint row, uint width, uint stride, uint lane)
{
    float sum = 0;
    for (uint g = 0; g < width / 64; ++g) {
        const uint k = g * stride + row;
        const uint col = 64 * g + 2 * lane;
        const uint b = codes[(size_t(row) * width + col) / 2];
        const float z = float((zeros[k / 2] >> (4 * (row & 1))) & 15);
        const float2 w = float2(b & 15, b >> 4) - z;
        sum = fma(as_type<float>(uint(scales[k]) << 16), dot(w, float2(input[col], input[col+1])), sum);
    }
    return simd_sum(sum);
}

// Same dispatch as int8_gemv, one packed column pair per lane per group.
kernel void int4_gemv(
    device const uchar *codes [[buffer(0)]],
    device const float *input [[buffer(1)]],
    device float *output [[buffer(2)]],
    constant uint &width [[buffer(3)]],
    constant uint &rows [[buffer(4)]],
    device const ushort *scales [[buffer(5)]],
    device const uchar *zeros [[buffer(6)]],
    constant uint &stride [[buffer(7)]],
    uint tid [[thread_position_in_grid]],
    uint lane [[thread_index_in_simdgroup]])
{
    const uint row = tid / 32;
    if (row >= rows) return;
    const float value = int4_row(codes, input, scales, zeros, row, width, stride, lane);
    if (!lane) output[row] = value;
}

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

kernel void hadamard128_input(
    device const float *input [[buffer(0)]],
    device const int *signs [[buffer(1)]],
    device float *output [[buffer(2)]],
    uint block [[threadgroup_position_in_grid]],
    uint lane [[thread_index_in_simdgroup]])
{
    const uint base = block * 128 + lane;
    float4 v;
    for (uint j = 0; j < 4; ++j) {
        const uint col = base + j * 32;
        v[j] = walsh32(input[col] * float(signs[col]), lane);
    }
    const float2 a = v.xy + v.zw, b = v.xy - v.zw;
    const float4 y = float4(a.x + a.y, a.x - a.y, b.x + b.y, b.x - b.y) * 0.5f;
    for (uint j = 0; j < 4; ++j) output[base + 32 * j] = y[j];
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

// Two independent reductions share the same packed row and BF16 scale.
kernel void int8_gemv_pair(
    device const uchar *codes [[buffer(0)]],
    device const float *x [[buffer(1)]],
    device float *y [[buffer(2)]],
    constant uint &width [[buffer(3)]],
    constant uint &stride [[buffer(4)]],
    device const ushort *scales [[buffer(5)]],
    device const float *other [[buffer(6)]],
    device float *result [[buffer(7)]],
    uint tid [[thread_position_in_grid]],
    uint lane [[thread_index_in_simdgroup]])
{
    // The host dispatches exact multiples of four rows, including split K/V.
    const size_t row = tid / 32;
    const size_t base = row * width;
    float left = 0, right = 0;
    for (size_t g = 0; g < width / 64; ++g) {
        const size_t col = g * 64 + lane;
        const float scale = as_type<float>(uint(scales[g * stride + row]) << 16);
        const float a = float(codes[base + col]) - 128.0f;
        const float b = float(codes[base + col + 32]) - 128.0f;
        left = fma(scale, fma(a, x[col], b * x[col + 32]), left);
        right = fma(scale, fma(a, other[col], b * other[col + 32]), right);
    }
    const float l = simd_sum(left), r = simd_sum(right);
    if (!lane) { y[row] = l; result[row] = r; }
}
