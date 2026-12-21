// Append after qwen4_affine.metal. Banks are in router rank order, then
// projection order [up, gate, down]. Each matrix stores codes, scales, biases.
template <uint bits, uint width>
inline float4 q4_expert_weights(device const uchar *matrix, uint row, uint col) {
    constexpr uint elements = 2048 * 512;
    constexpr uint group = bits == 4 ? 64 : 128;
    device const ushort *scales = reinterpret_cast<device const ushort *>(matrix + elements * bits / 8);
    device const ushort *biases = scales + elements / group;
    const uint i = row * width + col;
    return fma(q4_unpack<bits>(matrix, i), float4(q4_bfloat(scales[i / group])),
               float4(q4_bfloat(biases[i / group])));
}

template <uint bits>
inline float q4_expert_up(device const uchar *bank, device const float4 *input,
                          uint row, uint lane) {
    constexpr uint stride = bits == 4 ? 589824 : 1081344;
    float up = 0, gate = 0;
    for (uint col = 4 * lane; col < 2048; col += 128) {
        const float4 x = input[col / 4];
        up += dot(x, q4_expert_weights<bits, 2048>(bank, row, col));
        gate += dot(x, q4_expert_weights<bits, 2048>(bank + stride, row, col));
    }
    up = simd_sum(up);
    gate = simd_sum(gate);
    return up * gate / (1.0f + exp(-gate));
}

kernel void qwen4_moe_activate(
    device const uchar *routed [[buffer(0)]], device const uchar *shared_bank [[buffer(1)]],
    device const float4 *input [[buffer(2)]], device float *hidden [[buffer(3)]],
    uint2 tid [[thread_position_in_grid]], uint lane [[thread_index_in_simdgroup]]) {
    const uint row = tid.x / 32, rank = tid.y;
    const float value = rank == 8
        ? q4_expert_up<8>(shared_bank, input, row, lane)
        : q4_expert_up<4>(routed + rank * 1769472, input, row, lane);
    if (lane == 0) hidden[rank * 512 + row] = value;
}

template <uint bits>
inline float q4_expert_down(device const uchar *bank, device const float4 *hidden,
                            uint row, uint lane) {
    constexpr uint stride = bits == 4 ? 589824 : 1081344;
    float sum = 0;
    for (uint col = 4 * lane; col < 512; col += 128) {
        sum += dot(hidden[col / 4], q4_expert_weights<bits, 512>(bank + 2 * stride, row, col));
    }
    return simd_sum(sum);
}

kernel void qwen4_moe_down(
    device const uchar *routed [[buffer(0)]], device const uchar *shared_bank [[buffer(1)]],
    device const float4 *hidden [[buffer(2)]], device float *rows [[buffer(3)]],
    uint2 tid [[thread_position_in_grid]], uint lane [[thread_index_in_simdgroup]]) {
    const uint row = tid.x / 32, rank = tid.y;
    device const float4 *x = hidden + rank * 128;
    const float value = rank == 8
        ? q4_expert_down<8>(shared_bank, x, row, lane)
        : q4_expert_down<4>(routed + rank * 1769472, x, row, lane);
    if (lane == 0) rows[rank * 2048 + row] = value;
}

kernel void qwen4_moe_mix(
    device const float *rows [[buffer(0)]], constant float *gains [[buffer(1)]],
    device float *result [[buffer(2)]], uint col [[thread_position_in_grid]]) {
    float sum = rows[8 * 2048 + col] * gains[8];
    for (uint rank = 0; rank < 8; ++rank) {
        sum = fma(rows[rank * 2048 + col], gains[rank], sum);
    }
    result[col] = sum;
}
