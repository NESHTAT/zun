//! Inkling Mini input table: token IDs index a permutation of two packed tables.

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Row {
    Symmetric8(usize),
    Affine4(usize),
}

impl Row {
    pub fn lookup(token: u32, positions: &[u32]) -> Option<Self> {
        match *positions.get(token as usize)? {
            n @ 0..9984 => Some(Self::Symmetric8(n as usize)),
            n @ 9984..200058 => Some(Self::Affine4(n as usize - 9984)),
            _ => None,
        }
    }
}

/// One selected row, with the checkpoint's signed inverse H128 transform.
pub fn decode(
    codes: &[u8],
    scales: &[u16; 36],
    zeros: Option<&[u8; 18]>,
    signs: &[i32; 2304],
) -> Option<[f32; 2304]> {
    if codes.len() != if zeros.is_some() { 1152 } else { 2304 } || signs.iter().any(|&s| s != 1 && s != -1) {
        return None;
    }
    let nibble = |bytes: &[u8], i: usize| (bytes[i / 2] >> (4 * (i % 2))) & 15;
    let mut result = [0.; 2304];
    for (block, out) in result.as_chunks_mut::<128>().0.iter_mut().enumerate() {
        let mut values = [0f64; 128];
        for (i, v) in values.iter_mut().enumerate() {
            let col = 128 * block + i;
            let group = col / 64;
            let scale = f32::from_bits(u32::from(scales[group]) << 16);
            if !scale.is_finite() || scale <= 0. {
                return None;
            }
            let (code, zero) = match zeros {
                None => (codes[col], 128),
                Some(z) => (nibble(codes, col), nibble(z, group)),
            };
            *v = (f64::from(code) - f64::from(zero)) * f64::from(scale);
        }
        for (i, dst) in out.iter_mut().enumerate() {
            let mut sum = 0.;
            for (j, &v) in values.iter().enumerate() {
                sum += if (i & j).count_ones() % 2 == 0 { v } else { -v };
            }
            *dst = (sum * f64::from(signs[128 * block + i]) / 128f64.sqrt()) as f32;
        }
    }
    Some(result)
}

#[test]
fn permutation_and_block_boundaries() {
    let map = [9984, 9983, 200057, 200058];
    assert_eq!(Row::lookup(0, &map), Some(Row::Affine4(0)));
    assert_eq!(Row::lookup(1, &map), Some(Row::Symmetric8(9983)));
    assert_eq!(Row::lookup(2, &map), Some(Row::Affine4(190073)));
    assert_eq!(Row::lookup(3, &map), None);
    assert_eq!(Row::lookup(4, &map), None);
    let mut codes = [0x33; 1152];
    codes[32] = 0x34;
    let mut signs = [1; 2304];
    signs[0] = -1;
    let row = decode(&codes, &[0x3f80; 36], Some(&[0x33; 18]), &signs).unwrap();
    assert_eq!(row[1], 1. / 128f32.sqrt());
    assert_eq!(row[0], -row[1]);
    assert_eq!(row[64], -row[1]);
    assert_eq!(row[128], 0.);
}
