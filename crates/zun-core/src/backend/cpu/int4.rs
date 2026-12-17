#[derive(Debug, PartialEq, Eq)]
pub enum Int4Error {
    Shape,
    Scale,
}

/// Affine groups of 64. Codes pair adjacent columns, zero points pair
/// adjacent rows. Both store the even index in the low nibble.
pub fn int4_gemv(
    codes: &[u8],
    scales: &[u16],
    zeros: &[u8],
    x: &[f32],
    out: &mut [f32],
) -> Result<(), Int4Error> {
    let rows = out.len();
    if rows == 0
        || !rows.is_multiple_of(2)
        || x.is_empty()
        || !x.len().is_multiple_of(64)
        || rows.checked_mul(x.len() / 2) != Some(codes.len())
        || scales.len() != codes.len() / 32
        || zeros.len() != scales.len() / 2
    {
        return Err(Int4Error::Shape);
    }
    let decode = |s: u16| f32::from_bits(u32::from(s) << 16);
    if scales.iter().any(|&s| !decode(s).is_finite() || decode(s) <= 0.) {
        return Err(Int4Error::Scale);
    }
    for (r, dst) in out.iter_mut().enumerate() {
        let mut acc = 0.;
        for (g, block) in x.as_chunks::<64>().0.iter().enumerate() {
            let k = g * rows + r;
            let zero = f64::from((zeros[k / 2] >> (4 * (r % 2))) & 15);
            let start = r * (x.len() / 2) + 32 * g;
            let mut dot = 0.;
            for (&pair, v) in codes[start..start + 32].iter().zip(block.as_chunks::<2>().0) {
                dot += (f64::from(pair & 15) - zero) * f64::from(v[0])
                    + (f64::from(pair >> 4) - zero) * f64::from(v[1]);
            }
            acc += dot * f64::from(decode(scales[k]));
        }
        *dst = acc as f32;
    }
    Ok(())
}

#[test]
fn independent_row_zeros_and_group_scales() {
    let mut x = [0.; 128];
    x[0] = 1.;
    x[1] = 2.;
    x[64] = 1.;
    let mut y = [0.; 2];
    int4_gemv(
        &[0x41; 128],
        &[0x3f80, 0x4000, 0x4000, 0x3f80],
        &[0x52, 0x13],
        &x,
        &mut y,
    )
    .unwrap();
    assert_eq!(y, [-1., -12.]);
    assert_eq!(
        int4_gemv(&[0; 128], &[0; 4], &[0; 1], &x, &mut y),
        Err(Int4Error::Shape)
    );
}
