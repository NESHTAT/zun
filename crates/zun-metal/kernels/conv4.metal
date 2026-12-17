#include <metal_stdlib>
using namespace metal;

// Each thread owns one channel of a three-row ring. Read the oldest
// sample before replacing it. Dispatch exactly one thread per channel.
kernel void conv4_step(
    device const float *input [[buffer(0)]],
    device const float *weights [[buffer(1)]],
    device float *output [[buffer(2)]],
    device float *history [[buffer(3)]],
    constant uint &position [[buffer(4)]],
    device const float *taps [[buffer(5)]],
    constant uint &dynamicFilter [[buffer(6)]],
    uint c [[thread_position_in_grid]],
    uint width [[threads_per_grid]])
{
    const uint slot = position % 3;
    float sum = 0;
    for (uint age = 0; age <= min(position, 3u); ++age) {
        const uint tap = 3 - age;
        const float delta = dynamicFilter ? taps[(c / 128) * 4 + tap] : 0.0f;
        const float x = age ? history[((slot + 3 - age) % 3) * width + c] : input[c];
        sum = fma(x, weights[c * 4 + tap] + delta, sum);
    }
    history[slot * width + c] = input[c];
    output[c] = sum;
}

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
