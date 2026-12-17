#include <metal_stdlib>
using namespace metal;

kernel void conv4(
    device const float *input [[buffer(0)]],
    device const float *weights [[buffer(1)]],
    device float *output [[buffer(2)]],
    constant uint &width [[buffer(3)]],
    constant uint &count [[buffer(4)]],
    uint i [[thread_position_in_grid]])
{
    if (i >= count) return;
    const size_t base = size_t(i % width) * 4;
    float sum = 0;
    for (uint age = 0; age < 4 && age <= i / width; ++age) {
        sum = fma(input[i - age * width], weights[base + 3 - age], sum);
    }
    output[i] = sum;
}
