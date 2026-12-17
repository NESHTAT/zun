//! Metal sources for the experimental compute backend.

/// One threadgroup per row. Use full SIMD groups, at most min(32, SIMD width) groups.
pub const RMS_NORM: &str = include_str!("../kernels/rms_norm.metal");
