#include <metal_stdlib>
using namespace metal;

// MLX affine matrices: unsigned codes, signed BF16 scale and bias per row/group.
// One SIMD group per output row and up to four adjacent positions.
inline float q4_bfloat(ushort word) {
    return as_type<float>(uint(word) << 16);
}

template <uint bits>
inline float4 q4_unpack(device const uchar *codes, uint col) {
    if (bits == 4) {
        const uint a = codes[col / 2], b = codes[col / 2 + 1];
        return float4(a & 15, a >> 4, b & 15, b >> 4);
    }
    if (bits == 6) {
        const uint i = col / 4 * 3;
        const uint word = uint(codes[i]) | (uint(codes[i + 1]) << 8) | (uint(codes[i + 2]) << 16);
        return float4(word & 63, (word >> 6) & 63, (word >> 12) & 63, word >> 18);
    }
    return float4(codes[col], codes[col+1], codes[col+2], codes[col+3]);
}

template <uint bits>
inline void q4_affine_row(device const uchar *codes, device const ushort *scales,
                          device const ushort *biases, device const float4 *input,
                          device float *output, uint4 shape, uint2 tid, uint lane) {
    const uint width = shape.x, rows = shape.y, group = shape.z;
    const uint row = tid.x / 32, first = tid.y * 4;
    if (row >= rows || first >= shape.w) return;
    const uint count = min(4u, shape.w - first);
    const uint base = row * (width / group);
    device const uchar *row_codes = codes + size_t(row) * (width * bits / 8);
    float sums[4] = {0, 0, 0, 0};
    for (uint col = 4 * lane; col < width; col += 128) {
        const uint p = base + col / group;
        const float4 w = fma(q4_unpack<bits>(row_codes, col),
                             float4(q4_bfloat(scales[p])), float4(q4_bfloat(biases[p])));
        for (uint t = 0; t < count; ++t) {
            sums[t] += dot(w, input[(first + t) * (width / 4) + col / 4]);
        }
    }
    for (uint t = 0; t < count; ++t) {
        const float value = simd_sum(sums[t]);
        if (lane == 0) output[(first + t) * rows + row] = value;
    }
}

#define Q4_AFFINE(NAME, BITS) \
kernel void NAME(device const uchar *codes [[buffer(0)]], \
                 device const ushort *scales [[buffer(1)]], \
                 device const ushort *biases [[buffer(2)]], \
                 device const float4 *input [[buffer(3)]], \
                 device float *output [[buffer(4)]], \
                 constant uint4 &shape [[buffer(5)]], \
                 uint2 tid [[thread_position_in_grid]], \
                 uint lane [[thread_index_in_simdgroup]]) { \
    q4_affine_row<BITS>(codes, scales, biases, input, output, shape, tid, lane); \
}

Q4_AFFINE(qwen4_affine4, 4)
Q4_AFFINE(qwen4_affine6, 6)
Q4_AFFINE(qwen4_affine8, 8)
#undef Q4_AFFINE
