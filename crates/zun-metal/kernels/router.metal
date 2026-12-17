// Compile with int8.metal. One 128-thread group, four SIMD groups per token.
kernel void inkling_router(
    device const ushort *matrix [[buffer(0)]],
    device const float *input [[buffer(1)]],
    device float *weights [[buffer(2)]],
    device const float *bias [[buffer(3)]],
    device const int *signs [[buffer(4)]],
    constant uint &rotate [[buffer(5)]],
    device uint *experts [[buffer(6)]],
    uint tid [[thread_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]],
    uint group [[simdgroup_index_in_threadgroup]])
{
    threadgroup float x[2304], probability[128], rank[128];
    for (uint c = tid; c < 2304; c += 128)
        x[c] = rotate ? walsh32(input[c] * float(signs[c]), lane) : input[c];
    threadgroup_barrier(mem_flags::mem_threadgroup);
    for (uint e = group; e < 128; e += 4) {
        float dot = 0;
        for (uint c = lane; c < 2304; c += 32) {
            const float w = as_type<float>(uint(matrix[e * 2304 + c]) << 16);
            dot = fma(w, x[c], dot);
        }
        const float logit = simd_sum(dot);
        if (lane == 0) {
            const float p = 1.0f / (1.0f + exp(-logit));
            probability[e] = p;
            rank[e] = p + bias[e];
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (group != 0) return;
    float selected = 0;
    for (uint slot = 0; slot < 8; ++slot) {
        uint best = lane;
        for (uint e = lane + 32; e < 128; e += 32)
            if (rank[e] > rank[best]) best = e;
        const float peak = simd_max(rank[best]);
        const uint id = simd_min(rank[best] == peak ? best : 128u);
        if (id >= 128) return;
        if (lane == slot) {
            experts[slot] = id;
            selected = probability[id];
            rank[id] = -INFINITY;
        }
        simdgroup_barrier(mem_flags::mem_threadgroup);
    }
    const float denominator = simd_sum(selected) + 1e-6f;
    if (lane < 8) weights[lane] = 8.0f * selected / denominator;
}
