#include <metal_stdlib>
using namespace metal;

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
