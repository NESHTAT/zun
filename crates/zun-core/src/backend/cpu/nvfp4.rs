#[derive(Debug, PartialEq, Eq)]
pub enum Nvfp4Error {
    InvalidWidth,
    ShapeMismatch,
    InvalidScale,
}

fn e2m1(n: u8) -> f64 {
    let magnitude = [0., 0.5, 1., 1.5, 2., 3., 4., 6.][usize::from(n & 7)];
    if n & 8 == 0 { magnitude } else { -magnitude }
}

// Nonnegative E4M3FN, including subnormals and exponent 15 (up to 448).
fn scale(code: u8) -> f64 {
    let exponent = i32::from(code >> 3);
    let mantissa = f64::from(code & 7);
    if exponent == 0 {
        mantissa / 512.
    } else {
        (8. + mantissa) * 2f64.powi(exponent - 10)
    }
}

/// One expert projection, low nibble first. Each row has width/16 scale bytes.
/// Accumulate directly from packed weights without allocating a dense matrix.
pub fn nvfp4_gemv(
    packed: &[u8],
    scales: &[u8],
    global: f32,
    vector: &[f32],
    output: &mut [f32],
) -> Result<(), Nvfp4Error> {
    let width = vector.len();
    if width == 0 || !width.is_multiple_of(16) {
        return Err(Nvfp4Error::InvalidWidth);
    }
    if output.len().checked_mul(width / 2) != Some(packed.len())
        || output.len().checked_mul(width / 16) != Some(scales.len())
    {
        return Err(Nvfp4Error::ShapeMismatch);
    }
    if !global.is_finite() || global <= 0. || scales.iter().any(|&s| s >= 127) {
        return Err(Nvfp4Error::InvalidScale);
    }
    // Decode the small scale alphabet once per projection rather than
    // evaluating the same exponent for every pair of packed weights.
    let decoded = std::array::from_fn::<_, 127, _>(|i| scale(i as u8));
    for ((row, factors), y) in packed
        .chunks_exact(width / 2)
        .zip(scales.chunks_exact(width / 16))
        .zip(output)
    {
        let mut sum = 0.;
        for ((group, values), &factor) in row
            .as_chunks::<8>()
            .0
            .iter()
            .zip(vector.as_chunks::<16>().0)
            .zip(factors)
        {
            let multiplier = decoded[usize::from(factor)];
            for (&byte, pair) in group.iter().zip(values.as_chunks::<2>().0) {
                let dot = e2m1(byte) * f64::from(pair[0]) + e2m1(byte >> 4) * f64::from(pair[1]);
                sum += dot * multiplier;
            }
        }
        *y = (sum * f64::from(global)) as f32;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn signed_nibbles_and_scale_boundaries() {
        assert_eq!(
            [0, 1, 7, 8, 56, 120, 126].map(scale),
            [0., 1. / 512., 7. / 512., 1. / 64., 1., 256., 448.]
        );
        let mut packed = [0; 16];
        packed[0] = 0xf1;
        packed[8] = 0x37;
        let mut x = [1.; 32];
        x[1] = 2.;
        let mut y = [0.];
        nvfp4_gemv(&packed, &[56, 64], 0.5, &x, &mut y).unwrap();
        assert_eq!(y, [1.75]); // (0.5 - 12 + 2 * (6 + 1.5)) / 2
    }

    #[test]
    fn malformed_projection_does_not_write_output() {
        use Nvfp4Error::*;
        let mut y = [42.; 2];
        let mut run = |p: &[u8], s: &[u8], g, x: &[f32]| nvfp4_gemv(p, s, g, x, &mut y);
        assert_eq!(run(&[], &[], 1., &[0.; 15]), Err(InvalidWidth));
        assert_eq!(run(&[0; 15], &[0; 2], 1., &[1.; 16]), Err(ShapeMismatch));
        assert_eq!(run(&[0; 16], &[0], 1., &[1.; 16]), Err(ShapeMismatch));
        for code in [127, 128, 255] {
            assert_eq!(run(&[0; 16], &[56, code], 1., &[1.; 16]), Err(InvalidScale));
        }
        for g in [0., -1., f32::NAN, f32::INFINITY] {
            assert_eq!(run(&[0; 16], &[56; 2], g, &[1.; 16]), Err(InvalidScale));
        }
        assert_eq!(y, [42.; 2]);
    }
}
