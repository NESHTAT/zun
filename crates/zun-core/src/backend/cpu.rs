use super::{GemvError, NormError};

mod nvfp4;
pub use nvfp4::{Nvfp4Error, nvfp4_gemv};
mod attention;
pub use attention::{Attention, AttentionError, RelativeBias};
mod int4;
mod int8;
mod q4k;
pub use int4::{Int4Error, int4_gemv};
pub use int8::{Int8Error, hadamard32, hadamard128, int8_gemv, inverse_hadamard32, inverse_hadamard128};
pub use q4k::{Q4KError, q4k_block, q4k_gemv};
mod conv;
pub use conv::{ConvError, conv4, conv4_dynamic};
mod router;
pub use router::{Route, RouterError, route_inkling};

pub(crate) fn finite_half(bits: u16) -> Option<f32> {
    let exponent = u32::from((bits >> 10) & 31);
    let fraction = u32::from(bits & 1023);
    let magnitude = match exponent {
        31 => return None,
        0 => fraction as f32 / 16_777_216.,
        e => f32::from_bits(((e + 112) << 23) | (fraction << 13)),
    };
    Some(if bits & 0x8000 == 0 { magnitude } else { -magnitude })
}

/// Compute `output = matrix * vector` for a contiguous row-major matrix.
/// The vector length defines the column count; the output length defines the rows.
pub fn gemv(matrix: &[f32], vector: &[f32], output: &mut [f32]) -> Result<(), GemvError> {
    if vector.is_empty() {
        return Err(GemvError::EmptyVector);
    }
    if output.len().checked_mul(vector.len()) != Some(matrix.len()) {
        return Err(GemvError::ShapeMismatch);
    }
    for (row, y) in matrix.chunks_exact(vector.len()).zip(output) {
        *y = row
            .iter()
            .zip(vector)
            .map(|(&a, &x)| f64::from(a) * f64::from(x))
            .sum::<f64>() as f32;
    }
    Ok(())
}

/// Normalize each row independently, optionally multiplying by a shared vector.
/// Accumulate in f64 so that this can serve as an oracle for lower-precision kernels.
pub fn rms_norm(
    input: &[f32],
    width: usize,
    scale: Option<&[f32]>,
    epsilon: f32,
    output: &mut [f32],
) -> Result<(), NormError> {
    if width == 0 {
        return Err(NormError::InvalidWidth);
    }
    if !epsilon.is_finite() || epsilon <= 0.0 {
        return Err(NormError::InvalidEpsilon);
    }
    if !input.len().is_multiple_of(width)
        || input.len() != output.len()
        || scale.is_some_and(|s| s.len() != width)
    {
        return Err(NormError::ShapeMismatch);
    }
    for (row, dst) in input.chunks_exact(width).zip(output.chunks_exact_mut(width)) {
        let sum: f64 = row.iter().map(|&x| f64::from(x).powi(2)).sum();
        let inv = (sum / width as f64 + f64::from(epsilon)).sqrt().recip();
        for (i, (&x, y)) in row.iter().zip(dst).enumerate() {
            *y = (f64::from(x) * inv * scale.map_or(1.0, |s| f64::from(s[i]))) as f32;
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn gemv_uses_rows_and_accumulates_before_rounding() {
        let mut y = [f32::NAN; 2];
        let matrix = [2., -3., 1., 1e8, -1., -1e8];
        gemv(&matrix, &[1., -2., 1.], &mut y).unwrap();
        assert_eq!(y, [9., 2.]);
        assert_eq!(gemv(&matrix, &[], &mut y), Err(GemvError::EmptyVector));
        assert_eq!(
            gemv(&matrix[..5], &[1.; 3], &mut y),
            Err(GemvError::ShapeMismatch)
        );
        assert_eq!(gemv(&matrix, &[1.; 2], &mut y), Err(GemvError::ShapeMismatch));
        assert_eq!(y, [9., 2.]);
    }

    #[test]
    fn independent_rows_with_and_without_scale() {
        // Row denominators with epsilon=1: 1, 3, 3.
        let x = [0., 0., 4., 0., -4., 0.];
        let mut y = [f32::NAN; 6];
        rms_norm(&x, 2, None, 1., &mut y).unwrap();
        assert_eq!(y, [0., 0., 4. / 3., 0., -4. / 3., 0.]);
        rms_norm(&[0., 0., 4., 0., 0., -4.], 2, Some(&[3., -1.5]), 1., &mut y).unwrap();
        assert_eq!(y, [0., 0., 4., 0., 0., 2.]);
    }

    #[test]
    fn invalid_arguments_leave_output_untouched() {
        let mut y = [42.; 3];
        for eps in [0., -1., f32::INFINITY, f32::NAN] {
            assert_eq!(
                rms_norm(&[1.; 3], 3, None, eps, &mut y),
                Err(NormError::InvalidEpsilon)
            );
        }
        assert_eq!(rms_norm(&[], 0, None, 1., &mut y), Err(NormError::InvalidWidth));
        for (len, width, scale) in [(3, 2, None), (2, 2, None), (3, 3, Some(&[1.][..]))] {
            assert_eq!(
                rms_norm(&[0.; 3][..len], width, scale, 1., &mut y),
                Err(NormError::ShapeMismatch)
            );
        }
        assert_eq!(y, [42.; 3]);
    }
}
