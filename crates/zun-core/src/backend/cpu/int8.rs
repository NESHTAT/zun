#[derive(Debug, PartialEq, Eq)]
pub enum Int8Error {
    InvalidWidth,
    ShapeMismatch,
    InvalidSign,
    InvalidScale,
}

/// Orthonormal H32 D transform. Evaluate the Walsh matrix directly so the
/// reference does not share the SIMD butterfly implementation.
pub fn hadamard32(input: &[f32], signs: &[i32], out: &mut [f32]) -> Result<(), Int8Error> {
    transform::<32>(input, signs, out, false)
}

pub fn hadamard128(input: &[f32], signs: &[i32], out: &mut [f32]) -> Result<(), Int8Error> {
    transform::<128>(input, signs, out, false)
}

/// Undo the signed input basis: D H32, with signs applied after the sum.
pub fn inverse_hadamard32(input: &[f32], signs: &[i32], out: &mut [f32]) -> Result<(), Int8Error> {
    transform::<32>(input, signs, out, true)
}

pub fn inverse_hadamard128(input: &[f32], signs: &[i32], out: &mut [f32]) -> Result<(), Int8Error> {
    transform::<128>(input, signs, out, true)
}

fn transform<const N: usize>(
    input: &[f32],
    signs: &[i32],
    out: &mut [f32],
    inverse: bool,
) -> Result<(), Int8Error> {
    if input.is_empty() || !input.len().is_multiple_of(N) {
        return Err(Int8Error::InvalidWidth);
    }
    if input.len() != signs.len() || input.len() != out.len() {
        return Err(Int8Error::ShapeMismatch);
    }
    if signs.iter().any(|&s| !matches!(s, -1 | 1)) {
        return Err(Int8Error::InvalidSign);
    }
    for ((x, d), y) in input
        .as_chunks::<N>()
        .0
        .iter()
        .zip(signs.as_chunks::<N>().0)
        .zip(out.as_chunks_mut::<N>().0)
    {
        for (i, dst) in y.iter_mut().enumerate() {
            let mut sum = 0.;
            for j in 0..N {
                let v = f64::from(x[j]) * f64::from(if inverse { 1 } else { d[j] });
                sum += if (i & j).count_ones() % 2 == 0 { v } else { -v };
            }
            *dst = (sum * f64::from(if inverse { d[i] } else { 1 }) / (N as f64).sqrt()) as f32;
        }
    }
    Ok(())
}

/// Symmetric INT8 codes stored as offset binary. BF16 scale bits are laid
/// out [input group, output row], unlike the row-major [output, input] codes.
pub fn int8_gemv(codes: &[u8], scales: &[u16], x: &[f32], out: &mut [f32]) -> Result<(), Int8Error> {
    let rows = out.len();
    if x.is_empty() || !x.len().is_multiple_of(64) {
        return Err(Int8Error::InvalidWidth);
    }
    if rows == 0 || rows.checked_mul(x.len()) != Some(codes.len()) || scales.len() != codes.len() / 64 {
        return Err(Int8Error::ShapeMismatch);
    }
    let scale = |bits: u16| f32::from_bits(u32::from(bits) << 16);
    if scales.iter().any(|&s| !scale(s).is_finite() || scale(s) <= 0.) {
        return Err(Int8Error::InvalidScale);
    }
    for (r, (row, dst)) in codes.chunks_exact(x.len()).zip(out).enumerate() {
        let mut sum = 0.;
        for (g, (weights, values)) in row
            .as_chunks::<64>()
            .0
            .iter()
            .zip(x.as_chunks::<64>().0)
            .enumerate()
        {
            let dot = weights
                .iter()
                .zip(values)
                .map(|(&w, &v)| (f64::from(w) - 128.) * f64::from(v))
                .sum::<f64>();
            sum += dot * f64::from(scale(scales[g * rows + r]));
        }
        *dst = sum as f32;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn signed_basis_and_block_boundaries() {
        let mut x = [0.; 64];
        x[1] = 1.;
        x[32] = 2.;
        let mut signs = [1; 64];
        signs[1] = -1;
        let mut y = [0.; 64];
        hadamard32(&x, &signs, &mut y).unwrap();
        let a = 1. / 32_f32.sqrt();
        for i in 0..32 {
            assert_eq!(y[i], if i % 2 == 0 { -a } else { a });
            assert_eq!(y[i + 32], 2. * a);
        }
        let mut restored = [0.; 64];
        inverse_hadamard32(&y, &signs, &mut restored).unwrap();
        assert_eq!(restored, x);
        signs[63] = 0;
        assert_eq!(hadamard32(&x, &signs, &mut y), Err(Int8Error::InvalidSign));
    }

    #[test]
    fn offset_binary_endpoints_and_group_major_scales() {
        let mut weights = [128; 256];
        weights[0] = 0;
        weights[64] = 255;
        weights[128] = 129;
        weights[255] = 127;
        let mut y = [0.; 2];
        int8_gemv(&weights, &[0x3f80, 0x4000, 0x3f00, 0x4080], &[1.; 128], &mut y).unwrap();
        assert_eq!(y, [-64.5, -2.]);
        for bad in [0, 0x7f80, 0x7fc0, 0xbf80] {
            assert_eq!(
                int8_gemv(&weights, &[bad; 4], &[1.; 128], &mut y),
                Err(Int8Error::InvalidScale)
            );
        }
        assert_eq!(
            int8_gemv(&weights, &[1; 3], &[1.; 128], &mut y),
            Err(Int8Error::ShapeMismatch)
        );
        assert_eq!(y, [-64.5, -2.]);
    }
}
