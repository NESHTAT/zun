#include <metal_stdlib>
using namespace metal;

inline float delta_sigmoid(float x) {
    return 1.0f / (1.0f + exp(-x));
}

// 8192 independent channels, oldest history row first.
kernel void qwen4_delta_conv(
    device const float *input [[buffer(0)]],
    device const float4 *filter [[buffer(1)]],
    device float *history [[buffer(2)]],
    device float *features [[buffer(3)]],
    uint c [[thread_position_in_grid]])
{
    const float4 x(history[c], history[8192+c], history[16384+c], input[c]);
    const float y = dot(x, filter[c]);
    history[c] = x.y;
    history[8192+c] = x.z;
    history[16384+c] = x.w;
    features[c] = y * delta_sigmoid(y);
}

// One SIMD group per value channel. Its 32 lanes own a full 128-key row.
kernel void qwen4_delta_update(
    device const float4 *features [[buffer(0)]],
    device const float *input [[buffer(1)]],
    device const float *rates [[buffer(2)]],
    device const float *bias [[buffer(3)]],
    device float4 *state [[buffer(4)]],
    device float *readout [[buffer(5)]],
    uint tid [[thread_position_in_grid]],
    uint lane [[thread_index_in_simdgroup]])
{
    const uint row = tid / 32;
    const uint head = row / 128;
    const uint offset = (head / 2) * 32 + lane;
    float4 q = features[offset];
    float4 k = features[512 + offset];
    q *= rsqrt(128.0f * (simd_sum(dot(q,q)) + 1e-6f));
    k *= rsqrt(simd_sum(dot(k,k)) + 1e-6f);
    const float time = input[12320 + head] + bias[head];
    // log(softplus(t)); avoid losing the small term in 1 + exp(t).
    const float e = exp(-abs(time));
    const float log_step = time < -6.0f
        ? time + e * (-0.5f + e * (5.0f / 24.0f))
        : log(max(time, 0.0f) + log(1.0f + e));
    const float keep = exp(-exp(rates[head] + log_step));
    const float4 prior = state[tid] * keep;
    const float prediction = simd_sum(dot(prior, k));
    const float value = features[1024 + row / 4][row % 4];
    const float correction = delta_sigmoid(input[12288 + head]) * (value - prediction);
    const float4 updated = fma(k, float4(correction), prior);
    state[tid] = updated;
    const float y = simd_sum(dot(updated, q));
    if (lane == 0) readout[row] = y;
}

// One SIMD group per head, four adjacent channels per lane.
kernel void qwen4_delta_gate(
    device const float4 *readout [[buffer(0)]],
    device const float *input [[buffer(1)]],
    device const float4 *scale [[buffer(2)]],
    device float4 *output [[buffer(3)]],
    uint tid [[thread_position_in_grid]],
    uint lane [[thread_index_in_simdgroup]])
{
    const float4 v = readout[tid];
    const float inv = rsqrt(simd_sum(dot(v, v)) / 128.0f + 1e-6f);
    float4 gate;
    for (uint j = 0; j < 4; ++j) gate[j] = delta_sigmoid(input[8192 + tid * 4 + j]);
    output[tid] = v * inv * scale[lane] * gate;
}
