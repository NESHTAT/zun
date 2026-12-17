#include <metal_stdlib>
using namespace metal;

// One SIMD group per output row. Y is router rank, not physical expert.
// Up shares one input; down consumes the activation belonging to this rank.
kernel void inkling_indexed_nvfp4(
    device const uchar *codes [[buffer(0)]],
    device const float *input [[buffer(1)]],
    device float *output [[buffer(2)]],
    constant uint &width [[buffer(3)]],
    device const uint *ids [[buffer(4)]],
    device const uchar *scales [[buffer(5)]],
    device const float *globals [[buffer(6)]],
    uint2 pos [[thread_position_in_grid]], uint lane [[thread_index_in_simdgroup]])
{
    const uint row = pos.x / 32;
    if (pos.y >= 8 || row >= 2304) return;
    const uint expert = ids[pos.y];
    if (expert >= 128) return;
    const uint base = width == 2304 ? 0 : pos.y * width;
    const float value = nvfp4_row(codes, input + base, scales, expert * 2304 + row, width, lane, 32);
    if (!lane) output[pos.y * 2304 + row] = value * globals[expert];
}

kernel void inkling_indexed_int4(
    device const uchar *codes [[buffer(0)]],
    device const float *input [[buffer(1)]],
    device float *output [[buffer(2)]],
    constant uint &width [[buffer(3)]],
    device const uint *ids [[buffer(4)]],
    device const ushort *scales [[buffer(5)]],
    device const uchar *zeros [[buffer(6)]],
    uint2 pos [[thread_position_in_grid]], uint lane [[thread_index_in_simdgroup]])
{
    const uint row = pos.x / 32;
    if (pos.y >= 8 || row >= 2304) return;
    const uint expert = ids[pos.y];
    if (expert >= 128) return;
    const uint base = width == 2304 ? 0 : pos.y * width;
    const uint offset = expert * 2304 * width;
    const float value = int4_row(codes + offset / 2, input + base, scales + offset / 64,
                                 zeros + offset / 128, row, width, 2304, lane);
    if (!lane) output[pos.y * 2304 + row] = value;
}

// Input signs are common to all experts. Output signs follow the selected ID.
kernel void inkling_expert_h32(
    device const float *input [[buffer(0)]],
    device const int *signs [[buffer(1)]],
    device float *output [[buffer(2)]],
    device const uint *ids [[buffer(3)]],
    constant uint &inverse [[buffer(4)]],
    uint2 pos [[thread_position_in_grid]], uint lane [[thread_index_in_simdgroup]],
    uint2 grid [[threads_per_grid]])
{
    if (pos.y >= 8) return;
    const uint expert = inverse ? ids[pos.y] : 0;
    if (expert >= 128) return;
    const uint i = pos.y * grid.x + pos.x;
    const float sign = float(signs[expert * grid.x + pos.x]);
    output[i] = walsh32(input[i] * (inverse ? 1.0f : sign), lane) * (inverse ? sign : 1.0f);
}

// Eight contiguous up/gate rows, sorted by router rank.
kernel void inkling_activate(
    device const float *projected [[buffer(0)]],
    device float *hidden [[buffer(1)]],
    uint i [[thread_position_in_grid]])
{
    if (i >= 8 * 1152) return;
    const uint j = i + (i / 1152) * 1152;
    const float gate = projected[j + 1152];
    const float up = 25.0f * precise::tanh(projected[j] / 25.0f);
    hidden[i] = up * (4.0f * precise::tanh(gate * 0.25f)) / (1.0f + exp(-gate));
}

kernel void inkling_mix(
    device const float *rows [[buffer(0)]],
    device const float *weights [[buffer(1)]],
    device float *output [[buffer(2)]],
    uint i [[thread_position_in_grid]])
{
    if (i >= 2304) return;
    float sum = 0;
    for (uint rank = 0; rank < 8; ++rank)
        sum = fma(rows[rank * 2304 + i], weights[rank], sum);
    output[i] = sum;
}
