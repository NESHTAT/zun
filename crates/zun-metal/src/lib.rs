//! Metal sources for the experimental compute backend.

/// One threadgroup per row. Use full SIMD groups, at most min(32, SIMD width) groups.
pub const RMS_NORM: &str = include_str!("../kernels/rms_norm.metal");

/// One SIMD group per output row. Dispatch a whole number of SIMD groups.
pub const GEMV: &str = include_str!("../kernels/gemv.metal");

/// Packed E2M1, one nonnegative E4M3FN scale per 16 columns, one expert per dispatch.
pub const NVFP4_GEMV: &str = include_str!("../kernels/nvfp4_gemv.metal");

/// Single-token grouped-query attention, 128 channels and 32 SIMD lanes.
pub const ATTENTION: &str = include_str!("../kernels/attention.metal");

/// Signed H32 input transform followed by symmetric INT8 GEMV with BF16 scales.
pub const INT8: &str = include_str!("../kernels/int8.metal");

/// Row-local INT8/INT4 decode and inverse H128, compiled with INT8.
pub const EMBEDDING: &str = include_str!("../kernels/embedding.metal");
pub const VOCABULARY: &str = include_str!("../kernels/vocabulary.metal");

/// Four-tap, channel-local causal convolution over a chronological input.
pub const CONV4: &str = include_str!("../kernels/conv4.metal");

/// BF16 top-eight router, compiled together with the signed Walsh transform.
pub const ROUTER: &str = include_str!("../kernels/router.metal");

/// Indexed top-eight projections, activation and mixing. Append after INT8 and NVFP4_GEMV.
pub const EXPERTS: &str = include_str!("../kernels/experts.metal");

/// Two-source residual read and running-block update in layer zero.
pub const RESIDUAL: &str = include_str!("../kernels/residual.metal");
