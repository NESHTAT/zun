#include <metal_stdlib>
using namespace metal;

// One 256-thread group. Reduce both A rows once, then add B(Ax) in
// the original output basis after inverse rotation, before convolution.
kernel void inkling_lora2(device const float *ab [[buffer(0)]],
                          device const float *x [[buffer(1)]],
                          device float *y [[buffer(2)]],
                          constant float &scale [[buffer(3)]],
                          uint tid [[thread_index_in_threadgroup]],
                          uint lane [[thread_index_in_simdgroup]],
                          uint group [[simdgroup_index_in_threadgroup]]) {
    threadgroup float2 partial[8];
    float2 sum = 0;
    for (uint j = tid; j < 3072; j += 256)
        sum = fma(float2(ab[j], ab[3072+j]), float2(x[j]), sum);
    sum = simd_sum(sum);
    if (!lane) partial[group] = sum;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    float2 z = 0;
    for (uint i = 0; i < 8; ++i) z += partial[i];
    for (uint i = tid; i < 2304; i += 256) {
        uint k = 6144 + 2*i;
        y[i] += scale * dot(float2(ab[k], ab[k+1]), z);
    }
}
