#include <metal_stdlib>
using namespace metal;

kernel void conv4(
    device const float *input [[buffer(0)]],
    device const float *weights [[buffer(1)]],
    device float *output [[buffer(2)]],
    constant uint &width [[buffer(3)]],
    constant uint &count [[buffer(4)]],
    device const float *taps [[buffer(5)]],
    constant uint &dynamicFilter [[buffer(6)]],
    uint i [[thread_position_in_grid]])
{
    if (i >= count) return;
    const size_t base = size_t(i % width) * 4;
    float sum = 0;
    for (uint age = 0; age < 4 && age <= i / width; ++age) {
        const uint tap = 3 - age;
        const float delta = dynamicFilter ? taps[(i >> 7) * 4 + tap] : 0.0f;
        sum = fma(input[i - age * width], weights[base + tap] + delta, sum);
    }
    output[i] = sum;
}
