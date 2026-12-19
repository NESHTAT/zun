//! Decode one packed input row before expanding the four residual streams.
use crate::backend::cpu::{Int8Error, inverse_hadamard128};
use zun_model::Qwen4Row;

pub fn decode(row: &Qwen4Row<'_>) -> Result<[f32; 2048], Int8Error> {
    let mut x = [0.; 2048];
    if row.codes.len() != if row.zeros.is_some() { 1024 } else { 2048 } {
        return Err(Int8Error::ShapeMismatch);
    }
    let nibble = |bytes: &[u8], i: usize| (bytes[i / 2] >> (4 * (i % 2))) & 15;
    for (group, block) in x.as_chunks_mut::<64>().0.iter_mut().enumerate() {
        let scale = f32::from_bits(u32::from(row.scales[group]) << 16);
        if !scale.is_finite() || scale <= 0. {
            return Err(Int8Error::InvalidScale);
        }
        for (lane, dst) in block.iter_mut().enumerate() {
            let i = group * 64 + lane;
            let (code, zero) = match &row.zeros {
                Some(z) => (nibble(&row.codes, i), nibble(z, group)),
                None => (row.codes[i], 128),
            };
            *dst = (f32::from(code) - f32::from(zero)) * scale;
        }
    }
    let mut y = [0.; 2048];
    inverse_hadamard128(&x, row.signs, &mut y)?;
    if y.iter().any(|v| !v.is_finite()) {
        return Err(Int8Error::InvalidScale);
    }
    Ok(y)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn both_formats_recover_the_same_signed_impulse() {
        let mut signs = [1; 2048];
        signs[128] = -1;
        let mut int8 = Qwen4Row {
            codes: vec![128; 2048],
            scales: [0x3f80; 32],
            zeros: None,
            signs: &signs,
        };
        int8.codes[193] = 132;
        let mut int4 = Qwen4Row {
            codes: vec![0x22; 1024],
            scales: [0x3f80; 32],
            zeros: Some([0x22; 16]),
            signs: &signs,
        };
        int4.zeros.as_mut().unwrap()[1] = 0x52;
        int4.codes[96..128].fill(0x55);
        int4.codes[96] = 0x75;
        int4.scales[3] = 0x4000;
        let y = decode(&int8).unwrap();
        assert_eq!(decode(&int4).unwrap(), y);
        for (i, &v) in y.iter().enumerate() {
            let expected = if (128..256).contains(&i) {
                let polarity = if (i & 65).count_ones() == 1 { -1. } else { 1. };
                polarity * signs[i] as f32 * 4. / 128f32.sqrt()
            } else {
                0.
            };
            assert!((v - expected).abs() < 1e-7);
        }
        int4.scales[3] = 0x7fc0;
        assert_eq!(decode(&int4), Err(Int8Error::InvalidScale));
        int8.codes.pop();
        assert_eq!(decode(&int8), Err(Int8Error::ShapeMismatch));
    }
}
